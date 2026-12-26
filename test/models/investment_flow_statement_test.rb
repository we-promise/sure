require "test_helper"

class InvestmentFlowStatementTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @user = users(:empty)
    @account = @family.accounts.create!(
      owner: @user,
      name: "Investment Cash",
      balance: 0,
      currency: "USD",
      accountable: Depository.new
    )
  end

  test "period totals aggregate contributions and withdrawals in one query" do
    # A completed month, so none of the flows below is future-dated.
    month = Date.current.prev_month
    period = Period.custom(start_date: month.beginning_of_month, end_date: month.end_of_month)

    @account.share_with!(users(:new_email), permission: "read_only", include_in_finances: true)
    @account.share_with!(users(:intro_user), permission: "read_only", include_in_finances: true)

    create_flow(label: "Contribution", amount: -125, date: period.start_date)
    create_flow(label: "Contribution", amount: 25, date: period.start_date + 1.day)
    create_flow(label: "Withdrawal", amount: 45, date: period.start_date + 1.day)
    create_flow(label: "Withdrawal", amount: -5, date: period.start_date + 2.days)
    create_flow(label: "Transfer", amount: 70, date: period.start_date + 2.days)
    create_flow(label: "Contribution", amount: -999, date: period.start_date - 1.day)

    statement = InvestmentFlowStatement.new(@family, user: @user)
    totals = nil
    queries = capture_sql_queries { totals = statement.period_totals(period: period) }

    assert_equal Money.new(100, "USD"), totals.contributions
    assert_equal Money.new(40, "USD"), totals.withdrawals
    assert_equal Money.new(60, "USD"), totals.net_flow

    aggregate_queries = queries.grep(/SUM\(CASE WHEN transactions\.investment_activity_label = 'Contribution'/)
    assert_equal 1, aggregate_queries.size
    assert_includes aggregate_queries.first, "transactions.investment_activity_label = 'Withdrawal'"
    assert_empty queries.grep(/"transactions"\."investment_activity_label" = \$\d/)
    assert_includes aggregate_queries.first, '"entries"."account_id" IN (SELECT DISTINCT "accounts"."id"'
  end

  test "period totals leave out excluded and future-dated flows" do
    period = Period.custom(start_date: Date.current - 5.days, end_date: Date.current + 5.days)

    create_flow(label: "Contribution", amount: -100, date: Date.current)
    create_flow(label: "Contribution", amount: -40, date: Date.current).update!(excluded: true)
    create_flow(label: "Contribution", amount: -70, date: Date.current + 2.days)
    create_flow(label: "Withdrawal", amount: 30, date: Date.current)
    create_flow(label: "Withdrawal", amount: 15, date: Date.current).update!(excluded: true)
    create_flow(label: "Withdrawal", amount: 25, date: Date.current + 2.days)

    totals = InvestmentFlowStatement.new(@family).period_totals(period: period)

    assert_equal Money.new(100, "USD"), totals.contributions
    assert_equal Money.new(30, "USD"), totals.withdrawals
  end

  test "period totals agree with the investment statement on excluded, future-dated and split flows" do
    period = Period.custom(start_date: Date.current - 5.days, end_date: Date.current + 5.days)
    account = @family.accounts.create!(
      owner: @user, name: "Brokerage", balance: 0, currency: "USD", accountable: Investment.new
    )

    create_flow(label: "Contribution", amount: -100, date: Date.current, account: account)
    create_flow(label: "Contribution", amount: -40, date: Date.current, account: account).update!(excluded: true)
    create_flow(label: "Contribution", amount: -70, date: Date.current + 2.days, account: account)
    create_flow(label: "Contribution", amount: -200, date: Date.current, account: account)
      .split!([ { name: "Part 1", amount: -120 }, { name: "Part 2", amount: -80 } ])
    create_flow(label: "Withdrawal", amount: 30, date: Date.current, account: account)
    create_flow(label: "Withdrawal", amount: 25, date: Date.current + 2.days, account: account)

    flows = InvestmentFlowStatement.new(@family).period_totals(period: period)
    totals = InvestmentStatement.new(@family, user: nil).totals(period: period)

    assert_equal totals.contributions, flows.contributions
    assert_equal totals.withdrawals, flows.withdrawals
    # The split counts once, through its parts.
    assert_equal Money.new(300, "USD"), flows.contributions
    assert_equal Money.new(30, "USD"), flows.withdrawals
  end

  test "a matched provider contribution still counts once after resync" do
    family = families(:dylan_family)
    brokerage = Account::ProviderImportAdapter.new(accounts(:investment))
    checking = Account::ProviderImportAdapter.new(accounts(:depository))
    period = Period.custom(start_date: Date.current, end_date: Date.current)
    expenses_before = IncomeStatement.new(family).expense_totals(period: period).total

    inflow = brokerage.import_transaction(
      external_id: "plaid_brokerage_contribution", amount: -500, currency: "USD",
      date: Date.current, name: "Contribution", source: "plaid",
      investment_activity_label: "Contribution"
    )
    outflow = checking.import_transaction(
      external_id: "plaid_checking_to_brokerage", amount: 500, currency: "USD",
      date: Date.current, name: "Transfer to brokerage", source: "plaid"
    )
    family.auto_match_transfers!
    assert inflow.transaction.reload.transfer.present?, "expected the two legs to be auto-matched"
    inflow.transaction.transfer.confirm!

    # The next sync replays the brokerage row; the matched inflow keeps funds_movement.
    brokerage.import_transaction(
      external_id: "plaid_brokerage_contribution", amount: -500, currency: "USD",
      date: Date.current, name: "Contribution", source: "plaid",
      investment_activity_label: "Contribution"
    )
    assert_equal "funds_movement", inflow.transaction.reload.kind
    assert_equal "investment_contribution", outflow.transaction.reload.kind

    totals = InvestmentFlowStatement.new(family).period_totals(period: period)
    assert_equal Money.new(500, "USD"), totals.contributions

    expenses_after = IncomeStatement.new(family).expense_totals(period: period).total
    assert_equal 500, expenses_after - expenses_before, "the contribution is budgeted once, on the cash leg"
  end

  test "a matched provider withdrawal still counts once" do
    family = families(:dylan_family)
    period = Period.custom(start_date: Date.current, end_date: Date.current)

    outflow = accounts(:investment).entries.create!(
      name: "Withdrawal", amount: 300, date: Date.current, currency: "USD",
      entryable: Transaction.new(kind: "standard", investment_activity_label: "Withdrawal")
    )
    accounts(:depository).entries.create!(
      name: "From brokerage", amount: -300, date: Date.current, currency: "USD",
      entryable: Transaction.new(kind: "standard")
    )
    family.auto_match_transfers!
    assert outflow.transaction.reload.transfer.present?, "expected the two legs to be auto-matched"
    outflow.transaction.transfer.confirm!
    assert_equal "funds_movement", outflow.transaction.reload.kind

    totals = InvestmentFlowStatement.new(family).period_totals(period: period)
    assert_equal Money.new(300, "USD"), totals.withdrawals
    assert_equal Money.new(0, "USD"), totals.contributions
  end

  test "a split contribution counts once" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    contribution = create_flow(label: "Contribution", amount: -100, date: period.start_date)

    before = InvestmentFlowStatement.new(@family).period_totals(period: period).contributions
    contribution.split!([ { name: "Part 1", amount: -60 }, { name: "Part 2", amount: -40 } ])
    after = InvestmentFlowStatement.new(@family).period_totals(period: period).contributions

    assert_equal Money.new(100, "USD"), before
    assert_equal before, after
  end

  test "a split contribution confirmed as a transfer and then edited still counts once" do
    family = families(:dylan_family)
    period = Period.custom(start_date: Date.current, end_date: Date.current)
    inflow = accounts(:investment).entries.create!(
      name: "Contribution", amount: -250, date: Date.current, currency: "USD",
      entryable: Transaction.new(kind: "standard", investment_activity_label: "Contribution")
    )
    accounts(:depository).entries.create!(
      name: "Transfer out", amount: 250, date: Date.current, currency: "USD",
      entryable: Transaction.new(kind: "standard")
    )
    family.auto_match_transfers!
    transfer = inflow.transaction.reload.transfer
    assert transfer&.pending?, "expected a proposed match"

    inflow.split!([ { name: "Part 1", amount: -150 }, { name: "Part 2", amount: -100 } ])
    transfer.confirm!
    assert inflow.reload.resplit!([ { name: "Part 1", amount: -200 }, { name: "Part 2", amount: -50 } ])
    assert_equal %w[funds_movement funds_movement], Entry.where(parent_entry_id: inflow.id).map { _1.transaction.kind }

    totals = InvestmentFlowStatement.new(family).period_totals(period: period)
    assert_equal Money.new(250, "USD"), totals.contributions
  end

  test "a split contribution between investment accounts confirmed without editing stays out of contributions" do
    family = families(:dylan_family)
    period = Period.custom(start_date: Date.current, end_date: Date.current)
    split_then_confirm(family, from: accounts(:crypto), to: accounts(:investment))

    totals = InvestmentFlowStatement.new(family).period_totals(period: period)
    assert_equal Money.new(0, "USD"), totals.contributions
  end

  test "a split contribution between investment accounts still counts while its match is pending" do
    family = families(:dylan_family)
    period = Period.custom(start_date: Date.current, end_date: Date.current)
    split_then_confirm(family, from: accounts(:crypto), to: accounts(:investment), confirm: false)

    totals = InvestmentFlowStatement.new(family).period_totals(period: period)
    assert_equal Money.new(250, "USD"), totals.contributions
  end

  test "a split withdrawal between investment accounts confirmed without editing stays out of withdrawals" do
    family = families(:dylan_family)
    period = Period.custom(start_date: Date.current, end_date: Date.current)
    split_then_confirm(family, from: accounts(:investment), to: accounts(:crypto), label: "Withdrawal")

    totals = InvestmentFlowStatement.new(family).period_totals(period: period)
    assert_equal Money.new(0, "USD"), totals.withdrawals
  end

  test "a split investment contribution from a depository confirmed without editing counts once" do
    family = families(:dylan_family)
    period = Period.custom(start_date: Date.current, end_date: Date.current)
    split_then_confirm(family, from: accounts(:depository), to: accounts(:investment), kind: "investment_contribution")

    totals = InvestmentFlowStatement.new(family).period_totals(period: period)
    assert_equal Money.new(250, "USD"), totals.contributions
  end

  test "a one-time part of a split contribution from a depository stays out of contributions" do
    family = families(:dylan_family)
    period = Period.custom(start_date: Date.current, end_date: Date.current)
    inflow = split_then_confirm(family, from: accounts(:depository), to: accounts(:investment))
    inflow.child_entries.find_by!(amount: -100).transaction.update!(kind: "one_time")

    totals = InvestmentFlowStatement.new(family).period_totals(period: period)
    assert_equal Money.new(150, "USD"), totals.contributions
  end

  test "an unsplit contribution still counts beside the parts of a confirmed transfer leg" do
    family = families(:dylan_family)
    period = Period.custom(start_date: Date.current, end_date: Date.current)
    split_then_confirm(family, from: accounts(:crypto), to: accounts(:investment))
    accounts(:investment).entries.create!(
      name: "Contribution", amount: -40, date: Date.current, currency: "USD",
      entryable: Transaction.new(kind: "standard", investment_activity_label: "Contribution")
    )

    totals = InvestmentFlowStatement.new(family).period_totals(period: period)
    assert_equal Money.new(40, "USD"), totals.contributions
  end

  test "a split contribution from a depository confirmed without editing counts once" do
    family = families(:dylan_family)
    period = Period.custom(start_date: Date.current, end_date: Date.current)
    split_then_confirm(family, from: accounts(:depository), to: accounts(:investment))

    totals = InvestmentFlowStatement.new(family).period_totals(period: period)
    assert_equal Money.new(250, "USD"), totals.contributions
  end

  test "movements between investment and crypto accounts are not contributions" do
    family = families(:dylan_family)
    period = Period.custom(start_date: Date.current, end_date: Date.current)

    inflow = create_matched_contribution(family, from: accounts(:crypto), to: accounts(:investment))
    assert_equal "funds_movement", inflow.transaction.kind

    totals = InvestmentFlowStatement.new(family).period_totals(period: period)
    assert_equal Money.new(0, "USD"), totals.contributions
  end

  test "a matched contribution respects the viewer's account visibility" do
    family = families(:dylan_family)
    period = Period.custom(start_date: Date.current, end_date: Date.current)
    create_matched_contribution(family, from: accounts(:depository), to: accounts(:investment))

    member = users(:family_member)
    assert_not family.accounts.included_in_finances_for(member).include?(accounts(:investment))

    assert_equal Money.new(250, "USD"), InvestmentFlowStatement.new(family).period_totals(period: period).contributions
    assert_equal Money.new(0, "USD"), InvestmentFlowStatement.new(family, user: member).period_totals(period: period).contributions
  end

  test "period totals convert foreign currency flows to the family currency" do
    @family.update!(currency: "GBP")
    period = Period.custom(start_date: Date.new(2026, 3, 1), end_date: Date.new(2026, 3, 31))

    ExchangeRate.create!(from_currency: "USD", to_currency: "GBP", date: Date.new(2026, 3, 5), rate: 0.8)
    ExchangeRate.create!(from_currency: "SEK", to_currency: "GBP", date: Date.new(2026, 3, 1), rate: 0.075)

    create_flow(label: "Contribution", amount: -100, date: Date.new(2026, 3, 5), currency: "GBP")
    create_flow(label: "Contribution", amount: -100, date: Date.new(2026, 3, 5), currency: "USD")
    create_flow(label: "Contribution", amount: -1000, date: Date.new(2026, 3, 10), currency: "SEK")
    create_flow(label: "Withdrawal", amount: 50, date: Date.new(2026, 3, 5), currency: "USD")

    totals = InvestmentFlowStatement.new(@family, user: @user).period_totals(period: period)

    assert_equal Money.new(255, "GBP"), totals.contributions
    assert_equal Money.new(40, "GBP"), totals.withdrawals
    assert_equal Money.new(215, "GBP"), totals.net_flow
  end

  test "period totals omit foreign currency flows without a stored exchange rate" do
    @family.update!(currency: "GBP")
    period = Period.custom(start_date: Date.new(2026, 4, 1), end_date: Date.new(2026, 4, 30))

    create_flow(label: "Contribution", amount: -100, date: Date.new(2026, 4, 5), currency: "GBP")
    create_flow(label: "Contribution", amount: -10000, date: Date.new(2026, 4, 5), currency: "JPY")
    create_flow(label: "Withdrawal", amount: 5000, date: Date.new(2026, 4, 5), currency: "JPY")

    totals = InvestmentFlowStatement.new(@family, user: @user).period_totals(period: period)

    assert_equal Money.new(100, "GBP"), totals.contributions
    assert_equal Money.new(0, "GBP"), totals.withdrawals
    assert_equal Money.new(100, "GBP"), totals.net_flow
  end

  private
    def create_matched_contribution(family, from:, to:)
      inflow = to.entries.create!(
        name: "Contribution", amount: -250, date: Date.current, currency: "USD",
        entryable: Transaction.new(kind: "investment_contribution", investment_activity_label: "Contribution")
      )
      outflow = from.entries.create!(
        name: "Transfer out", amount: 250, date: Date.current, currency: "USD",
        entryable: Transaction.new(kind: "standard")
      )
      family.auto_match_transfers!
      assert inflow.transaction.reload.transfer.present?, "expected the two legs to be auto-matched"
      assert_equal outflow.transaction.id, inflow.transaction.transfer.outflow_transaction_id
      inflow.transaction.transfer.confirm!
      inflow
    end

    # Splits the labelled leg (the inflow for a Contribution, the outflow for a
    # Withdrawal) while its match is still pending, then confirms the match:
    # the parts keep the kind they were split with.
    def split_then_confirm(family, from:, to:, label: "Contribution", confirm: true, kind: "standard")
      contribution = label == "Contribution"
      inflow = to.entries.create!(
        name: "Transfer in", amount: -250, date: Date.current, currency: "USD",
        entryable: Transaction.new(kind: kind, investment_activity_label: (label if contribution))
      )
      outflow = from.entries.create!(
        name: "Transfer out", amount: 250, date: Date.current, currency: "USD",
        entryable: Transaction.new(kind: "standard", investment_activity_label: (label unless contribution))
      )
      family.auto_match_transfers!
      transfer = inflow.transaction.reload.transfer
      assert transfer&.pending?, "expected a proposed match"

      labelled = contribution ? inflow : outflow
      sign = contribution ? -1 : 1
      labelled.split!([ { name: "Part 1", amount: 150 * sign }, { name: "Part 2", amount: 100 * sign } ])
      transfer.confirm! if confirm
      assert_equal [ kind, kind ], Entry.where(parent_entry_id: labelled.id).map { _1.transaction.kind }
      labelled
    end

    def create_flow(label:, amount:, date:, account: @account, currency: "USD")
      account.entries.create!(
        name: label,
        amount: amount,
        date: date,
        currency: currency,
        entryable: Transaction.new(
          kind: "standard",
          investment_activity_label: label
        )
      )
    end

    def capture_sql_queries
      queries = []
      callback = lambda do |_name, _started, _finished, _unique_id, payload|
        next if payload[:cached]
        next if %w[SCHEMA TRANSACTION].include?(payload[:name])

        queries << payload[:sql].squish
      end

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        yield
      end

      queries
    end
end
