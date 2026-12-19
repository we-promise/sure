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

  test "refunds beyond the purchase are reported as income in its category, not lost" do
    Refund.link!(refund: @first_refund, purchase: @purchase)
    @purchase.entry.update!(amount: 50)

    assert_equal 0, clothing_expense(NOVEMBER)
    assert_equal 30, clothing_income(NOVEMBER)
    assert_equal 3045, statement.income_totals(period: DECEMBER).total
  end

  test "a refund with no purchase lowers spending in its own category and month" do
    create_transaction(account: @card, amount: 100, date: Date.new(2026, 12, 5), name: "Shoes", category: @clothing)
    @first_refund.update!(kind: "refund", category: @clothing)

    assert_equal 20, clothing_expense(DECEMBER)
    assert_equal 3045, statement.income_totals(period: DECEMBER).total
    assert_equal 200, clothing_expense(NOVEMBER)
  end

  test "a refund larger than its category's spending shows the surplus as income there" do
    @first_refund.update!(kind: "refund", category: @clothing)

    assert_equal 0, clothing_expense(DECEMBER)
    assert_equal 80, clothing_income(DECEMBER)
    assert_equal 0, statement.expense_totals(period: DECEMBER).total
    assert_equal 3125, statement.income_totals(period: DECEMBER).total
  end

  test "the daily series brings a refund with no purchase into its running total" do
    create_transaction(account: @card, amount: 100, date: Date.new(2026, 12, 7), name: "Shoes", category: @clothing)
    @second_refund.update!(kind: "refund", category: @clothing)

    december = statement.daily_expense_series(period: DECEMBER).to_h { |day| [ day.date.day, day.total.to_d ] }
    assert_equal({ 7 => 100, 12 => -45 }, december)
    assert_equal statement.expense_totals(period: DECEMBER).total, december.values.sum

    by_category = statement.daily_expense_series(period: DECEMBER, category_ids: [ @clothing.id ])
    assert_equal 55, by_category.sum(&:total)
  end

  test "the daily series leaves out a category its refunds turn into income" do
    create_transaction(account: @card, amount: 100, date: Date.new(2026, 12, 7), name: "Lamp", category: @salary)
    @first_refund.update!(kind: "refund", category: @clothing)

    assert_equal 100, statement.expense_totals(period: DECEMBER).total
    assert_equal 100, statement.daily_expense_series(period: DECEMBER).sum(&:total)
  end

  test "a month with only a refund is no spending in the stats" do
    @first_refund.update!(kind: "refund", category: @clothing)

    stats = IncomeStatement::CategoryStats.new(@family, interval: "month").call.select { |stat| stat.category_id == @clothing.id }.index_by(&:classification)
    assert_equal [ 200, 200 ], [ stats["expense"].avg, stats["expense"].median ]
    assert_equal 80, stats["income"].avg

    family = IncomeStatement::FamilyStats.new(@family, interval: "month").call.index_by(&:classification)
    assert_equal 200, family["expense"].avg
    assert_equal 3125, family["income"].avg
  end

  test "the account Sankey counts a refund through a purchase in another account" do
    link_both

    november = IncomeStatement::AccountSankey.new(statement, period: NOVEMBER).as_json
    assert_equal [ "0.0", "75.0" ], [ november[:income], november[:spending] ]

    december = IncomeStatement::AccountSankey.new(statement, period: DECEMBER).as_json
    assert_equal [ "3000.0", "0.0" ], [ december[:income], december[:spending] ]
    assert_equal [ "account_#{@checking.id}" ], december[:nodes].select { |node| node[:kind] == "account" }.pluck(:id)
  end

  test "a report without the purchase's account counts the refund on its own row" do
    create_transaction(account: @checking, amount: 100, date: Date.new(2026, 12, 5), name: "Shoes", category: @clothing)
    link_both
    checking_only = IncomeStatement.new(@family, accounts: [ @checking ])

    assert_equal 0, checking_only.expense_totals(period: DECEMBER).total
    assert_equal 3025, checking_only.income_totals(period: DECEMBER).total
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

    assert_includes Transaction.joins(:entry).excluding_refunds_given_back(purchase_account_ids: [ @checking.id ]), @first_refund
    assert_not_includes Transaction.joins(:entry).excluding_refunds_given_back(purchase_account_ids: [ @checking.id, @card.id ]), @first_refund
  end

  test "Reports leave out the row of a refund that gives nothing back yet" do
    link_both
    @second_refund.update!(extra: { "plaid" => { "pending" => true } })
    later = create_transaction(account: @checking, amount: -10, date: Date.new(2026, 12, 24)).transaction
    Refund.link!(refund: later, purchase: @purchase)

    kept = Transaction.joins(:entry).excluding_refunds_given_back(purchase_account_ids: [ @checking.id, @card.id ])
    assert_includes kept, @purchase
    [ @first_refund, @second_refund, later ].each { |refund| assert_not_includes kept, refund }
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

    def clothing_income(period)
      statement.income_totals(period: period).category_totals.find { |ct| ct.category.id == @clothing.id }&.total || 0
    end

    def clothing_expense(period)
      statement.expense_totals(period: period).category_totals.find { |ct| ct.category.id == @clothing.id }&.total || 0
    end
end
