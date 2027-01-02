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
# What a position is worth on past dates also rests on its row's splits and
# prices. A target no account uses yet takes over the source's splits, its
# hand-entered closes and its prices from before the new provider's history.
# One in use keeps its own, which its holders are valued at: the source's
# prices are not added to it, and the move is refused when the two rows' splits
# would give the position another share count. The source keeps all of its own
# for the accounts that stay on it.
#
# The new provider's prices are fetched before anything else is kept: when it
# returns none, or stopped quoting well before the prices it would replace, the
# switch rolls back and nothing changes. Closes the user
# entered by hand are kept on every switch, and the provider fills the dates
# around them.
class Security::ProviderSwitch
  Error = Class.new(StandardError)
  # Raised when the locks reveal more affected accounts than were locked,
  # because another account took up a row or the target changed feed
  # meanwhile; the attempt rolls back and starts over.
  AccountsChanged = Class.new(StandardError)

  REASONS = %i[cash holding_changed provider_unavailable unchanged shared splits_differ no_prices stale_prices].freeze
  # When no account has a price window for the security yet.
  DEFAULT_HISTORY = 30.days
  # How many attempts the switch makes before giving up on AccountsChanged.
  MAX_LOCK_ATTEMPTS = 3
  # How far the new provider's last quote may lag the one it replaces: funds
  # are quoted days late, and markets close over holidays.
  MAX_QUOTE_LAG = 14.days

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
    log_no_prices if @error.in?(%i[no_prices stale_prices])
    false
  rescue StandardError => e
    log_failure(e)
    raise
  end

  private
    attr_reader :user, :holding

    def same_listing?(ticker, exchange_operating_mic)
      ticker.to_s.casecmp?(source.ticker) && same_exchange?(exchange_operating_mic)
    end

    # Two codes name one exchange when one is a legacy alias of the other, or
    # when the new provider has a single code for both: EODHD lists every US
    # share under "US" and its search calls them all XNYS.
    def same_exchange?(exchange_operating_mic)
      codes = [ exchange_operating_mic, source.exchange_operating_mic ].map { |mic| Security.canonical_exchange_operating_mic(mic) }
      return true if codes.uniq.one?
      return false if codes.any?(&:nil?)

      provider_codes = codes.map { |mic| Security.provider_for(provider).try(:exchange_code, mic) }
      provider_codes.first.present? && provider_codes.uniq.one?
    end

    def precondition_error
      return :cash if source.cash? || target.cash?
      return :holding_changed if holding && !Holding.exists?(id: holding.id, security_id: source.id)
      return :provider_unavailable if Security.provider_for(provider).nil?
      return :unchanged if in_place? && source.pricing_provider_key == provider
      return :shared if shared_feed_change?
      return :splits_differ if splits_differ?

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

        # Settled before any position moves to the target.
        carry_over = carries_over?
        switch_feed!(carry_over: carry_over)
        copy_splits! if carry_over
        moving_accounts.each { |account| move_positions(account) }

        accounts.each do |account|
          strategy = account.linked? ? :reverse : :forward
          Balance::Materializer.new(account, strategy: strategy, security_ids: [ target.id ]).materialize_balances
          # The rebuild covers all of the account's daily balances, so the
          # ones its provider reports go back over them, as after a sync.
          Account::Syncer.new(account).apply_provider_balance_overrides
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

    # Whether the target starts from the source's splits and prices.
    def carries_over?
      !in_place? && (target.new_record? || account_ids_using(target).empty?)
    end

    # True when moving would change the share count of a position: the splits
    # that apply to it differ between the rows, and the target cannot simply
    # take over the source's.
    def splits_differ?
      return false if in_place?
      return false unless Security::Split.exists?(security_id: [ source.id, target.id ].compact)
      return false if moving_accounts.empty?

      since = moving_accounts.map { |account| position_start(account) }.min
      ours = split_ratios(source, since)
      theirs = split_ratios(target, since)
      return false if ours == theirs

      !carries_over? || theirs.any? { |ex_date, ratio| ours[ex_date] != ratio }
    end

    # Splits up to this date leave the position alone: one applies at the open
    # of its ex-date, before that day's trades. A connected account's position
    # is worked back from today to the account's start.
    def position_start(account)
      first_trade_on = account.trades.where(security: source).minimum("entries.date") if account.unlinked?
      first_trade_on || account.start_date
    end

    def split_ratios(security, since)
      return {} unless security.persisted?

      Security::Split.where(security_id: security.id).where("ex_date > ?", since).to_h { |split| [ split.ex_date, split.ratio ] }
    end

    # Written directly rather than through Split.record!, which would queue a
    # rebuild of every holder: the switch rebuilds them itself.
    def copy_splits!
      taken = target.splits.pluck(:ex_date)
      source.splits.where.not(ex_date: taken).find_each do |split|
        target.splits.create!(split.slice(:ex_date, :numerator, :denominator, :source))
      end
    end

    def switch_feed!(carry_over:)
      security = target
      replacing = target_feed_changes?
      already_on_provider = already_on_provider?(security)
      # Computed before the positions move, from both rows' windows.
      start_date = price_window_start
      # The last real quote the positions are valued at now.
      last_quote_on = real_quotes([ source.id, security.id ].compact).maximum(:date)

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
      # The date the target's own quotes start on, before any price is carried
      # over to it.
      quotes_start_on = security.prices.where(manual: false, carried_forward: false).minimum(:date)
      replaced_prices = carry_over_prices(security, replaced_prices) if carry_over
      # Asked for too, so that only what the provider lacks is put back.
      start_date = [ start_date, *replaced_prices.map { |row| row["date"] } ].min

      # The importer keeps the hand-entered closes still stored and fills the
      # dates around them. A row already on this provider is shared as it is,
      # so it only gains dates: accounts this switch does not recalculate are
      # valued at the prices it has. Otherwise the provider is asked for every
      # date, so its first quote shows even where a hand-entered close stands.
      importer = Security::Price::Importer.new(
        security: security,
        security_provider: security.price_data_provider,
        start_date: start_date,
        end_date: Date.current,
        missing_only: already_on_provider,
        full_range: !already_on_provider
      )
      importer.import_provider_prices
      @provider_error = importer.provider_error

      # A row with a price for every date needs nothing from the provider.
      # Anything short of that needs a quote: one stored long before these
      # dates does not make up for a failed fetch.
      unless importer.already_complete?
        history_start_on = importer.history_start_on
        fail_with(:no_prices) unless history_start_on
      end
      new_last_quote_on = [ importer.last_quote_on, real_quotes(security.id).maximum(:date) ].compact.max
      fail_with(:stale_prices) if last_quote_on && new_last_quote_on && new_last_quote_on < last_quote_on - MAX_QUOTE_LAG

      history_start_on = [ quotes_start_on, history_start_on ].compact.min
      restore_earlier_prices(security, replaced_prices, history_start_on) if history_start_on
    end

    # Prices a provider quoted for their own date.
    def real_quotes(security_ids)
      Security::Price.where(security_id: security_ids, manual: false, carried_forward: false).where("price > 0")
    end

    # Stores the source's hand-entered closes on a target no account uses, in
    # place of what it had on those dates, and returns the prices the switch
    # may put back before the new provider's history: the source's, which the
    # moving positions were valued at, and the target's own on other dates.
    def carry_over_prices(security, target_rows)
      manual, others = source.prices.map { |price| price.attributes.except("id").merge("security_id" => security.id) }
                             .partition { |row| row["manual"] }
      if manual.any?
        security.prices.where(date: manual.map { |row| row["date"] }).delete_all
        Security::Price.insert_all!(manual)
      end

      entered_on = security.prices.where(manual: true).pluck(:date).to_set
      others = others.reject { |row| entered_on.include?(row["date"]) }
      covered = others.map { |row| row["date"] }.to_set | entered_on
      others + target_rows.reject { |row| covered.include?(row["date"]) }.map { |row| row.except("id") }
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

    # Puts back the prices from before the new provider's history starts, in
    # place of any hand-entered close carried over those dates. A provider may
    # serve only recent months, and a sync on it could never recover the rest.
    def restore_earlier_prices(security, rows, history_start_on)
      earlier = rows.select { |row| row["date"] < history_start_on }
      return if earlier.empty?

      security.prices.where(manual: false, date: earlier.map { |row| row["date"] }).delete_all
      Security::Price.insert_all!(earlier)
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
      message = @error == :stale_prices ? "Price provider switch found only old prices" : "Price provider switch found no prices"
      capture_debug_log(level: "warn", message: message, error: @provider_error)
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
