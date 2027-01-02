require "test_helper"

# Direct unit tests for the paycheck-flow pipeline units extracted from
# PaycheckFlowPlanner (seams i/ii/iv). The end-to-end behavior is covered by
# the controller + request specs; these exercise the units in isolation, with
# particular attention to the budgets-linked recommendation section (c).
class PaycheckFlowUnitsTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @budget = @family.budgets.where.not(budgeted_spending: nil).order(start_date: :desc).first
  end

  # Seam (iv), section (c): a budget category the diagram does not fund
  # surfaces as a savings suggestion row.
  test "RecommendationBuilder surfaces an unfunded budget category" do
    category = @family.categories.create!(name: "Pet Savings", color: "#0d9488")
    @budget.budget_categories.create!(category: category, budgeted_spending: 120, currency: "USD")

    rows = PaycheckFlow::RecommendationBuilder.build(@family, user: users(:family_admin))
    row = rows.find { |r| r[:type] == "budget_category" && r[:name] == "Pet Savings" }

    assert_not_nil row, "an unfunded budget category should produce a budget_category row"
    assert_equal "savings", row[:kind]
    assert_equal category.id, row[:category_id]
    assert_nil row[:amount_cents]
  end

  # Seam (iv), section (c): a budget category an allocation already names is
  # excluded (the match is case-insensitive against allocation names).
  test "RecommendationBuilder excludes a budget category an allocation already names" do
    category = @family.categories.create!(name: "Emergency Fund", color: "#0d9488")
    @budget.budget_categories.create!(category: category, budgeted_spending: 120, currency: "USD")
    @family.plan_allocations.create!(
      name: "emergency fund", kind: "fun_money", mode: "specific",
      value_cents: 5_000, cadence: "monthly", auto_transfer: false,
      account: accounts(:depository)
    )

    rows = PaycheckFlow::RecommendationBuilder.build(@family, user: users(:family_admin))
    names = rows.select { |r| r[:type] == "budget_category" }.map { |r| r[:name].to_s.downcase }

    refute_includes names, "emergency fund"
  end

  # Seam (i): income-series construction returns the declared per-paycheck
  # series for the month (occurrences landing in the window).
  test "IncomeSeriesBuilder.for_month returns the declared income series" do
    month = Date.new(2026, 11, 1)
    series = @family.recurring_transactions.create!(
      name: "Unit Test Payroll", account: accounts(:depository), amount: 1000,
      currency: "USD", expected_day_of_month: 6,
      last_occurrence_date: Date.new(2026, 9, 6),
      next_expected_date: Date.new(2026, 12, 20),
      status: "active", bill_type: "income", manual: true
    )
    due = Date.new(2026, 11, 6)
    series.recurring_occurrences.create!(
      family: @family, due_on: due, original_due_on: due, currency: "USD",
      expected_amount: 1000, status: "scheduled"
    )

    incomes = PaycheckFlow::IncomeSeriesBuilder.for_month(family: @family, month: month, user: users(:family_admin))
    entry = incomes.find { |i| i[:id] == series.id }

    assert_not_nil entry, "the declared income series should appear in the month"
    assert_equal [ due ], entry[:occurrences].map { |o| o[:date] }
    assert_operator entry[:occurrences].first[:amount_cents], :>, 0
  end

  # Seam (ii), P1-2 regression: a destination account forces bill_type
  # "transfer" (derive_transfer_bill_type), so the obligations whitelist must
  # admit "transfer" or loan / credit-card payoff transfers silently vanish
  # from the plan. The debt_accounts merge still excludes transfers to
  # non-debt accounts (the savings auto-transfer below stays out).
  test "obligations_by_account includes transfer-shaped debt payoffs, excludes non-debt transfers" do
    @family.recurring_transactions.create!(
      name: "Card Payoff", account: accounts(:depository),
      destination_account: accounts(:credit_card),
      amount: 400, currency: "USD", expected_day_of_month: 5,
      last_occurrence_date: 1.month.ago.to_date, next_expected_date: 5.days.from_now.to_date,
      status: "active"
    )
    @family.recurring_transactions.create!(
      name: "Savings Auto-Transfer", account: accounts(:depository),
      destination_account: accounts(:investment),
      amount: 250, currency: "USD", expected_day_of_month: 5,
      last_occurrence_date: 1.month.ago.to_date, next_expected_date: 5.days.from_now.to_date,
      status: "active"
    )

    obligations = PaycheckFlow::PlanConstraints.obligations_by_account(family: @family, user: users(:family_admin))

    # netflix 15.99 (1599c) + the card payoff transfer 400.00 (40000c) both
    # land under the SOURCE account (depository); the savings transfer (25000c)
    # is excluded by the debt_accounts merge, so investment is not a key.
    assert_equal BigDecimal(41_599), obligations[accounts(:depository).id]
    refute obligations.key?(accounts(:investment).id)
  end

  # Seam (iv), section (b), cycle-3 item 5 (B3a) regression: a debt-role
  # account whose autofill name ("Pay off <name>") is already used by an
  # allocation sourced from a DIFFERENT account must not be re-suggested. The
  # exclusion compares both the raw name and the debt autofill name.
  test "RecommendationBuilder does not re-suggest a debt account already named by another allocation" do
    credit_card = accounts(:credit_card)
    credit_card.update!(plan_role: "credit_card_payoff")
    # A second debt-role account with NO allocation: the positive control that
    # section (b) still suggests role accounts in general.
    loan = accounts(:loan)
    loan.update!(plan_role: "loan_payoff")

    # An allocation that already carries the credit card's autofill name, but is
    # sourced from the depository (a different account).
    @family.plan_allocations.create!(
      name: "Pay off Credit Card", kind: "debt", mode: "specific",
      value_cents: 5_000, cadence: "monthly", auto_transfer: false,
      account: accounts(:depository)
    )

    rows = PaycheckFlow::RecommendationBuilder.build(@family, user: users(:family_admin))
    account_rows = rows.select { |r| r[:type] == "account" }

    refute_includes account_rows.map { |r| r[:name] }, "Pay off Credit Card",
      "the debt autofill name is already used; the credit card must not be re-suggested"
    assert_includes account_rows.map { |r| r[:name] }, "Pay off Mortgage Loan",
      "an un-suggested debt role account is still offered"
  end

  # Seam (ii), cycle-4 (B3b) regression: obligations_by_account sums every
  # active bill's monthly_equivalent_amount, which reads recurrence_rules
  # through Schedule.for / FrequencyPreset.detect. Without a preload that is
  # one recurrence_rules query per bill; the includes on the relation makes it
  # a single batch query regardless of bill count. Mirrors the bills "all"
  # view regression (bills_controller_test.rb "loads recurrence rules in one
  # query regardless of bill count").
  test "obligations_by_account preloads recurrence rules (one batch query, not one per bill)" do
    3.times do |i|
      @family.recurring_transactions.create!(
        name: "Rules bill #{i}", account: accounts(:depository),
        amount: 10 + i, currency: "USD", expected_day_of_month: 5,
        last_occurrence_date: 1.month.ago.to_date,
        next_expected_date: 5.days.from_now.to_date,
        status: "active", bill_type: "subscription"
      )
    end

    rule_queries = []
    callback = ->(*, payload) { rule_queries << payload[:sql] if payload[:sql].include?('FROM "recurrence_rules"') }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      PaycheckFlow::PlanConstraints.obligations_by_account(family: @family, user: users(:family_admin))
    end

    # One batch preload for the whole family (fixtures + the three bills
    # above), not one query per bill.
    assert_operator rule_queries.size, :<=, 1
  end

  # Seam (ii), cycle-6 residual [27]: required_amount_rows resolves each
  # required allocation's amount from the linked series' monthly_equivalent_
  # amount, which reads recurrence_rules through Schedule.for. Without a
  # preload that is one recurrence_rules query per series on the graph path;
  # the includes makes it a single batch query. Mirrors the B3b
  # obligations_by_account regression above.
  test "required_amount_rows preloads recurrence rules (one batch query, not one per series)" do
    3.times do |i|
      series = @family.recurring_transactions.create!(
        name: "Rules rent #{i}", account: accounts(:depository),
        amount: 100 + i, currency: "USD", expected_day_of_month: 5,
        last_occurrence_date: 1.month.ago.to_date,
        next_expected_date: 5.days.from_now.to_date,
        status: "active", bill_type: "bill"
      )
      @family.plan_allocations.create!(
        name: "Rent #{i}", kind: "bill", mode: "required",
        value_cents: nil, cadence: "monthly", auto_transfer: false,
        account: accounts(:depository), recurring_transaction: series
      )
    end

    rule_queries = []
    callback = ->(*, payload) { rule_queries << payload[:sql] if payload[:sql].include?('FROM "recurrence_rules"') }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      PaycheckFlow::PlanConstraints.required_amount_rows(@family, user: users(:family_admin))
    end

    assert_operator rule_queries.size, :<=, 1
  end

  # Seam (ii), cycle-6 (Bucket 3): a parent's fan-out target the requester
  # cannot access is filtered out of the shadow, so the graph never plans a
  # transfer into a bank outside the requester's scope (extends P1-1).
  test "graph_shadow filters fan-out targets to the requester's accessible accounts" do
    parent = accounts(:depository)
    accessible_child = @family.accounts.create!(
      name: "Accessible Fan-out", owner: users(:family_admin),
      currency: "USD", balance: 0, accountable: Depository.new, status: "active",
      parent_account: parent
    )
    private_child = @family.accounts.create!(
      name: "Partner Fan-out", owner: users(:family_member),
      currency: "USD", balance: 0, accountable: Depository.new, status: "active",
      parent_account: parent
    )
    parent.update!(auto_transfer_target_ids: [ accessible_child.id, private_child.id ])

    shadow = PaycheckFlow::PlanConstraints.graph_shadow(@family, user: users(:family_admin))
    targets = shadow[:auto_transfer_targets][parent.id]

    assert_includes targets, accessible_child.id
    refute_includes targets, private_child.id
  end

  # Seam (ii), cycle-6 (Bucket 3): linked_bank_counts counts only the
  # income->bank edges whose bank the requester can access, so the graph's
  # link-limit warning reflects the requester's own linked banks (extends
  # P1-1). The shipped plan() path does not read this key.
  test "graph_shadow scopes linked_bank_counts to the requester's accessible accounts" do
    income = @family.recurring_transactions.create!(
      name: "Linked Payroll", account: accounts(:depository), amount: 2000,
      currency: "USD", expected_day_of_month: 6,
      last_occurrence_date: 1.month.ago.to_date,
      next_expected_date: 5.days.from_now.to_date,
      status: "active", bill_type: "income", manual: true
    )
    private_bank = @family.accounts.create!(
      name: "Partner Bank", owner: users(:family_member),
      currency: "USD", balance: 0, accountable: Depository.new, status: "active"
    )
    @family.income_account_allocations.create!(income_series: income, account: accounts(:depository), mode: "required")
    @family.income_account_allocations.create!(income_series: income, account: private_bank, mode: "required")

    shadow = PaycheckFlow::PlanConstraints.graph_shadow(@family, user: users(:family_admin))
    count = shadow[:linked_bank_counts][income.id]

    assert_equal 1, count, "only the requester-accessible bank is counted"
  end
end
