class Zakat::SourceQuality
  def initialize(accounts:, dates:, observed_at:)
    @observed_at = observed_at
    @ids = accounts.map(&:id)
    @latest = Sync.latest_by_syncable(accounts)
    @completed = Sync.latest_completed_by_syncable(accounts)
    @linked_ids = Account.linked.where(id: @ids).pluck(:id).to_set
    scope = Entry.where(account_id: @ids, date: ..dates.max).excluding_pending.excluding_split_parents
    @anchors = scope.where(entryable_type: "Valuation")
      .joins("INNER JOIN valuations ON valuations.id = entries.entryable_id")
      .where(valuations: { kind: %w[opening_anchor reconciliation] })
      .pluck(:account_id, :date, :currency, :updated_at).group_by(&:first)
    @current_anchors = Entry.where(account_id: @linked_ids.to_a, entryable_type: "Valuation")
      .joins("INNER JOIN valuations ON valuations.id = entries.entryable_id").where(valuations: { kind: "current_anchor" })
      .pluck(:account_id, :date, :currency, :amount, :updated_at).group_by(&:first)
    @cross_currency = scope.joins(:account).where("entries.currency <> accounts.currency")
      .pluck(:account_id, :date).group_by(&:first)
    @last_changes = dates.index_with { |date| scope.where(date: ..date).group(:account_id).maximum(:updated_at) }
    investment_ids = accounts.select { |account| account.accountable_type == "Investment" }.map(&:id)
    @first_holding_dates = Holding.where(account_id: investment_ids, date: ..dates.max).group(:account_id).minimum(:date)
    @first_trade_dates = scope.where(account_id: investment_ids, entryable_type: "Trade").group(:account_id).minimum(:date)
  end

  def sync_evidence(account)
    latest = @latest[[ "Account", account.id ]]
    completed = @completed[[ "Account", account.id ]]
    state = if latest&.in_progress? && (latest.cancel_requested_at || latest.created_at < @observed_at - Sync::VISIBLE_FOR)
      :stale
    else
      latest&.status&.to_sym || :unknown
    end
    Zakat::Contract::SyncEvidence.new(authorized_source_key: account.id, latest_sync_id: latest&.id,
      latest_state: state, latest_started_at: latest&.syncing_at, latest_completed_at: latest&.completed_at,
      last_successful_sync_id: completed&.id, last_successful_completed_at: completed&.completed_at)
  end

  def balance_issues(account, balance, date)
    return [ :missing_balance ] unless balance
    return [ :source_quality_unverified ] unless account.active?

    state = sync_evidence(account).latest_state
    return [ :sync_pending ] if %i[pending syncing].include?(state)
    return [ :sync_failed ] if state == :failed
    return [ :sync_stale ] if state == :stale
    return [ :source_quality_unverified ] unless state == :completed

    if linked?(account)
      # Reverse history has no ledger of the source observations used to reconstruct it.
      anchors = @current_anchors.fetch(account.id, [])
      return [ :anchor_date_mismatch ] unless anchors.one? && anchors.first[1] == date

      _, _, currency, amount, updated_at = anchors.first
      return [ :source_quality_unverified ] unless currency == balance.currency && amount == balance.end_balance && updated_at <= balance.updated_at
    else
      anchor = manual_anchor(account, date)
      return [ :source_quality_unverified ] unless anchor && anchor[2] == balance.currency
      return [ :upstream_fx_gap ] if @cross_currency.fetch(account.id, []).any? { |_, on| on >= anchor[1] && on <= date }
      return [ :sync_stale ] if @last_changes.fetch(date)[account.id]&.>(balance.updated_at)
    end

    []
  end

  def linked?(account)
    @linked_ids.include?(account.id)
  end

  def holding_exposure?(account, balance, date)
    first_position = first_position_date(account)
    linked?(account) || (first_position && first_position <= date) || (balance && !balance.end_non_cash_balance.zero?)
  end

  def investment_cash_separable?(account, balance, date)
    return false if linked?(account)
    return true unless holding_exposure?(account, balance, date)

    anchor = manual_anchor(account, date)
    first_position = first_position_date(account)
    # With an absolute starting value before any position or trade, the native
    # forward cash component is driven by ledger cash flows, independent of prices.
    anchor && first_position && anchor[1] < first_position && first_position <= date
  end

  private
    def manual_anchor(account, date)
      @anchors.fetch(account.id, []).select { |_, on, _, _| on <= date }.max_by { |_, on, _, _| on }
    end

    def first_position_date(account)
      [ @first_holding_dates[account.id], @first_trade_dates[account.id] ].compact.min
    end
end
