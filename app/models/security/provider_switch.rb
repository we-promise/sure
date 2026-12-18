# Moves a security a family holds onto another price provider's feed.
#
# Prices are stored per security row, not per provider, and a row is unique
# by ticker and exchange. That leaves two cases:
#
# - The new provider lists the security under the same ticker and exchange,
#   so the row itself changes provider.
# - The new provider lists it under another ticker or exchange (a fund's code,
#   say), so this family's holdings, trades and lots move to that row, as a
#   holding remap does, in every account the user can edit. Other accounts keep
#   the old row and its provider, and so does a connected account with trades
#   but no holding yet: the holding is what records the move, so the next sync
#   would undo one made without it.
#
# Whichever row ends up on the new provider, if it was priced by another feed
# (an assigned provider or the default one), its price history is replaced
# with the new provider's, which every account holding it sees. So that is
# refused when any of those accounts is one the user cannot edit, such as
# another family's, and every one of them is recalculated. Prices from before
# the new provider's first one are kept, since it has nothing to replace them.
#
# A target already on the new provider is shared as it is: the switch only
# fills the dates it has no price for, and leaves its provider assignment
# alone, so a row that follows the default provider keeps following it.
#
# The new provider's prices are fetched before anything else is kept: when it
# returns none, the switch rolls back and nothing changes. Closes the user
# entered by hand are kept on every switch, and the provider fills the dates
# around them.
class Security::ProviderSwitch
  Error = Class.new(StandardError)
  # Raised when the locks reveal more affected accounts than were locked,
  # because another account took up a row or the target changed feed
  # meanwhile; the attempt rolls back and starts over.
  AccountsChanged = Class.new(StandardError)

  REASONS = %i[cash holding_changed provider_unavailable unchanged shared no_prices].freeze
  # When no account has a price window for the security yet.
  DEFAULT_HISTORY = 30.days
  # How many attempts the switch makes before giving up on AccountsChanged.
  MAX_LOCK_ATTEMPTS = 3

  attr_reader :source, :target, :provider, :error

  # With `holding`, the switch is refused once that holding no longer holds
  # source, so a choice made for one security never applies to another.
  def initialize(source, ticker:, exchange_operating_mic:, provider:, user:, holding: nil)
    @source = source
    @holding = holding
    @provider = provider.to_s
    @user = user
    # Kept for the support log: the switch reassigns source's provider in
    # memory, and a rollback does not undo that.
    @previous_provider = source.price_provider
    @target = if same_listing?(ticker, exchange_operating_mic)
      source
    else
      Security.find_or_initialize_by(ticker: ticker, exchange_operating_mic: exchange_operating_mic)
    end
  end

  def in_place?
    target.equal?(source)
  end

  # The accounts whose positions move from the source row to the target.
  def moving_accounts
    @moving_accounts ||= if in_place?
      []
    else
      writable = Account.where(id: account_ids_using(source) & writable_account_ids).order(:id).to_a
      holder_ids = Holding.where(security: source, account: writable).distinct.pluck(:account_id)
      writable.select { |account| account.unlinked? || holder_ids.include?(account.id) }
    end
  end

  # Every account whose holdings and balances this switch changes: those that
  # move, and those already on a row whose feed is replaced.
  def accounts
    @accounts ||= begin
      ids = moving_accounts.map(&:id)
      ids |= account_ids_using(target) if target_feed_changes?
      Account.where(id: ids).order(:id).to_a
    end
  end

  # Returns true when the switch was applied. Otherwise #error is one of
  # REASONS, and nothing was changed.
  def save
    @error = precondition_error
    return false if @error

    attempts = 0
    begin
      attempts += 1
      apply!
    rescue AccountsChanged
      retry if attempts < MAX_LOCK_ATTEMPTS
      raise "The accounts holding #{source.ticker} kept changing while the switch locked them"
    end

    true
  rescue Error
    log_no_prices if @error == :no_prices
    false
  rescue StandardError => e
    log_failure(e)
    raise
  end

  private
    attr_reader :user, :holding

    def same_listing?(ticker, exchange_operating_mic)
      ticker.to_s.casecmp?(source.ticker) && exchange_operating_mic.to_s.casecmp?(source.exchange_operating_mic.to_s)
    end

    def precondition_error
      return :cash if source.cash? || target.cash?
      return :holding_changed if holding && !Holding.exists?(id: holding.id, security_id: source.id)
      return :provider_unavailable if Security.provider_for(provider).nil?
      return :unchanged if in_place? && source.pricing_provider_key == provider
      return :shared if shared_feed_change?

      nil
    end

    def apply!
      Account.transaction do
        # Read uncached: the request's query cache would answer these
        # lookups with what they returned before the locks were taken.
        Account.uncached do
          lock_rows!
          # Ask again under the locks, of the rows as they are now.
          reason = precondition_error
          fail_with(reason) if reason
        end

        switch_feed!
        moving_accounts.each { |account| move_positions(account) }

        accounts.each do |account|
          strategy = account.linked? ? :reverse : :forward
          Balance::Materializer.new(account, strategy: strategy, security_ids: [ target.id ]).materialize_balances
        end
      end
    end

    # Locks every affected account in one statement, in id order, as a sync
    # and a remap take them, so this waits for a running sync instead of
    # interleaving. Then locks and re-reads the target, so no other switch
    # can change its feed until this one commits, and looks the accounts up
    # once more: if there are others now, the attempt rolls back, which
    # releases every lock, and the next one locks the larger set in the same
    # order.
    def lock_rows!
      forget_lookups
      ids = accounts.map(&:id)
      Account.where(id: ids).order(:id).lock.load
      target.lock! if target.persisted?

      forget_lookups
      raise AccountsChanged if (accounts.map(&:id) - ids).any?
    end

    def forget_lookups
      @accounts = @moving_accounts = @writable_account_ids = @target_feed_changes = nil
    end

    def fail_with(reason)
      @error = reason
      raise Error
    end

    def shared_feed_change?
      target_feed_changes? && (account_ids_using(target) - writable_account_ids).any?
    end

    # True when the row is already online on the new provider, whether
    # assigned or as the default, so the switch only adds prices to it.
    def already_on_provider?(security)
      security.persisted? && !security.offline? && security.pricing_provider_key == provider
    end

    # A target priced by another feed, or holding closes no provider gave, is
    # changed for everyone holding it. A new row is held by no one yet.
    # Settled before the switch reassigns the target's provider.
    def target_feed_changes?
      return @target_feed_changes unless @target_feed_changes.nil?

      @target_feed_changes = in_place? || (target.persisted? && !already_on_provider?(target))
    end

    def switch_feed!
      security = target
      replacing = target_feed_changes?
      already_on_provider = already_on_provider?(security)
      # Computed before the positions move, from both rows' windows.
      start_date = price_window_start

      # A listing new to Sure is the same instrument, so it starts with the
      # name it had, which a details sync may refine later.
      security.name = source.name if security.new_record? && security.name.blank?
      unless already_on_provider
        security.assign_attributes(
          price_provider: provider,
          offline: false,
          offline_reason: nil,
          failed_fetch_count: 0,
          failed_fetch_at: nil
        )
      end
      security.assign_attributes(first_provider_price_on: nil, first_provider_price_source: nil) if replacing
      security.save!

      replaced_prices = replacing ? take_provider_prices(security) : []
      # Asked for too, so that only what the provider lacks is put back.
      start_date = [ start_date, *replaced_prices.map { |row| row["date"] } ].min

      # The importer keeps the hand-entered closes still stored and fills the
      # dates around them. A row already on this provider is shared as it is,
      # so it only gains dates: accounts this switch does not recalculate are
      # valued at the prices it has.
      _, @provider_error = security.import_provider_prices(
        start_date: start_date,
        end_date: Date.current,
        missing_only: already_on_provider
      )

      if already_on_provider
        fail_with(:no_prices) unless security.prices.exists?
      else
        first_quote_on = first_quote_on(security, start_date)
        fail_with(:no_prices) unless first_quote_on || priced_without_quotes?(security)

        restore_earlier_prices(security, replaced_prices, first_quote_on)
      end
    end

    # Removes the prices the user did not enter by hand, and returns them.
    # They are out of the way during the import, so the new history is not
    # filled in from them.
    def take_provider_prices(security)
      replaced = security.prices.where(manual: false)
      rows = replaced.map(&:attributes)
      replaced.delete_all
      rows
    end

    # The first date the new provider quoted. Every price not entered by hand
    # was written by its import, so the stored ones show it, unless a
    # hand-entered close kept its date over the quote. With hand-entered
    # closes stored, the provider is asked directly.
    def first_quote_on(security, start_date)
      stored = security.prices.where(manual: false, carried_forward: false).minimum(:date)
      return stored unless security.prices.where(manual: true).exists?

      lookback_start = start_date - Security::Price::Importer::PROVISIONAL_LOOKBACK_DAYS.days
      provider_first_quote_on(security, lookback_start) || stored
    end

    # A provider whose quotes all come before the requested dates leaves only
    # carried-forward prices. With hand-entered closes stored, those may only
    # repeat a close, so they do not show that the provider quoted anything.
    def priced_without_quotes?(security)
      !security.prices.where(manual: true).exists? && security.prices.exists?
    end

    # Puts back the prices from before the new provider's first quote, in
    # place of any hand-entered close carried over those dates. A provider may
    # serve only recent months, and a sync on it could never recover the rest.
    def restore_earlier_prices(security, rows, first_quote_on)
      earlier = first_quote_on ? rows.select { |row| row["date"] < first_quote_on } : []
      return if earlier.empty?

      security.prices.where(manual: false, date: earlier.map { |row| row["date"] }).delete_all
      Security::Price.insert_all!(earlier)
    end

    # Asks the provider directly, without storing anything, for the first
    # date it quotes the security on.
    def provider_first_quote_on(security, start_date)
      response = security.price_data_provider&.fetch_security_prices(
        symbol: security.ticker,
        exchange_operating_mic: security.exchange_operating_mic,
        start_date: start_date,
        end_date: Date.current
      )
      return unless response&.success?

      Array(response.data).select { |price| price.price.to_f.positive? }.map(&:date).min
    end

    # Moves an account's positions as a holding remap does. An account with
    # trades whose holdings have not been calculated yet has no holding row
    # to remap through, so its trades and lots move directly. Only a manual
    # account gets here without one (see moving_accounts).
    def move_positions(account)
      if (holding = account.holdings.find_by(security: source))
        holding.remap_security!(target)
      else
        account.trades.where(security: source).update_all(security_id: target.id)
        lots = account.holding_lots.where(security: source)
        HoldingLot.move!(derived: lots.derived, opening: lots.opening, to: target)
      end
    end

    # The earliest date any affected account needs a price for, on either
    # row, as the account sync would ask for it.
    def price_window_start
      ids = [ source.id, target.id ].compact.uniq
      starts = accounts.flat_map do |account|
        windows = Security::Price::ImportWindows.new(account).to_h
        ids.filter_map { |id| windows[id]&.start_date }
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

    # Both are logged after the rollback, which would otherwise take the
    # entry with it.
    def log_no_prices
      capture_debug_log(level: "warn", message: "Price provider switch found no prices", error: @provider_error)
    end

    def log_failure(exception)
      capture_debug_log(level: "error", message: "Price provider switch failed",
                        error: exception.message, error_class: exception.class.name)
    end

    def capture_debug_log(level:, message:, **details)
      DebugLogEntry.capture(
        category: "provider_sync",
        level: level,
        message: message,
        source: self.class.name,
        provider_key: provider,
        family: user.family,
        metadata: {
          security_id: source.id,
          ticker: target.ticker,
          exchange_operating_mic: target.exchange_operating_mic,
          previous_provider: @previous_provider
        }.merge(details)
      )
    end
end
