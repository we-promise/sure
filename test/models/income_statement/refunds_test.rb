require "test_helper"

# A linked refund counts through its purchase: the purchase at its net cost
# in its own month and category, the refund never as income. Carries the
# example from the refunds proposal: $200 of clothes in November, $80 and $45
# back in December.
class IncomeStatement::RefundsTest < ActiveSupport::TestCase
  include EntriesTestHelper

  NOVEMBER = Period.custom(start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 30))
  DECEMBER = Period.custom(start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 31))

  setup do
    travel_to Date.new(2026, 12, 20)

    @family = families(:empty)
    @clothing = @family.categories.create!(name: "Clothing")
    @salary = @family.categories.create!(name: "Salary")
    @checking = @family.accounts.create!(name: "Checking", currency: "USD", balance: 5000, accountable: Depository.new)
    @card = @family.accounts.create!(name: "Card", currency: "USD", balance: 1000, accountable: CreditCard.new)

    @purchase = create_transaction(account: @card, amount: 200, date: Date.new(2026, 11, 3), name: "Zalando", category: @clothing).transaction
    @first_refund = create_transaction(account: @checking, amount: -80, date: Date.new(2026, 12, 3), name: "Zalando refund").transaction
    @second_refund = create_transaction(account: @checking, amount: -45, date: Date.new(2026, 12, 12), name: "Zalando refund").transaction
    create_transaction(account: @checking, amount: -3000, date: Date.new(2026, 12, 1), name: "Salary", category: @salary)
  end

  test "before linking, the refunds are income and the purchase costs its full amount" do
    assert_equal 200, clothing_expense(NOVEMBER)
    assert_equal 3125, statement.income_totals(period: DECEMBER).total
  end

  test "linked refunds lower the purchase's month and never count as income" do
    link_both

    assert_equal 75, clothing_expense(NOVEMBER)
    assert_equal 75, statement.expense_totals(period: NOVEMBER).total
    assert_equal 3000, statement.income_totals(period: DECEMBER).total
    assert_equal 0, statement.expense_totals(period: DECEMBER).total
  end

  test "the net category totals behind budgets and both Sankeys use the net cost" do
    link_both

    clothing = statement.net_category_totals(period: NOVEMBER).net_expense_categories.find { |ct| ct.category.id == @clothing.id }
    assert_equal 75, clothing.total

    december = IncomeStatement::CategoryNetting.new(statement, period: DECEMBER).groups
    clothing_group = december.find { |group| group[:category].id == @clothing.id }
    assert clothing_group.nil? || clothing_group[:direct].zero?, "December's Sankey should show nothing for Clothing"
  end

  test "the budget for the purchase's month shows the net cost" do
    link_both
    budget = Budget.find_or_bootstrap(@family, start_date: NOVEMBER.start_date)
    budget.sync_budget_categories

    assert_equal 75, budget.budget_category_actual_spending(budget.budget_categories.find_by!(category: @clothing))
  end

  test "daily and monthly series count the net cost on the purchase's day" do
    link_both

    november = statement.daily_expense_series(period: NOVEMBER)
    assert_equal 75, november.find { |day| day.date == Date.new(2026, 11, 3) }.total.to_d
    assert statement.daily_expense_series(period: DECEMBER).sum { |day| day.total.to_d }.zero?

    months = statement.monthly_income_expense_totals(period: Period.custom(start_date: NOVEMBER.start_date, end_date: DECEMBER.end_date))
    assert_equal 75, months[Date.new(2026, 11, 1)][:expense]
    assert_equal 3000, months[Date.new(2026, 12, 1)][:income]
  end

  test "spending stats use the net cost" do
    link_both

    stats = IncomeStatement::CategoryStats.new(@family, interval: "month").call
    november_clothing = stats.find { |stat| stat.category_id == @clothing.id && stat.classification == "expense" }
    assert_equal 75, november_clothing.avg

    assert_not IncomeStatement::FamilyStats.new(@family, interval: "month").call.find { |stat| stat.classification == "income" }.avg > 3000
  end

  test "a purchase never counts below zero" do
    Refund.link!(refund: @first_refund, purchase: @purchase)
    @purchase.entry.update!(amount: 50)

    assert_equal 0, clothing_expense(NOVEMBER)
    assert_equal 3045, statement.income_totals(period: DECEMBER).total
  end

  test "a refund in another currency counts at the rate on its own date" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.new(2026, 12, 3), rate: 1.25)
    euro_refund = create_transaction(account: @checking, amount: -40, currency: "EUR", date: Date.new(2026, 12, 3)).transaction
    Refund.link!(refund: euro_refund, purchase: @purchase)

    assert_equal 150, clothing_expense(NOVEMBER)
  end

  test "a refund with no exchange rate gives nothing back and is still not income" do
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    euro_refund = create_transaction(account: @checking, amount: -40, currency: "EUR", date: Date.new(2026, 12, 3)).transaction
    Refund.link!(refund: euro_refund, purchase: @purchase)

    assert_equal 200, clothing_expense(NOVEMBER)
    assert_equal 3125, statement.income_totals(period: DECEMBER).total
  end

  test "an excluded purchase takes its refunds out of reports with it" do
    link_both
    @purchase.entry.update!(excluded: true)

    assert_equal 0, statement.expense_totals(period: NOVEMBER).total
    assert_equal 3000, statement.income_totals(period: DECEMBER).total
  end

  test "an excluded or pending refund gives nothing back yet" do
    link_both
    @first_refund.entry.update!(excluded: true)
    @second_refund.update!(extra: { "plaid" => { "pending" => true } })

    assert_equal 200, clothing_expense(NOVEMBER)
  end

  test "a suggested refund changes nothing until it is confirmed" do
    Refund.create!(inflow_transaction: @first_refund, outflow_transaction: @purchase, status: "pending")

    assert_equal 200, clothing_expense(NOVEMBER)
    assert_equal 3080 + 45, statement.income_totals(period: DECEMBER).total
  end

  test "linking a refund refreshes cached totals" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    assert_equal 200, clothing_expense(NOVEMBER)

    travel 1.second
    Refund.link!(refund: @first_refund, purchase: @purchase)

    assert_equal 120, clothing_expense(NOVEMBER)
  end

  test "rollover never turns a refund into extra budget" do
    Refund.link!(refund: @first_refund, purchase: @purchase)
    budget = Budget.find_or_bootstrap(@family, start_date: NOVEMBER.start_date)
    budget.sync_budget_categories
    @purchase.entry.update!(amount: 30)

    budget = Budget.find(budget.id)
    assert_equal 0, budget.budget_category_actual_spending(budget.budget_categories.find_by!(category: @clothing))
  end

  test "a refund dated after today gives nothing back until its date" do
    later = create_transaction(account: @checking, amount: -80, date: Date.new(2026, 12, 24), name: "Zalando refund").transaction
    Refund.link!(refund: later, purchase: @purchase)

    assert_equal 200, clothing_expense(NOVEMBER)

    travel_to Date.new(2026, 12, 24)
    assert_equal 120, clothing_expense(NOVEMBER)
  end

  test "a refund in an account left out of reports gives nothing back" do
    link_both
    @checking.update!(exclude_from_reports: true)

    assert_equal 200, clothing_expense(NOVEMBER)
  end

  test "a link counts only when the report covers both accounts" do
    link_both

    assert_equal 200, IncomeStatement.new(@family, accounts: [ @card ]).expense_totals(period: NOVEMBER).total
    assert_equal 3125, IncomeStatement.new(@family, accounts: [ @checking ]).income_totals(period: DECEMBER).total
  end

  test "the currencies behind the totals include a refund's, so a missing rate shows" do
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    euro_refund = create_transaction(account: @checking, amount: -40, currency: "EUR", date: Date.new(2026, 12, 3)).transaction
    Refund.link!(refund: euro_refund, purchase: @purchase)

    assert_includes statement.reportable_currencies(period: NOVEMBER), "EUR"
  end

  test "Reports' refunded totals count refunds in the given accounts, up to today" do
    link_both
    later = create_transaction(account: @checking, amount: -10, date: Date.new(2026, 12, 24)).transaction
    Refund.link!(refund: later, purchase: @purchase)

    assert_equal 125, Refund.refunded_totals([ @purchase.id ], currency: "USD", account_ids: [ @checking.id, @card.id ])[@purchase.id]
    assert_empty Refund.refunded_totals([ @purchase.id ], currency: "USD", account_ids: [ @card.id ])
  end

  test "Reports keep a refund's row when its purchase is outside the report" do
    link_both

    assert_includes Transaction.excluding_refunds_given_back(purchase_account_ids: [ @checking.id ]), @first_refund
    assert_not_includes Transaction.excluding_refunds_given_back(purchase_account_ids: [ @card.id ]), @first_refund
  end

  test "Reports keep the row of a refund that gives nothing back yet" do
    link_both
    @second_refund.update!(extra: { "plaid" => { "pending" => true } })
    later = create_transaction(account: @checking, amount: -10, date: Date.new(2026, 12, 24)).transaction
    Refund.link!(refund: later, purchase: @purchase)

    kept = Transaction.excluding_refunds_given_back(purchase_account_ids: [ @card.id ])
    assert_includes kept, @second_refund
    assert_includes kept, later
    assert_not_includes kept, @first_refund
  end

  test "an account filter on the totals narrows the link rule too" do
    link_both

    assert_equal 200, statement.totals_for(NOVEMBER, account_ids: [ @card.id ]).expense_money.amount
    assert_equal 3125, statement.totals_for(DECEMBER, account_ids: [ @checking.id ]).income_money.amount
    assert_equal 75, statement.totals_for(NOVEMBER, account_ids: [ @card.id, @checking.id ]).expense_money.amount
  end

  test "the totals cache keeps an account-narrowed result apart" do
    link_both
    scope = @family.transactions.visible
    range = NOVEMBER.date_range

    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)

    assert_equal 75, statement.totals(transactions_scope: scope, date_range: range).expense_money.amount
    assert_equal 200, statement.totals(transactions_scope: scope, date_range: range, account_ids: [ @card.id ]).expense_money.amount
  end

  test "the stats count a link in a disabled account as they count its rows" do
    link_both
    @card.update_column(:status, "disabled")

    income = IncomeStatement::FamilyStats.new(@family, interval: "month").call.find { |stat| stat.classification == "income" }
    assert_equal 3000, income.avg
    clothing = IncomeStatement::CategoryStats.new(@family, interval: "month").call.find { |stat| stat.category_id == @clothing.id && stat.classification == "expense" }
    assert_equal 75, clothing.avg
  end

  private
    def statement
      IncomeStatement.new(@family)
    end

    def link_both
      Refund.link!(refund: @first_refund, purchase: @purchase)
      Refund.link!(refund: @second_refund, purchase: @purchase)
    end

    def clothing_expense(period)
      statement.expense_totals(period: period).category_totals.find { |ct| ct.category.id == @clothing.id }&.total || 0
    end
end
