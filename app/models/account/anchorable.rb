# All accounts are "anchored" with start/end valuation records, with transactions,
# trades, and reconciliations between them.
module Account::Anchorable
  extend ActiveSupport::Concern

  included do
    include Monetizable

    monetize :opening_balance
  end

  def set_opening_anchor_balance(**opts)
    result = opening_balance_manager.set_opening_balance(**opts)
    sync_later if result.success?
    result
  end

  def opening_anchor_date
    return @preloaded_opening_date if defined?(@preloaded_opening_date)

    opening_balance_manager.opening_date
  end

  def opening_anchor_balance
    opening_balance_manager.opening_balance
  end

  def has_opening_anchor?
    opening_balance_manager.has_opening_anchor?
  end

  # An account whose history a provider imports gets its opening anchor before
  # any of that history exists, so it is dated by default -- two years back.
  # Once the entries are in, an anchor that is not before the oldest of them
  # sits in the middle of the series: the reverse calculator pins the balance
  # there and every earlier day is derived from it, running the flows the
  # wrong way. Called after an import, this moves the anchor to the day before
  # the first entry and keeps its balance. Uses the manager directly so it does
  # not queue a sync of its own; the caller's sync follows anyway.
  # Only the zero anchor an exchange account is bootstrapped with is moved: an
  # anchor with a balance is one somebody entered, on a manual account linked
  # to the exchange later, and it means "this much, on this day".
  def ensure_opening_anchor_precedes_entries
    return unless has_opening_anchor? && opening_anchor_balance.zero?

    # Every entry but the anchor itself, which is how the manager decides
    # whether a date is early enough. Skipping valuations wholesale instead
    # would pick a date it then rejects, leaving the anchor where it was.
    anchor_entry_id = valuations.opening_anchor.first&.entry&.id
    oldest = entries.where.not(id: anchor_entry_id).minimum(:date)
    return if oldest.nil? || opening_anchor_date < oldest

    result = opening_balance_manager.set_opening_balance(balance: opening_anchor_balance, date: oldest.prev_day)
    raise result.error if result.error

    result
  end

  def history_start_date
    if linked? && balance_type == :investment && !position_tracking?
      Balance::LinkedInvestmentSeriesNormalizer.supported_history_start_date(self)
    else
      [
        (opening_anchor_date if has_opening_anchor?),
        entries.excluding_pending.minimum(:date),
        balances.minimum(:date)
      ].compact.min
    end
  end

  # `date` is the day the balance describes, for a provider whose figures are
  # as of a statement rather than of this moment; it defaults to today.
  # Pass schedule_sync: false when the caller schedules the account sync
  # itself, such as a provider sync that syncs its accounts afterwards.
  # Pass reuse_explained_anchor: false when the import was partial: the reading
  # is still recorded, but the ledger is not trusted to judge the old anchor.
  def set_current_balance(balance, date: nil, schedule_sync: true, reuse_explained_anchor: true)
    result = current_balance_manager.set_current_balance(
      balance,
      date: date,
      reuse_explained_anchor: reuse_explained_anchor
    )
    sync_later if schedule_sync && result.success?
    result
  end

  def current_anchor_balance
    current_balance_manager.current_balance
  end

  def current_anchor_date
    current_balance_manager.current_date
  end

  def has_current_anchor?
    current_balance_manager.has_current_anchor?
  end

  # The first cash-only anchor opts this account into shared forward accounting.
  # Read fresh on every call: an anchor created through another instance of
  # this account must take effect. Joins only this account's valuations, so it
  # stays an indexed lookup rather than a scan of every cash anchor.
  def accounting_start_date
    valuations.cash_anchor.minimum("entries.date")
  end

  # A cash-anchored account rebuilds from the given date, or from its first
  # anchor when none is given: many changes sync without a date, and an earlier
  # ledger change reaches the anchor through its cash_entry_total. History
  # before the anchor, including any imported, stays as recorded.
  def materialization_window(window_start_date = nil)
    window_start_date || accounting_start_date
  end

  def typed_balance_only?
    !holdings.exists? && !entries.where.not(entryable_type: "Valuation").exists?
  end

  # Capture cash and its ledger baseline without reapplying earlier transactions.
  # Both come from the ledger as it is now, not the cached cash_balance, so a
  # movement not yet synced or dated after today is neither lost nor doubled.
  # Same-day total valuations yield to this new anchor until explicitly edited.
  # The account lock keeps a concurrent caller from adding a second anchor for
  # the day, which nothing in the schema forbids: kind and date live in
  # different tables.
  def create_cash_anchor!(cash: nil)
    with_lock do
      date = Date.current
      calculator = Balance::ForwardCalculator.new(self)
      cash ||= calculator.calculate(as_of: date).last.cash_balance
      entry = entries.valuations.find_by(date: date, entryable_id: Valuation.cash_anchor.select(:id)) ||
        entries.new(date: date, entryable: Valuation.new(kind: :cash_anchor))
      entry.assign_attributes(amount: cash, currency: currency, name: I18n.t("valuations.cash_anchor", locale: family.locale))
      entry.entryable.cash_entry_total = calculator.cash_entry_total(date)
      entry.save!
      valuations.where.not(kind: "cash_anchor").joins(:entry).where(entries: { date: date }).update_all(superseded_at: Time.current)
      entry
    end
  end

  private
    def opening_balance_manager
      @opening_balance_manager ||= Account::OpeningBalanceManager.new(self)
    end

    def current_balance_manager
      @current_balance_manager ||= Account::CurrentBalanceManager.new(self)
    end
end
