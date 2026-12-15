# Moves a security a family holds onto another price provider's feed.
#
# Prices are stored per security row, not per provider, and a row is unique
# by ticker and exchange. That leaves two cases:
#
# - The new provider lists the security under the same ticker and exchange,
#   so the row itself changes provider. Its price history is replaced with the
#   new provider's, which every account holding the row sees: the switch is
#   refused when any of them is one the user cannot edit, such as another
#   family's.
# - The new provider lists it under another ticker or exchange (a fund's code,
#   say), so this family's holdings, trades and lots move to that row, as a
#   holding remap does, in every account the user can edit. Other accounts keep
#   the old row and its provider.
#
# The new provider's prices are fetched before anything else is kept: when it
# returns none, the switch rolls back and nothing changes.
class Security::ProviderSwitch
  Error = Class.new(StandardError)

  REASONS = %i[provider_unavailable unchanged shared no_prices].freeze
  # When no account has a price window for the security yet.
  DEFAULT_HISTORY = 30.days

  attr_reader :source, :target, :provider, :error

  def initialize(source, ticker:, exchange_operating_mic:, provider:, user:)
    @source = source
    @provider = provider.to_s
    @user = user
    @target = if same_listing?(ticker, exchange_operating_mic)
      source
    else
      Security.find_or_initialize_by(ticker: ticker, exchange_operating_mic: exchange_operating_mic)
    end
  end

  def in_place?
    target.equal?(source)
  end

  # The accounts whose holdings and balances this switch changes.
  def accounts
    @accounts ||= begin
      # A remap moves an account's trades and lots along with its holding
      # rows, so an account is switched through one of those rows.
      ids = in_place? ? account_ids_using(source) : Holding.where(security: source, account_id: writable_account_ids).distinct.pluck(:account_id)
      Account.where(id: ids).order(:id).to_a
    end
  end

  # Returns true when the switch was applied. Otherwise #error is one of
  # REASONS, and nothing was changed.
  def save
    @error = precondition_error
    return false if @error

    Account.transaction do
      # Lock the accounts first, in id order, as a sync and a remap take
      # them, so this waits for a running sync instead of interleaving.
      Account.where(id: accounts.map(&:id)).order(:id).lock.load
      switch_feed!(target)

      unless in_place?
        accounts.each do |account|
          account.holdings.find_by(security: source)&.remap_security!(target)
        end
      end

      accounts.each do |account|
        strategy = account.linked? ? :reverse : :forward
        Balance::Materializer.new(account, strategy: strategy, security_ids: [ target.id ]).materialize_balances
      end
    end

    true
  rescue Error
    log_no_prices if @error == :no_prices
    false
  end

  private
    attr_reader :user

    def same_listing?(ticker, exchange_operating_mic)
      ticker.to_s.casecmp?(source.ticker) && exchange_operating_mic.to_s.casecmp?(source.exchange_operating_mic.to_s)
    end

    def precondition_error
      return :provider_unavailable if Security.provider_for(provider).nil?
      return :unchanged if in_place? && source.pricing_provider_key == provider
      return :shared if changes_feed?(target) && (account_ids_using(target) - writable_account_ids).any?

      nil
    end

    # A row already priced by another provider loses its history to the new
    # one; a new row, or one already on this provider, only gains prices.
    def changes_feed?(security)
      return true if security.equal?(source)

      security.persisted? && security.price_provider.present? && security.price_provider != provider
    end

    def switch_feed!(security)
      replacing = changes_feed?(security)
      # A security created offline, never priced by a provider, may hold
      # closes the user entered by hand. Those are kept; the new provider's
      # prices overwrite them only on the dates it quotes.
      manual_closes = security.offline? && security.offline_reason.blank?

      # A listing new to Sure is the same instrument, so it starts with the
      # name it had, which a details sync may refine later.
      security.name = source.name if security.new_record? && security.name.blank?
      security.assign_attributes(
        price_provider: provider,
        offline: false,
        offline_reason: nil,
        failed_fetch_count: 0,
        failed_fetch_at: nil
      )
      if replacing
        security.assign_attributes(first_provider_price_on: nil, first_provider_price_source: nil)
        security.save!
        security.prices.delete_all unless manual_closes
      else
        security.save!
      end

      imported, provider_error = security.import_provider_prices(
        start_date: price_window_start,
        end_date: Date.current,
        clear_cache: true
      )

      # A listing already on this provider may have nothing new to fetch.
      return if imported.to_i.positive? || (!replacing && security.prices.exists?)

      @error = :no_prices
      @provider_error = provider_error
      raise Error
    end

    # Logged after the rollback, which would otherwise take the entry with it.
    def log_no_prices
      DebugLogEntry.capture(
        category: "provider_sync",
        level: "warn",
        message: "Price provider switch found no prices",
        source: self.class.name,
        provider_key: provider,
        family: user.family,
        metadata: { security_id: source.id, ticker: target.ticker, exchange_operating_mic: target.exchange_operating_mic, error: @provider_error }
      )
    end

    # The earliest date any of the switched accounts needs a price for, as
    # the account sync would ask for it.
    def price_window_start
      starts = accounts.filter_map do |account|
        Security::Price::ImportWindows.new(account).to_h[source.id]&.start_date
      end
      starts.min || DEFAULT_HISTORY.ago.to_date
    end

    def account_ids_using(security)
      return [] unless security.persisted?

      holding_ids = Holding.where(security: security).distinct.pluck(:account_id)
      trade_ids = Entry.where(entryable_type: "Trade", entryable_id: Trade.where(security: security).select(:id)).distinct.pluck(:account_id)
      holding_ids | trade_ids
    end

    def writable_account_ids
      @writable_account_ids ||= user.family.accounts.writable_by(user).pluck(:id)
    end
end
