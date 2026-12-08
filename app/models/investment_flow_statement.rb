class InvestmentFlowStatement
  include Monetizable

  INVESTMENT_ACCOUNT_TYPES = %w[Investment Crypto].freeze
  private_constant :INVESTMENT_ACCOUNT_TYPES

  PART_KINDS = %w[standard investment_contribution funds_movement].freeze
  private_constant :PART_KINDS

  attr_reader :family, :user

  def initialize(family, user: nil)
    @family = family
    @user = user
  end

  # Get contribution/withdrawal totals for a period. A split transaction is
  # counted through its parts, which carry its label, not through its parent.
  def period_totals(period: Period.current_month)
    # From Transaction rather than family.transactions: `visible` joins the
    # entry and its account itself, and the association's own copies of those
    # joins left the date filter on one copy only, so Postgres matched every
    # candidate transaction against every transaction entry of the family.
    base = Transaction
      .visible
      .excluding_pending
      .merge(Entry.excluding_split_parents)
      .where(entries: { account_id: family.accounts.select(:id), date: period.date_range })
      .where(investment_activity_label: %w[Contribution Withdrawal])

    # A part keeps the kind it was split with when its parent's match is
    # confirmed later, so a part of a confirmed leg is left to
    # matched_investment_flows and its endpoint rule.
    ordinary = base.where(kind: %w[standard investment_contribution])
    scope = ordinary.where(entries: { parent_entry_id: nil })
      .or(ordinary.where.not(entries: { parent_entry_id: confirmed_transfer_leg_entries }))
      .or(matched_investment_flows(base))

    if user
      account_ids = family.accounts.included_in_finances_for(user).included_in_reports.select(:id)
      scope = scope.where(entries: { account_id: account_ids })
    end

    # Convert each entry into the family currency on its own date; entries whose
    # currency has no stored rate evaluate to NULL and are skipped by SUM rather
    # than counted at parity (see ExchangeRate.rate_sql).
    rate = ExchangeRate.rate_sql(from: "entries.currency", to: ":currency", on: "entries.date")
    contributions_sql = Transaction.sanitize_sql_array([
      "COALESCE(ABS(SUM(CASE WHEN transactions.investment_activity_label = 'Contribution' THEN entries.amount * (#{rate}) ELSE 0 END)), 0)",
      { currency: family.currency }
    ])
    withdrawals_sql = Transaction.sanitize_sql_array([
      "COALESCE(ABS(SUM(CASE WHEN transactions.investment_activity_label = 'Withdrawal' THEN entries.amount * (#{rate}) ELSE 0 END)), 0)",
      { currency: family.currency }
    ])

    contributions, withdrawals = scope.pick(
      Arel.sql(contributions_sql),
      Arel.sql(withdrawals_sql)
    )

    PeriodTotals.new(
      contributions: Money.new(contributions, family.currency),
      withdrawals: Money.new(withdrawals, family.currency),
      net_flow: Money.new(contributions - withdrawals, family.currency)
    )
  end

  PeriodTotals = Data.define(:contributions, :withdrawals, :net_flow)

  # Transfer.savings_account? as SQL for a bank account: locked or long-term,
  # matured or not.
  SAVINGS_DEPOSIT_SQL = <<~SQL.squish.freeze
    accounts.accountable_type = 'Depository' AND accounts.liquidity IN ('locked', 'long_term')
  SQL

  private
    # Matching a provider "Contribution" or "Withdrawal" on an investment/crypto
    # account to its cash counterpart turns that leg into funds_movement
    # (Transfer#kind_for_leg), so the kind filter above would drop it. Count it
    # when the other leg is outside the investment/crypto accounts, the same
    # endpoint rule Transfer.kind_for_account uses. Movements between investment
    # or crypto accounts stay internal and are not counted, and so do movements
    # to or from a locked or long-term bank account, also one past its release
    # date (money moved between two savings accounts is not new saving).
    def matched_investment_flows(base)
      matched_flow(base, label: "Contribution", leg: :inflow_transaction_id, counterpart: :outflow_transaction)
        .or(matched_flow(base, label: "Withdrawal", leg: :outflow_transaction_id, counterpart: :inflow_transaction))
    end

    # A part of a split whose parent is the leg counts too if it is standard,
    # investment_contribution or funds_movement (one_time and payment kinds stay out, as the
    # unsplit leg does): a part split before the match was confirmed stays standard, and the
    # parent itself is excluded.
    def matched_flow(base, label:, leg:, counterpart:)
      legs = Transfer
        .joins(counterpart => { entry: :account })
        .where(accounts: { family_id: family.id })
        .where.not(accounts: { accountable_type: INVESTMENT_ACCOUNT_TYPES })
        .where.not(SAVINGS_DEPOSIT_SQL)
        .select(leg)
      labelled = base
        .where("transactions.investment_activity_label = ?", label)
        .where(entries: { account_id: family.accounts.where(accountable_type: INVESTMENT_ACCOUNT_TYPES).select(:id) })

      labelled.where(kind: "funds_movement", id: legs)
        .or(labelled.where(kind: PART_KINDS, entries: { parent_entry_id: Entry.where(entryable_type: "Transaction", entryable_id: legs).select(:id) }))
    end

    def confirmed_transfer_leg_entries
      confirmed = Transfer.confirmed
        .joins(inflow_transaction: { entry: :account })
        .where(accounts: { family_id: family.id })
      Entry.where(entryable_type: "Transaction", entryable_id: confirmed.select(:inflow_transaction_id))
        .or(Entry.where(entryable_type: "Transaction", entryable_id: confirmed.select(:outflow_transaction_id)))
        .select(:id)
    end
end
