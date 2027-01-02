require "test_helper"

class IncomeStatementTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:empty)

    @income_category = @family.categories.create! name: "Income"
    @food_category = @family.categories.create! name: "Food"
    @groceries_category = @family.categories.create! name: "Groceries", parent: @food_category

    @checking_account = @family.accounts.create! name: "Checking", currency: @family.currency, balance: 5000, accountable: Depository.new
    @credit_card_account = @family.accounts.create! name: "Credit Card", currency: @family.currency, balance: 1000, accountable: CreditCard.new
    @loan_account = @family.accounts.create! name: "Mortgage", currency: @family.currency, balance: 50000, accountable: Loan.new

    create_transaction(account: @checking_account, amount: -1000, category: @income_category)
    create_transaction(account: @checking_account, amount: 200, category: @groceries_category)
    create_transaction(account: @credit_card_account, amount: 300, category: @groceries_category)
    create_transaction(account: @credit_card_account, amount: 400, category: @groceries_category)
  end

  test "a new statement invalidates daily series when the family currency changes" do
    statement = IncomeStatement.new(@family)
    period = Period.last_30_days

    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    IncomeStatement::DailyExpenseTotals.expects(:new).twice.returns(stub(call: []))

    statement.daily_expense_series(period: period)
    @family.update!(currency: "EUR")
    IncomeStatement.new(@family).daily_expense_series(period: period)
  end

  test "a new statement invalidates family_stats when the family currency changes" do
    statement = IncomeStatement.new(@family)

    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    IncomeStatement::FamilyStats.expects(:new).twice.returns(stub(call: []))

    statement.send(:family_stats)
    @family.update!(currency: "EUR")
    IncomeStatement.new(@family).send(:family_stats)
  end

  test "a new statement invalidates category_stats when the family currency changes" do
    statement = IncomeStatement.new(@family)

    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    IncomeStatement::CategoryStats.expects(:new).twice.returns(stub(call: []))

    statement.send(:category_stats)
    @family.update!(currency: "EUR")
    IncomeStatement.new(@family).send(:category_stats)
  end

  test "family_stats and category_stats are served from cache when nothing has changed" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    IncomeStatement::FamilyStats.expects(:new).once.returns(stub(call: []))
    IncomeStatement::CategoryStats.expects(:new).once.returns(stub(call: []))

    statement1 = IncomeStatement.new(@family)
    statement1.send(:family_stats)
    statement1.send(:category_stats)

    statement2 = IncomeStatement.new(@family.reload)
    statement2.send(:family_stats)
    statement2.send(:category_stats)
  end

  test "cache freshness key changes through account deletion lifecycle and does not revert" do
    empty_account = @family.accounts.create!(
      name: "Empty Account",
      currency: @family.currency,
      balance: 0,
      accountable: Depository.new
    )

    @checking_account.touch
    k0 = IncomeStatement.new(@family.reload).send(:cache_freshness_key)

    empty_account.mark_for_deletion!
    k1 = IncomeStatement.new(@family.reload).send(:cache_freshness_key)

    empty_account.destroy!
    k2 = IncomeStatement.new(@family.reload).send(:cache_freshness_key)

    assert_not_equal k0, k1
    assert_not_equal k1, k2
    # Regression assertion for #4200: ensure key does not revert to pre-deletion state (k0)
    assert_not_equal k0, k2
  end

  test "family_stats and category_stats caches invalidate across empty account deletion lifecycle without reverting" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)

    travel_to Time.current do
      @family.accounts.update_all(updated_at: 2.days.ago)
      empty_account = @family.accounts.create!(
        name: "Empty Account",
        balance: 0,
        currency: @family.currency,
        accountable: Depository.new
      )
      empty_account.update_columns(updated_at: 2.days.ago)

      # K0 (Initial) -> K1 (Pending Deletion) -> K2 (Destroyed): all 3 states must miss cache and recompute
      IncomeStatement::FamilyStats.expects(:new).times(3).returns(stub(call: []))
      IncomeStatement::CategoryStats.expects(:new).times(3).returns(stub(call: []))

      # 1. Initial state (K0)
      IncomeStatement.new(@family.reload).send(:family_stats)
      IncomeStatement.new(@family.reload).send(:category_stats)

      # 2. Marked for deletion (K1)
      empty_account.update!(status: "pending_deletion")
      IncomeStatement.new(@family.reload).send(:family_stats)
      IncomeStatement.new(@family.reload).send(:category_stats)

      # 3. Destroyed (K2) - must not revert back to K0's cached value
      empty_account.destroy!
      IncomeStatement.new(@family.reload).send(:family_stats)
      IncomeStatement.new(@family.reload).send(:category_stats)
    end
  end

  test "a new statement invalidates daily series when exchange rates change" do
    statement = IncomeStatement.new(@family)
    period = Period.last_30_days

    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    IncomeStatement::DailyExpenseTotals.expects(:new).twice.returns(stub(call: []))

    statement.daily_expense_series(period: period)

    travel 1.second do
      ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: Date.current, rate: 0.9)
      IncomeStatement.new(@family).daily_expense_series(period: period)
    end
  end

  test "a new day invalidates cached daily series, family stats and category stats" do
    period = Period.last_30_days

    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    IncomeStatement::DailyExpenseTotals.expects(:new).twice.returns(stub(call: []))
    IncomeStatement::FamilyStats.expects(:new).twice.returns(stub(call: []))
    IncomeStatement::CategoryStats.expects(:new).twice.returns(stub(call: []))

    # Scheduled entries are excluded as of "today", so a result cached
    # yesterday must not be served once one of them has arrived.
    [ Date.current, Date.current + 1.day ].each do |day|
      travel_to day do
        statement = IncomeStatement.new(@family)
        statement.daily_expense_series(period: period)
        statement.median_income
        statement.median_expense(category: @food_category)
      end
    end
  end

  test "daily series narrows to categories, a parent covering its subcategories" do
    period = Period.last_30_days
    rent = @family.categories.create! name: "Rent"
    create_transaction(account: @checking_account, amount: 50, category: @food_category)
    create_transaction(account: @checking_account, amount: 700, category: rent)
    create_transaction(account: @checking_account, amount: 15)
    statement = IncomeStatement.new(@family)

    total = ->(category_ids) { statement.daily_expense_series(period: period, category_ids: category_ids).sum(&:total) }

    assert_equal 50 + 200 + 300 + 400, total.call([ @food_category.id ])
    assert_equal 200 + 300 + 400, total.call([ @groceries_category.id ])
    assert_equal 15, total.call([ Category::UNCATEGORIZED_FILTER_VALUE ])
    assert_equal 700 + 15, total.call([ rent.id, Category::UNCATEGORIZED_FILTER_VALUE ])
    assert_equal statement.daily_expense_series(period: period).sum(&:total),
      total.call([ @food_category.id, rent.id, Category::UNCATEGORIZED_FILTER_VALUE ])
  end

  test "daily expense category ids list the categories with spending, nil for uncategorized" do
    create_transaction(account: @checking_account, amount: 15)

    ids = IncomeStatement.new(@family).daily_expense_category_ids(period: Period.last_30_days)

    # The income category's only transaction is income, and Food has spending
    # only through its subcategory.
    assert_equal [ @groceries_category.id, nil ].to_set, ids.to_set
  end

  test "category-filtered daily series share one cached query per period, whatever the selection" do
    period = Period.last_30_days
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)

    IncomeStatement::DailyExpenseTotals.expects(:new).with(@family, has_entry(by_category: true)).once.returns(
      stub(call: [
        IncomeStatement::DailyExpenseTotals::CategoryDailyTotal.new(date: Date.current, category_id: @groceries_category.id, total: 900),
        IncomeStatement::DailyExpenseTotals::CategoryDailyTotal.new(date: Date.current, category_id: nil, total: 15)
      ])
    )

    assert_equal [ 900 ], IncomeStatement.new(@family).daily_expense_series(period: period, category_ids: [ @food_category.id ]).map(&:total)
    assert_equal [ 15 ], IncomeStatement.new(@family).daily_expense_series(period: period, category_ids: [ Category::UNCATEGORIZED_FILTER_VALUE ]).map(&:total)
    assert_equal [ @groceries_category.id, nil ], IncomeStatement.new(@family).daily_expense_category_ids(period: period)
  end

  test "a new statement invalidates category-filtered daily series when entries change" do
    period = Period.last_30_days
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    IncomeStatement::DailyExpenseTotals.expects(:new).twice.returns(stub(call: []))

    IncomeStatement.new(@family).daily_expense_series(period: period, category_ids: [ @food_category.id ])
    create_transaction(account: @checking_account, amount: 10, category: @food_category)
    IncomeStatement.new(@family).daily_expense_series(period: period, category_ids: [ @food_category.id ])
  end

  test "upgrading skips serialized totals from before the month field was added" do
    cache = ActiveSupport::Cache::MemoryStore.new(coder: Marshal)
    Rails.stubs(:cache).returns(cache)
    statement = IncomeStatement.new(@family)
    date_range = Period.last_30_days.date_range
    scope = @family.transactions.visible.excluding_pending.merge(Entry.excluding_scheduled)
    legacy_key = [
      "income_statement", "totals_query", "v2", ExchangeRate::CONVERSION_CACHE_VERSION,
      @family.id, statement.user&.id, statement.send(:included_account_ids_hash),
      Digest::MD5.hexdigest(scope.to_sql), date_range.begin, date_range.end,
      *statement.send(:cache_freshness_key)
    ]

    # Serialize the actual pre-upgrade shape under its original constant name.
    current_row = IncomeStatement::Totals.const_get(:TotalsRow)
    begin
      IncomeStatement::Totals.send(:remove_const, :TotalsRow)
      legacy_row = IncomeStatement::Totals.const_set(:TotalsRow, Data.define(
        :parent_category_id, :category_id, :classification, :total,
        :transactions_count, :is_uncategorized_investment
      ))
      cache.write(legacy_key, [ legacy_row.new(
        parent_category_id: nil, category_id: nil, classification: "expense",
        total: 999, transactions_count: 1, is_uncategorized_investment: false
      ) ])
    ensure
      IncomeStatement::Totals.send(:remove_const, :TotalsRow)
      IncomeStatement::Totals.const_set(:TotalsRow, current_row)
      IncomeStatement::Totals.private_constant :TotalsRow
    end

    assert_raises(TypeError) { cache.read(legacy_key) }

    2.times do
      totals = IncomeStatement.new(@family).totals(date_range: date_range)
      assert_equal Money.new(1000, @family.currency), totals.income_money
      assert_equal Money.new(900, @family.currency), totals.expense_money
      assert_equal 4, totals.transactions_count
    end
  end

  test "calculates totals for transactions" do
    income_statement = IncomeStatement.new(@family)
    totals = income_statement.totals(date_range: Period.last_30_days.date_range)
    assert_equal Money.new(1000, @family.currency), totals.income_money
    assert_equal Money.new(200 + 300 + 400, @family.currency), totals.expense_money
    assert_equal 4, totals.transactions_count
  end

  test "calculates expenses for a period" do
    income_statement = IncomeStatement.new(@family)
    expense_totals = income_statement.expense_totals(period: Period.last_30_days)

    expected_total_expense = 200 + 300 + 400

    assert_equal expected_total_expense, expense_totals.total
    assert_equal expected_total_expense, expense_totals.category_totals.find { |ct| ct.category.id == @groceries_category.id }.total
    assert_equal expected_total_expense, expense_totals.category_totals.find { |ct| ct.category.id == @food_category.id }.total
  end

  test "monthly totals exclude scheduled entries until their date arrives" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all

    travel_to Date.current.beginning_of_month + 14.days do
      create_transaction(account: @checking_account, amount: 100, date: Date.current)
      create_transaction(account: @checking_account, amount: 250, date: Date.tomorrow)
      period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
      month = Date.current.beginning_of_month
      statement = IncomeStatement.new(@family)

      assert_equal 100, statement.monthly_income_expense_totals(period: period).fetch(month)[:expense]
      assert_equal statement.expense_totals(period: period).total,
                   statement.monthly_income_expense_totals(period: period).fetch(month)[:expense]
    end
  end

  test "monthly totals refresh when the family currency changes" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: Date.current, rate: 0.9)
    period = Period.current_month
    month = Date.current.beginning_of_month

    assert_equal 900, IncomeStatement.new(@family).monthly_income_expense_totals(period: period).fetch(month)[:expense]
    @family.update!(currency: "EUR")
    assert_equal 810, IncomeStatement.new(@family).monthly_income_expense_totals(period: period).fetch(month)[:expense]
  end

  test "monthly totals refresh when an exchange rate changes" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    @family.update!(currency: "EUR")
    rate = ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: Date.current, rate: 0.9)
    period = Period.current_month
    month = Date.current.beginning_of_month

    assert_equal 810, IncomeStatement.new(@family).monthly_income_expense_totals(period: period).fetch(month)[:expense]
    travel 1.second do
      rate.update!(rate: 0.8)
      assert_equal 720, IncomeStatement.new(@family).monthly_income_expense_totals(period: period).fetch(month)[:expense]
    end
  end

  test "monthly income/expense totals match per-month period totals" do
    # Spread entries over two months
    create_transaction(account: @checking_account, amount: -500, category: @income_category, date: 40.days.ago.to_date)
    create_transaction(account: @checking_account, amount: 250, category: @groceries_category, date: 40.days.ago.to_date)

    income_statement = IncomeStatement.new(@family)
    start_date = 60.days.ago.to_date.beginning_of_month
    period = Period.custom(start_date: start_date, end_date: Date.current)

    monthly = income_statement.monthly_income_expense_totals(period: period)

    month = start_date
    while month <= Date.current
      month_end = [ month.end_of_month, Date.current ].min
      expected_income = income_statement.income_totals(period: Period.custom(start_date: month, end_date: month_end)).total
      expected_expense = income_statement.expense_totals(period: Period.custom(start_date: month, end_date: month_end)).total

      actual = monthly[month] || { income: 0.to_d, expense: 0.to_d }
      assert_equal expected_income.to_d, actual[:income].to_d, "income mismatch for #{month}"
      assert_equal expected_expense.to_d, actual[:expense].to_d, "expense mismatch for #{month}"

      month = month.next_month
    end
  end

  test "monthly income/expense totals can be scoped to accounts" do
    income_statement = IncomeStatement.new(@family)
    period = Period.current_month
    month = Date.current.beginning_of_month

    scoped = income_statement.monthly_income_expense_totals(period: period, account_ids: [ @credit_card_account.id ])
    expected = income_statement.totals_for(period, account_ids: [ @credit_card_account.id ])

    assert_equal expected.expense_money.amount.to_d, scoped.fetch(month)[:expense].to_d
    assert_equal expected.income_money.amount.to_d, scoped.fetch(month)[:income].to_d
    assert_not_equal income_statement.monthly_income_expense_totals(period: period).fetch(month)[:expense].to_d,
                     scoped.fetch(month)[:expense].to_d
  end

  test "orphaned categories still count as root category totals" do
    orphan_category = @family.categories.create! name: "Orphaned Category"
    orphan_category.update_column(:parent_id, SecureRandom.uuid)
    create_transaction(account: @checking_account, amount: 123, category: orphan_category)

    expense_totals = IncomeStatement.new(@family).expense_totals(period: Period.last_30_days)

    assert_equal 200 + 300 + 400 + 123, expense_totals.total
    assert_equal 123, expense_totals.category_totals.find { |ct| ct.category.id == orphan_category.id }.total
  end

  test "memoizes expense and income period totals across repeated calculations" do
    income_statement = IncomeStatement.new(@family)
    period = Period.last_30_days

    expense_period_total = IncomeStatement::PeriodTotal.new("expense", 900, @family.currency, [])
    income_period_total = IncomeStatement::PeriodTotal.new("income", 1000, @family.currency, [])

    income_statement.expects(:build_period_total).with(classification: "expense", period: period, tag_ids: nil).once.returns(expense_period_total)
    income_statement.expects(:build_period_total).with(classification: "income", period: period, tag_ids: nil).once.returns(income_period_total)

    income_statement.net_category_totals(period: period)
    income_statement.expense_totals(period: period)
    income_statement.income_totals(period: period)
    income_statement.net_category_totals(period: period)
  end

  test "calculates income for a period" do
    income_statement = IncomeStatement.new(@family)
    income_totals = income_statement.income_totals(period: Period.last_30_days)

    expected_total_income = 1000

    assert_equal expected_total_income, income_totals.total
    assert_equal expected_total_income, income_totals.category_totals.find { |ct| ct.category.id == @income_category.id }.total
  end

  test "a split Sweep In transaction stays out of income" do
    sweep = create_transaction(account: @checking_account, amount: -500, category: @income_category)
    sweep.transaction.update!(investment_activity_label: "Sweep In")

    before = IncomeStatement.new(@family).income_totals(period: Period.last_30_days).total
    sweep.split!([ { name: "Part 1", amount: -300, category_id: @income_category.id }, { name: "Part 2", amount: -200, category_id: @income_category.id } ])
    after = IncomeStatement.new(@family).income_totals(period: Period.last_30_days).total

    assert_equal 1000, before
    assert_equal before, after
  end

  test "totals_for scopes totals to a period and optional account ids" do
    income_statement = IncomeStatement.new(@family)
    period = Period.last_30_days

    all_totals = income_statement.totals_for(period)
    assert_equal Money.new(1000, @family.currency), all_totals.income_money
    assert_equal Money.new(200 + 300 + 400, @family.currency), all_totals.expense_money

    checking_only_totals = income_statement.totals_for(period, account_ids: [ @checking_account.id ])
    assert_equal Money.new(1000, @family.currency), checking_only_totals.income_money
    assert_equal Money.new(200, @family.currency), checking_only_totals.expense_money
  end

  test "totals_for limits totals to transactions carrying any of the tag ids" do
    travel = @family.tags.create!(name: "Travel")
    work = @family.tags.create!(name: "Work")
    create_transaction(account: @checking_account, amount: 30, category: @food_category, tags: [ travel ])
    create_transaction(account: @checking_account, amount: 50, category: @food_category, tags: [ work ])
    create_transaction(account: @checking_account, amount: 20, category: @food_category, tags: [ travel, work ])
    create_transaction(account: @checking_account, amount: -10, category: @income_category, tags: [ travel ])

    totals = IncomeStatement.new(@family).totals_for(Period.last_30_days, tag_ids: [ travel.id, work.id ])

    assert_equal Money.new(10, @family.currency), totals.income_money
    assert_equal Money.new(30 + 50 + 20, @family.currency), totals.expense_money
    assert_equal 4, totals.transactions_count
  end

  test "cached tagged totals follow tag changes that do not touch entries" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    period = Period.last_30_days
    travel = @family.tags.create!(name: "Travel")
    trip = @family.tags.create!(name: "Trip")
    create_transaction(account: @checking_account, amount: 30, category: @food_category, tags: [ travel ])
    toggled = create_transaction(account: @checking_account, amount: 50, category: @food_category).transaction
    create_transaction(account: @checking_account, amount: 20, category: @food_category, tags: [ trip ])
    expenses = -> { IncomeStatement.new(@family).totals_for(period, tag_ids: [ travel.id ]).expense_money }

    assert_equal Money.new(30, @family.currency), expenses.call

    toggled.toggle_tag!(travel)
    assert_equal Money.new(80, @family.currency), expenses.call

    trip.replace_and_destroy!(travel)
    assert_equal Money.new(100, @family.currency), expenses.call

    toggled.toggle_tag!(travel)
    assert_equal Money.new(50, @family.currency), expenses.call
  end

  test "eligible_accounts excludes accounts not reflected in totals" do
    tax_advantaged_account = @family.accounts.create! name: "401k", currency: @family.currency, balance: 10000, accountable: Investment.new(subtype: "401k")
    excluded_account = @family.accounts.create! name: "Excluded", currency: @family.currency, balance: 0, exclude_from_reports: true, accountable: Depository.new

    eligible_ids = IncomeStatement.new(@family).eligible_accounts.pluck(:id)

    assert_includes eligible_ids, @checking_account.id
    assert_not_includes eligible_ids, tax_advantaged_account.id
    assert_not_includes eligible_ids, excluded_account.id
  end

  test "calculates median expense" do
    income_statement = IncomeStatement.new(@family)
    assert_equal 200 + 300 + 400, income_statement.expense_totals(period: Period.last_30_days).total
  end

  test "calculates median income" do
    income_statement = IncomeStatement.new(@family)
    assert_equal 1000, income_statement.income_totals(period: Period.last_30_days).total
  end

  # NEW TESTS: Statistical Methods
  test "calculates median expense correctly with known dataset" do
    # Clear existing transactions by deleting entries
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all

    # Create expenses: 100, 200, 300, 400, 500 (median should be 300)
    create_transaction(account: @checking_account, amount: 100, category: @groceries_category)
    create_transaction(account: @checking_account, amount: 200, category: @groceries_category)
    create_transaction(account: @checking_account, amount: 300, category: @groceries_category)
    create_transaction(account: @checking_account, amount: 400, category: @groceries_category)
    create_transaction(account: @checking_account, amount: 500, category: @groceries_category)

    income_statement = IncomeStatement.new(@family)
    # CORRECT BUSINESS LOGIC: Calculates median of time-period totals for budget planning
    # All transactions in same month = monthly total of 1500, so median = 1500.0
    assert_equal 1500.0, income_statement.median_expense(interval: "month")
  end

  test "median/avg expense ignore scheduled (future-dated) entries" do
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all

    create_transaction(account: @checking_account, amount: 100, category: @groceries_category)
    create_transaction(account: @checking_account, amount: 300, category: @groceries_category)

    income_statement = IncomeStatement.new(@family)
    baseline_median = income_statement.median_expense(interval: "month")
    baseline_avg = income_statement.avg_expense(interval: "month")

    # A scheduled bill dated next month would otherwise open a new,
    # partial-month bucket that skews both stats (see #3262 review).
    create_transaction(account: @checking_account, amount: 999_999, category: @groceries_category, date: 1.month.from_now.to_date)

    income_statement_with_scheduled = IncomeStatement.new(@family)
    assert_equal baseline_median, income_statement_with_scheduled.median_expense(interval: "month")
    assert_equal baseline_avg, income_statement_with_scheduled.avg_expense(interval: "month")
  end

  test "a kind left out of the median expense is not counted, and the default still counts it" do
    # The default counts contributions as expense only while the family does.
    @family.update!(investment_contributions_as_spending: true)
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all
    create_transaction(account: @checking_account, amount: 1000, category: @groceries_category)
    create_transaction(account: @checking_account, amount: 2000, kind: "investment_contribution")
    income_statement = IncomeStatement.new(@family)

    excluded = income_statement.median_expense(interval: "month", excluding_kinds: %w[investment_contribution])
    default = income_statement.median_expense(interval: "month")

    assert_equal 1000.0, excluded
    assert_equal 3000.0, default, "the same instance must not reuse the excluded figure"
  end

  # The test environment's cache is a null store, so without a real one the
  # cache key is never exercised: two fresh instances would pass even if the
  # excluded and default figures shared a key.
  test "the excluded and default medians are cached under different keys" do
    # The default counts contributions as expense only while the family does.
    @family.update!(investment_contributions_as_spending: true)
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all
    create_transaction(account: @checking_account, amount: 1000, category: @groceries_category)
    create_transaction(account: @checking_account, amount: 2000, kind: "investment_contribution")

    excluded = IncomeStatement.new(@family).median_expense(interval: "month", excluding_kinds: %w[investment_contribution])
    default = IncomeStatement.new(@family).median_expense(interval: "month")

    assert_equal [ 1000.0, 3000.0 ], [ excluded, default ]
  end

  # The kind-excluding segment sits beside upstream's freshness segments, not
  # in place of them: toggling the family setting still reaches the median.
  test "a cached median follows the family's investing-as-spending setting" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all
    create_transaction(account: @checking_account, amount: 1000, category: @groceries_category)
    create_transaction(account: @checking_account, amount: 2000, kind: "investment_contribution")
    @family.update!(investment_contributions_as_spending: true)

    counted = IncomeStatement.new(@family).median_expense(interval: "month")
    @family.update!(investment_contributions_as_spending: false)
    not_counted = IncomeStatement.new(@family.reload).median_expense(interval: "month")

    assert_equal [ 3000.0, 1000.0 ], [ counted, not_counted ]
  end

  test "a period bounds the months the median expense is taken over, and the default still takes them all" do
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all
    create_transaction(account: @checking_account, amount: 1000, date: Date.new(2026, 2, 10))
    create_transaction(account: @checking_account, amount: 9000, date: Date.new(2025, 1, 10))
    create_transaction(account: @checking_account, amount: 9000, date: Date.new(2025, 2, 10))
    period = Period.custom(start_date: Date.new(2025, 3, 1), end_date: Date.new(2026, 2, 28))
    income_statement = IncomeStatement.new(@family)

    bounded = income_statement.median_expense(interval: "month", period: period)
    default = income_statement.median_expense(interval: "month")

    assert_equal 1000.0, bounded
    assert_equal 9000.0, default, "the same instance must not reuse the bounded figure"
  end

  # Both ends of the period are in it, and the day either side is not. Months
  # in: March 2025 (1,000) and February 2026 (3,000), a median of 2,000. Losing
  # either end day leaves one month (1,000 or 3,000); taking in either outside
  # day adds a 9,000 month and the median becomes 3,000.
  test "a period takes in its first and last days and neither day outside it" do
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all
    create_transaction(account: @checking_account, amount: 1000, date: Date.new(2025, 3, 1))
    create_transaction(account: @checking_account, amount: 3000, date: Date.new(2026, 2, 28))
    create_transaction(account: @checking_account, amount: 9000, date: Date.new(2025, 2, 28))
    create_transaction(account: @checking_account, amount: 9000, date: Date.new(2026, 3, 1))
    period = Period.custom(start_date: Date.new(2025, 3, 1), end_date: Date.new(2026, 2, 28))

    assert_equal 2000.0, IncomeStatement.new(@family).median_expense(interval: "month", period: period)
  end

  test "the bounded and default medians are cached under different keys" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all
    create_transaction(account: @checking_account, amount: 1000, date: Date.new(2026, 2, 10))
    create_transaction(account: @checking_account, amount: 9000, date: Date.new(2025, 1, 10))
    create_transaction(account: @checking_account, amount: 9000, date: Date.new(2025, 2, 10))
    period = Period.custom(start_date: Date.new(2025, 3, 1), end_date: Date.new(2026, 2, 28))

    bounded = IncomeStatement.new(@family).median_expense(interval: "month", period: period)
    default = IncomeStatement.new(@family).median_expense(interval: "month")

    assert_equal [ 1000.0, 9000.0 ], [ bounded, default ]
  end

  test "entries left out of the median expense are not counted, on the same instance or from the cache" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all
    create_transaction(account: @checking_account, amount: 1000)
    left_out = create_transaction(account: @checking_account, amount: 2000)
    income_statement = IncomeStatement.new(@family)

    excluded = income_statement.median_expense(interval: "month", excluding_entries: { left_out.id => 1 })
    partly_excluded = income_statement.median_expense(interval: "month", excluding_entries: { left_out.id => BigDecimal("0.25") })
    default = income_statement.median_expense(interval: "month")
    cached_default = IncomeStatement.new(@family).median_expense(interval: "month")

    assert_equal [ 1000.0, 2500.0, 3000.0, 3000.0 ], [ excluded, partly_excluded, default, cached_default ]
    assert_raises(ArgumentError) do
      income_statement.median_expense(category: @groceries_category, excluding_entries: { left_out.id => 1 })
    end
  end

  # The category median comes from category_stats, which has no kind or
  # period filter, so a request for either must fail rather than be ignored.
  test "a category median refuses to leave kinds out or bound the period, and still works without them" do
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all
    create_transaction(account: @checking_account, amount: 1000, category: @groceries_category)
    income_statement = IncomeStatement.new(@family)

    assert_raises(ArgumentError) do
      income_statement.median_expense(category: @groceries_category, excluding_kinds: %w[investment_contribution])
    end
    assert_raises(ArgumentError) do
      income_statement.median_expense(category: @groceries_category, period: Period.custom(start_date: Date.new(2025, 3, 1), end_date: Date.new(2026, 2, 28)))
    end
    assert_equal 1000.0, income_statement.median_expense(category: @groceries_category)
  end

  test "calculates median income correctly with known dataset" do
    # Clear existing transactions by deleting entries
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all

    # Create income: -200, -300, -400, -500, -600 (median should be -400, displayed as 400)
    create_transaction(account: @checking_account, amount: -200, category: @income_category)
    create_transaction(account: @checking_account, amount: -300, category: @income_category)
    create_transaction(account: @checking_account, amount: -400, category: @income_category)
    create_transaction(account: @checking_account, amount: -500, category: @income_category)
    create_transaction(account: @checking_account, amount: -600, category: @income_category)

    income_statement = IncomeStatement.new(@family)
    # CORRECT BUSINESS LOGIC: Calculates median of time-period totals for budget planning
    # All transactions in same month = monthly total of -2000, so median = 2000.0
    assert_equal 2000.0, income_statement.median_income(interval: "month")
  end

  test "calculates average expense correctly with known dataset" do
    # Clear existing transactions by deleting entries
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all

    # Create expenses: 100, 200, 300 (average should be 200)
    create_transaction(account: @checking_account, amount: 100, category: @groceries_category)
    create_transaction(account: @checking_account, amount: 200, category: @groceries_category)
    create_transaction(account: @checking_account, amount: 300, category: @groceries_category)

    income_statement = IncomeStatement.new(@family)
    # CORRECT BUSINESS LOGIC: Calculates average of time-period totals for budget planning
    # All transactions in same month = monthly total of 600, so average = 600.0
    assert_equal 600.0, income_statement.avg_expense(interval: "month")
  end

  # A month whose only expense has no exchange rate at all has no measurable
  # spending, which is not the same as spending nothing. Counted as 0 it pulled
  # the average and the median down to 50.
  test "a month with nothing convertible is skipped by the average and median" do
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all
    krw_account = @family.accounts.create! name: "KRW Checking", currency: "KRW", balance: 0, accountable: Depository.new

    create_transaction(account: @checking_account, amount: 100, category: @groceries_category, date: Date.current.beginning_of_month)
    create_transaction(account: krw_account, amount: 130_000, currency: "KRW", category: @groceries_category,
                       date: Date.current.beginning_of_month.prev_month)

    income_statement = IncomeStatement.new(@family)
    assert_equal 100.0, income_statement.avg_expense(interval: "month")
    assert_equal 100.0, income_statement.median_expense(interval: "month")
    assert_equal 100.0, income_statement.avg_expense(interval: "month", category: @groceries_category)
  end

  test "a month with nothing convertible between measurable months is left out of the category average" do
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all
    krw_account = @family.accounts.create! name: "KRW Checking", currency: "KRW", balance: 0, accountable: Depository.new
    this_month = Date.current.beginning_of_month

    create_transaction(account: @checking_account, amount: 100, category: @groceries_category, date: this_month.prev_month(2))
    create_transaction(account: krw_account, amount: 130_000, currency: "KRW", category: @groceries_category, date: this_month.prev_month)
    create_transaction(account: @checking_account, amount: 100, category: @groceries_category, date: this_month)

    income_statement = IncomeStatement.new(@family)
    assert_equal 100.0, income_statement.avg_expense(interval: "month", category: @groceries_category)
    assert_equal 100.0, income_statement.median_expense(interval: "month", category: @groceries_category)
  end

  test "calculates category-specific median expense" do
    # Clear existing transactions by deleting entries
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all

    # Create different amounts for groceries vs other food
    other_food_category = @family.categories.create! name: "Restaurants", parent: @food_category

    # Groceries: 100, 300, 500 (median = 300)
    create_transaction(account: @checking_account, amount: 100, category: @groceries_category)
    create_transaction(account: @checking_account, amount: 300, category: @groceries_category)
    create_transaction(account: @checking_account, amount: 500, category: @groceries_category)

    # Restaurants: 50, 150 (median = 100)
    create_transaction(account: @checking_account, amount: 50, category: other_food_category)
    create_transaction(account: @checking_account, amount: 150, category: other_food_category)

    income_statement = IncomeStatement.new(@family)
    # CORRECT BUSINESS LOGIC: Calculates median of time-period totals for budget planning
    # All groceries in same month = monthly total of 900, so median = 900.0
    assert_equal 900.0, income_statement.median_expense(interval: "month", category: @groceries_category)
    # For restaurants: monthly total = 200, so median = 200.0
    restaurants_median = income_statement.median_expense(interval: "month", category: other_food_category)
    assert_equal 200.0, restaurants_median
  end

  test "calculates category-specific average expense" do
    # Clear existing transactions by deleting entries
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all

    # Create different amounts for groceries
    # Groceries: 100, 200, 300 (average = 200)
    create_transaction(account: @checking_account, amount: 100, category: @groceries_category)
    create_transaction(account: @checking_account, amount: 200, category: @groceries_category)
    create_transaction(account: @checking_account, amount: 300, category: @groceries_category)

    income_statement = IncomeStatement.new(@family)
    # CORRECT BUSINESS LOGIC: Calculates average of time-period totals for budget planning
    # All transactions in same month = monthly total of 600, so average = 600.0
    assert_equal 600.0, income_statement.avg_expense(interval: "month", category: @groceries_category)
  end

  test "category average counts months without spending as zero" do
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all
    first_month = Date.current.beginning_of_month - 4.months
    other_food_category = @family.categories.create! name: "Restaurants", parent: @food_category

    # Groceries spends 300 once in four months; restaurants spends every month.
    create_transaction(account: @checking_account, date: first_month, amount: 300, category: @groceries_category)
    4.times do |i|
      create_transaction(account: @checking_account, date: first_month + i.months, amount: 50, category: other_food_category)
    end

    income_statement = IncomeStatement.new(@family)
    assert_equal 75.0, income_statement.avg_expense(interval: "month", category: @groceries_category)
    # The median stays the typical month with spending, so the budget hint is not $0.
    assert_equal 300.0, income_statement.median_expense(interval: "month", category: @groceries_category)
    assert_equal 50.0, income_statement.avg_expense(interval: "month", category: other_food_category)
  end

  test "category average starts at the category's first month, not the family's" do
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all
    this_month = Date.current.beginning_of_month

    # Years of income history, one mistyped 1997 entry, and a new category.
    create_transaction(account: @checking_account, date: Date.new(1997, 5, 1), amount: -5, category: @income_category)
    24.times { |i| create_transaction(account: @checking_account, date: this_month - (i + 1).months, amount: -3000, category: @income_category) }
    2.times { |i| create_transaction(account: @checking_account, date: this_month - (i + 1).months, amount: 1000, category: @groceries_category) }

    assert_equal 1000.0, IncomeStatement.new(@family).avg_expense(interval: "month", category: @groceries_category)
  end

  test "category average does not count the unfinished current month until it has spending" do
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all
    this_month = Date.current.beginning_of_month

    3.times { |i| create_transaction(account: @checking_account, date: this_month - (i + 1).months, amount: 100, category: @groceries_category) }
    create_transaction(account: @checking_account, date: this_month, amount: -3000, category: @income_category)

    assert_equal 100.0, IncomeStatement.new(@family).avg_expense(interval: "month", category: @groceries_category)
  end

  test "category average covers at most the last 12 months" do
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all
    this_month = Date.current.beginning_of_month
    month_ago = ->(n) { this_month - n.months + 3.days }
    childcare = @family.categories.create! name: "Childcare"
    old_kids = @family.categories.create! name: "Kids (old)"

    # A mistyped 1997 date, a one-off use 5 years ago, and a merged-in category from 4 years ago.
    create_transaction(account: @checking_account, date: Date.new(1997, 5, 1), amount: 5, category: @groceries_category)
    create_transaction(account: @checking_account, date: month_ago.(60), amount: 200, category: childcare)
    create_transaction(account: @checking_account, date: month_ago.(48), amount: 50, category: old_kids)
    6.times { |i| create_transaction(account: @checking_account, date: month_ago.(i + 1), amount: 300, category: @groceries_category) }
    3.times { |i| create_transaction(account: @checking_account, date: month_ago.(i + 1), amount: 1000, category: childcare) }
    3.times { |i| create_transaction(account: @checking_account, date: month_ago.(i + 1), amount: 1000, category: @food_category) }
    old_kids.replace_and_destroy!(@food_category)

    income_statement = IncomeStatement.new(@family)
    assert_equal 150.0, income_statement.avg_expense(interval: "month", category: @groceries_category)
    assert_equal 250.0, income_statement.avg_expense(interval: "month", category: childcare)
    assert_equal 250.0, income_statement.avg_expense(interval: "month", category: @food_category)
  end

  test "category average with current-month spending still covers at most 12 months" do
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all
    this_month = Date.current.beginning_of_month
    12.times { |i| create_transaction(account: @checking_account, date: this_month - (i + 1).months, amount: 100, category: @groceries_category) }
    create_transaction(account: @checking_account, date: this_month, amount: 220, category: @groceries_category)

    # Months -11 .. -1 and the current month: (11 * 100 + 220) / 12.
    assert_equal 110.0, IncomeStatement.new(@family).avg_expense(interval: "month", category: @groceries_category)
  end

  test "a refund in the current month does not move the category's expense window" do
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all
    this_month = Date.current.beginning_of_month
    3.times { |i| create_transaction(account: @checking_account, date: this_month - (i + 1).months, amount: 300, category: @groceries_category) }
    create_transaction(account: @checking_account, date: this_month, amount: -50, category: @groceries_category)

    assert_equal 300.0, IncomeStatement.new(@family).avg_expense(interval: "month", category: @groceries_category)
  end

  test "category average after months without any activity covers the 12 months up to the current one" do
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all
    this_month = Date.current.beginning_of_month
    # Spending in months -18 .. -7, nothing at all in months -6 .. -1, then the current month.
    12.times { |i| create_transaction(account: @checking_account, date: this_month - (i + 7).months, amount: 100, category: @groceries_category) }
    create_transaction(account: @checking_account, date: this_month, amount: 100, category: @groceries_category)

    # Months -11 .. 0: months -11 .. -7 and the current month have 100.
    assert_equal 50.0, IncomeStatement.new(@family).avg_expense(interval: "month", category: @groceries_category)
  end

  test "category average covers the last 12 periods for weekly intervals" do
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all
    this_week = Date.current.beginning_of_week
    70.times { |i| create_transaction(account: @checking_account, date: this_week - (i + 1).weeks, amount: 70, category: @groceries_category) }

    assert_equal 70.0, IncomeStatement.new(@family).avg_expense(interval: "week", category: @groceries_category)
  end

  test "weekly category average with current-week spending still covers at most 12 weeks" do
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all
    this_week = Date.current.beginning_of_week
    20.times { |i| create_transaction(account: @checking_account, date: this_week - (i + 1).weeks, amount: i == 11 ? 1300 : 100, category: @groceries_category) }
    create_transaction(account: @checking_account, date: this_week, amount: 220, category: @groceries_category)

    # Weeks -11 .. -1 and the current week; week -12 (1300) is outside the window.
    assert_equal 110.0, IncomeStatement.new(@family).avg_expense(interval: "week", category: @groceries_category)
  end

  # NEW TESTS: Transfer and Kind Filtering
  # NOTE: These tests now pass because kind filtering is working after the refactoring!
  test "excludes regular transfers from income statement calculations" do
    # Create a regular transfer between accounts
    create_transaction(account: @checking_account, amount: 500, kind: "funds_movement")
    create_transaction(account: @credit_card_account, amount: -500, kind: "funds_movement")

    income_statement = IncomeStatement.new(@family)
    totals = income_statement.totals(date_range: Period.last_30_days.date_range)

    # NOW WORKING: Excludes transfers correctly after refactoring
    assert_equal 4, totals.transactions_count # Only original 4 transactions
    assert_equal Money.new(1000, @family.currency), totals.income_money
    assert_equal Money.new(900, @family.currency), totals.expense_money
  end

  test "includes loan payments as expenses in income statement" do
    # Create a loan payment transaction
    create_transaction(account: @checking_account, amount: 1000, category: nil, kind: "loan_payment")

    income_statement = IncomeStatement.new(@family)
    totals = income_statement.totals(date_range: Period.last_30_days.date_range)

    # CONTINUES TO WORK: Includes loan payments as expenses (loan_payment not in exclusion list)
    assert_equal 5, totals.transactions_count
    assert_equal Money.new(1000, @family.currency), totals.income_money
    assert_equal Money.new(1900, @family.currency), totals.expense_money # 900 + 1000
  end

  test "excludes one-time transactions from income statement calculations" do
    # Create a one-time transaction
    create_transaction(account: @checking_account, amount: 250, category: @groceries_category, kind: "one_time")

    income_statement = IncomeStatement.new(@family)
    totals = income_statement.totals(date_range: Period.last_30_days.date_range)

    # NOW WORKING: Excludes one-time transactions correctly after refactoring
    assert_equal 4, totals.transactions_count # Only original 4 transactions
    assert_equal Money.new(1000, @family.currency), totals.income_money
    assert_equal Money.new(900, @family.currency), totals.expense_money
  end

  test "excludes payment transactions from income statement calculations" do
    # Create a payment transaction (credit card payment)
    create_transaction(account: @checking_account, amount: 300, category: nil, kind: "cc_payment")

    income_statement = IncomeStatement.new(@family)
    totals = income_statement.totals(date_range: Period.last_30_days.date_range)

    # NOW WORKING: Excludes payment transactions correctly after refactoring
    assert_equal 4, totals.transactions_count # Only original 4 transactions
    assert_equal Money.new(1000, @family.currency), totals.income_money
    assert_equal Money.new(900, @family.currency), totals.expense_money
  end

  test "excludes excluded transactions from income statement calculations" do
    # Create an excluded transaction
    excluded_transaction_entry = create_transaction(account: @checking_account, amount: 250, category: @groceries_category)
    excluded_transaction_entry.update!(excluded: true)

    income_statement = IncomeStatement.new(@family)
    totals = income_statement.totals(date_range: Period.last_30_days.date_range)

    # Should exclude excluded transactions
    assert_equal 4, totals.transactions_count # Only original 4 transactions
    assert_equal Money.new(1000, @family.currency), totals.income_money
    assert_equal Money.new(900, @family.currency), totals.expense_money
  end

  # A flag PostgreSQL cannot cast to boolean used to raise
  # PG::InvalidTextRepresentation and take the whole statement down.
  test "a pending flag PostgreSQL cannot cast neither raises nor counts" do
    assert_statement_leaves_out_flagged_expense("maybe")
  end

  # Transaction#pending? (and so the Pending badge) calls "no" pending;
  # PostgreSQL's ::boolean called it posted and counted it.
  test "a \"no\" pending flag is pending, as Transaction#pending? says" do
    assert_statement_leaves_out_flagged_expense("no")
  end

  # NEW TESTS: Interval-Based Calculations
  test "different intervals return different statistical results with multi-period data" do
    # Clear existing transactions
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all

    # Create transactions across multiple weeks to test interval behavior
    # Week 1: 100, 200 (total: 300, median: 150)
    create_transaction(account: @checking_account, amount: 100, category: @groceries_category, date: 3.weeks.ago)
    create_transaction(account: @checking_account, amount: 200, category: @groceries_category, date: 3.weeks.ago + 1.day)

    # Week 2: 400, 600 (total: 1000, median: 500)
    create_transaction(account: @checking_account, amount: 400, category: @groceries_category, date: 2.weeks.ago)
    create_transaction(account: @checking_account, amount: 600, category: @groceries_category, date: 2.weeks.ago + 1.day)

    # Week 3: 800 (total: 800, median: 800)
    create_transaction(account: @checking_account, amount: 800, category: @groceries_category, date: 1.week.ago)

    income_statement = IncomeStatement.new(@family)

    month_median = income_statement.median_expense(interval: "month")
    week_median = income_statement.median_expense(interval: "week")

    # CRITICAL TEST: Different intervals should return different results
    # Month interval: median of monthly totals (if all in same month) vs individual transactions
    # Week interval: median of weekly totals [300, 1000, 800] = 800 vs individual transactions [100,200,400,600,800] = 400
    refute_equal month_median, week_median, "Different intervals should return different statistical results when data spans multiple time periods"

    # Both should still be numeric
    assert month_median.is_a?(Numeric)
    assert week_median.is_a?(Numeric)
    assert month_median > 0
    assert week_median > 0
  end

  # NEW TESTS: Edge Cases
  test "handles empty dataset gracefully" do
    # Create a truly empty family
    empty_family = Family.create!(name: "Empty Test Family", currency: "USD")
    income_statement = IncomeStatement.new(empty_family)

    # Should return 0 for statistical measures
    assert_equal 0, income_statement.median_expense(interval: "month")
    assert_equal 0, income_statement.median_income(interval: "month")
    assert_equal 0, income_statement.avg_expense(interval: "month")
  end

  test "handles category not found gracefully" do
    nonexistent_category = Category.new(id: 99999, name: "Nonexistent")

    income_statement = IncomeStatement.new(@family)

    assert_equal 0, income_statement.median_expense(interval: "month", category: nonexistent_category)
    assert_equal 0, income_statement.avg_expense(interval: "month", category: nonexistent_category)
  end

  test "handles transactions without categories" do
    # Create transaction without category
    create_transaction(account: @checking_account, amount: 150, category: nil)

    income_statement = IncomeStatement.new(@family)
    totals = income_statement.totals(date_range: Period.last_30_days.date_range)

    # Should still include uncategorized transaction in totals
    assert_equal 5, totals.transactions_count
    assert_equal Money.new(1050, @family.currency), totals.expense_money # 900 + 150
  end

  test "includes investment_contribution transactions as expenses in income statement" do
    # Create a transfer to investment account (marked as investment_contribution)
    create_transaction(
      account: @checking_account,
      amount: 1000,
      category: nil,
      kind: "investment_contribution"
    )

    income_statement = IncomeStatement.new(@family)
    totals = income_statement.totals(date_range: Period.last_30_days.date_range)

    # investment_contribution should be included as an expense (visible in cashflow)
    assert_equal 5, totals.transactions_count # Original 4 + investment_contribution
    assert_equal Money.new(1000, @family.currency), totals.income_money
    assert_equal Money.new(1900, @family.currency), totals.expense_money # 900 + 1000 investment
  end

  test "reports investment contributions as invested when the family does not count them as spending" do
    create_transaction(account: @checking_account, amount: 1000, category: nil, kind: "investment_contribution")
    @family.update!(investment_contributions_as_spending: false)

    income_statement = IncomeStatement.new(@family)
    totals = income_statement.totals(date_range: Period.last_30_days.date_range)

    assert_equal Money.new(1000, @family.currency), totals.income_money
    assert_equal Money.new(900, @family.currency), totals.expense_money
    assert_equal 900, income_statement.expense_totals(period: Period.last_30_days).total
    assert_equal Money.new(1000, @family.currency), income_statement.invested_total(period: Period.last_30_days)
  end

  test "invested total is zero while investing counts as spending" do
    create_transaction(account: @checking_account, amount: 1000, category: nil, kind: "investment_contribution")

    income_statement = IncomeStatement.new(@family)

    assert_equal Money.new(0, @family.currency), income_statement.invested_total(period: Period.last_30_days)
    assert_equal 1900, income_statement.expense_totals(period: Period.last_30_days).total
  end

  test "loan payments still count as spending when investing does not" do
    create_transaction(account: @checking_account, amount: 300, category: nil, kind: "loan_payment")
    @family.update!(investment_contributions_as_spending: false)

    totals = IncomeStatement.new(@family).totals(date_range: Period.last_30_days.date_range)

    assert_equal Money.new(1200, @family.currency), totals.expense_money
  end

  test "includes provider-imported investment_contribution inflows as expenses" do
    # Simulates a 401k contribution that was auto-deducted from payroll
    # Provider imports this as an inflow to the investment account (negative amount)
    # but it should still appear as an expense in cashflow

    investment_account = @family.accounts.create!(
      name: "401k",
      currency: @family.currency,
      balance: 10000,
      accountable: Investment.new
    )

    # Provider-imported contribution shows as inflow (negative amount) to the investment account
    # kind is investment_contribution, which should be treated as expense regardless of sign
    create_transaction(
      account: investment_account,
      amount: -500, # Negative = inflow to account
      category: nil,
      kind: "investment_contribution"
    )

    income_statement = IncomeStatement.new(@family)
    totals = income_statement.totals(date_range: Period.last_30_days.date_range)

    # The provider-imported contribution should appear as an expense
    assert_equal 5, totals.transactions_count # Original 4 + provider contribution
    assert_equal Money.new(1000, @family.currency), totals.income_money
    assert_equal Money.new(1400, @family.currency), totals.expense_money # 900 + 500 (abs of -500)
  end

  # Tax-Advantaged Account Exclusion Tests
  test "excludes transactions from tax-advantaged Roth IRA accounts" do
    # Create a Roth IRA (tax-exempt) investment account
    roth_ira = @family.accounts.create!(
      name: "Roth IRA",
      currency: @family.currency,
      balance: 50000,
      accountable: Investment.new(subtype: "roth_ira")
    )

    # Create a dividend transaction in the Roth IRA
    # This should NOT appear in budget totals
    create_transaction(account: roth_ira, amount: -200, category: @income_category)

    income_statement = IncomeStatement.new(@family)
    totals = income_statement.totals(date_range: Period.last_30_days.date_range)

    # The Roth IRA dividend should be excluded
    assert_equal 4, totals.transactions_count # Only original 4 transactions
    assert_equal Money.new(1000, @family.currency), totals.income_money
    assert_equal Money.new(900, @family.currency), totals.expense_money
  end

  test "excludes transactions from tax-deferred 401k accounts" do
    # Create a 401k (tax-deferred) investment account
    account_401k = @family.accounts.create!(
      name: "Company 401k",
      currency: @family.currency,
      balance: 100000,
      accountable: Investment.new(subtype: "401k")
    )

    # Create a dividend transaction in the 401k
    # This should NOT appear in budget totals
    create_transaction(account: account_401k, amount: -500, category: @income_category)

    income_statement = IncomeStatement.new(@family)
    totals = income_statement.totals(date_range: Period.last_30_days.date_range)

    # The 401k dividend should be excluded
    assert_equal 4, totals.transactions_count
    assert_equal Money.new(1000, @family.currency), totals.income_money
    assert_equal Money.new(900, @family.currency), totals.expense_money
  end

  test "includes transactions from taxable brokerage accounts" do
    # Create a taxable brokerage account
    brokerage = @family.accounts.create!(
      name: "Brokerage",
      currency: @family.currency,
      balance: 25000,
      accountable: Investment.new(subtype: "brokerage")
    )

    # Create a dividend transaction in the taxable account
    # This SHOULD appear in budget totals
    create_transaction(account: brokerage, amount: -300, category: @income_category)

    income_statement = IncomeStatement.new(@family)
    totals = income_statement.totals(date_range: Period.last_30_days.date_range)

    # The brokerage dividend SHOULD be included
    assert_equal 5, totals.transactions_count
    assert_equal Money.new(1300, @family.currency), totals.income_money # 1000 + 300
    assert_equal Money.new(900, @family.currency), totals.expense_money
  end

  test "includes transactions from default taxable crypto accounts" do
    # Create a crypto account (default taxable)
    crypto_account = @family.accounts.create!(
      name: "Coinbase",
      currency: @family.currency,
      balance: 5000,
      accountable: Crypto.new
    )

    # Create a transaction in the crypto account
    create_transaction(account: crypto_account, amount: 100, category: @groceries_category)

    income_statement = IncomeStatement.new(@family)
    totals = income_statement.totals(date_range: Period.last_30_days.date_range)

    # Crypto transaction SHOULD be included (default is taxable)
    assert_equal 5, totals.transactions_count
    assert_equal Money.new(1000, @family.currency), totals.expense_money # 900 + 100
  end

  test "excludes transactions from tax-deferred crypto accounts" do
    # Create a crypto account in a tax-deferred retirement account
    crypto_in_ira = @family.accounts.create!(
      name: "Crypto IRA",
      currency: @family.currency,
      balance: 10000,
      accountable: Crypto.new(tax_treatment: "tax_deferred")
    )

    # Create a transaction in the tax-deferred crypto account
    create_transaction(account: crypto_in_ira, amount: 250, category: @groceries_category)

    income_statement = IncomeStatement.new(@family)
    totals = income_statement.totals(date_range: Period.last_30_days.date_range)

    # The tax-deferred crypto transaction should be excluded
    assert_equal 4, totals.transactions_count
    assert_equal Money.new(900, @family.currency), totals.expense_money
  end

  test "family.tax_advantaged_account_ids returns correct accounts" do
    # Create various accounts
    roth_ira = @family.accounts.create!(
      name: "Roth IRA",
      currency: @family.currency,
      balance: 50000,
      accountable: Investment.new(subtype: "roth_ira")
    )

    traditional_ira = @family.accounts.create!(
      name: "Traditional IRA",
      currency: @family.currency,
      balance: 30000,
      accountable: Investment.new(subtype: "ira")
    )

    brokerage = @family.accounts.create!(
      name: "Brokerage",
      currency: @family.currency,
      balance: 25000,
      accountable: Investment.new(subtype: "brokerage")
    )

    crypto_taxable = @family.accounts.create!(
      name: "Crypto Taxable",
      currency: @family.currency,
      balance: 5000,
      accountable: Crypto.new
    )

    crypto_deferred = @family.accounts.create!(
      name: "Crypto IRA",
      currency: @family.currency,
      balance: 10000,
      accountable: Crypto.new(tax_treatment: "tax_deferred")
    )

    # Clear the memoized value
    @family.instance_variable_set(:@tax_advantaged_account_ids, nil)

    tax_advantaged_ids = @family.tax_advantaged_account_ids

    # Should include Roth IRA, Traditional IRA, and tax-deferred Crypto
    assert_includes tax_advantaged_ids, roth_ira.id
    assert_includes tax_advantaged_ids, traditional_ira.id
    assert_includes tax_advantaged_ids, crypto_deferred.id

    # Should NOT include taxable accounts
    refute_includes tax_advantaged_ids, brokerage.id
    refute_includes tax_advantaged_ids, crypto_taxable.id

    # Should NOT include non-investment accounts
    refute_includes tax_advantaged_ids, @checking_account.id
    refute_includes tax_advantaged_ids, @credit_card_account.id
  end

  test "family.tax_advantaged_account_ids includes HSA depository accounts and excludes non-HSA depositories" do
    # Plaid routes `depository.hsa` to `Depository` (not Investment), so HSA
    # cash accounts created from a Plaid sync end up as Depository(subtype:
    # "hsa") rows. They are semantically tax-advantaged but were previously
    # invisible to this filter because it only joined `investments` and
    # `cryptos`.
    hsa_depository = @family.accounts.create!(
      name: "Fidelity HSA Cash",
      currency: @family.currency,
      balance: 3_000,
      accountable: Depository.new(subtype: "hsa")
    )

    savings_depository = @family.accounts.create!(
      name: "Emergency Savings",
      currency: @family.currency,
      balance: 8_000,
      accountable: Depository.new(subtype: "savings")
    )

    # Clear the memoized value (the setup-block @checking_account is also
    # a depository, so we exercise both inclusion and exclusion paths).
    @family.instance_variable_set(:@tax_advantaged_account_ids, nil)

    tax_advantaged_ids = @family.tax_advantaged_account_ids

    assert_includes tax_advantaged_ids, hsa_depository.id
    refute_includes tax_advantaged_ids, savings_depository.id
    refute_includes tax_advantaged_ids, @checking_account.id
  end

  # Exclude-from-reports tests
  test "excludes transactions from accounts with exclude_from_reports set" do
    excluded_account = @family.accounts.create!(
      name: "Excluded Checking",
      currency: @family.currency,
      balance: 3000,
      accountable: Depository.new,
      exclude_from_reports: true
    )

    create_transaction(account: excluded_account, amount: 500, category: @groceries_category)
    create_transaction(account: excluded_account, amount: -300, category: @income_category)

    income_statement = IncomeStatement.new(@family)
    totals = income_statement.totals(date_range: Period.last_30_days.date_range)

    assert_equal 4, totals.transactions_count
    assert_equal Money.new(1000, @family.currency), totals.income_money
    assert_equal Money.new(900, @family.currency), totals.expense_money
  end

  test "includes transactions from accounts without exclude_from_reports" do
    included_account = @family.accounts.create!(
      name: "Included Checking",
      currency: @family.currency,
      balance: 3000,
      accountable: Depository.new,
      exclude_from_reports: false
    )

    create_transaction(account: included_account, amount: 100, category: @groceries_category)

    income_statement = IncomeStatement.new(@family)
    totals = income_statement.totals(date_range: Period.last_30_days.date_range)

    assert_equal 5, totals.transactions_count
    assert_equal Money.new(1000, @family.currency), totals.income_money
    assert_equal Money.new(1000, @family.currency), totals.expense_money
  end

  # net_category_totals tests
  test "net_category_totals nets expense and refund in the same category" do
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all

    # $200 expense and $50 refund both on Food
    create_transaction(account: @checking_account, amount: 200, category: @food_category)
    create_transaction(account: @checking_account, amount: -50, category: @food_category)

    net = IncomeStatement.new(@family).net_category_totals(period: Period.last_30_days)

    assert_equal 150, net.total_net_expense
    assert_equal 0, net.total_net_income

    food_net = net.net_expense_categories.find { |ct| ct.category.id == @food_category.id }
    assert_not_nil food_net
    assert_equal 150, food_net.total
    assert_in_delta 100.0, food_net.weight, 0.1
  end

  test "net_category_totals places category on income side when refunds exceed expenses" do
    Entry.joins(:account).where(accounts: { family_id: @family.id }).destroy_all

    # $100 expense but $250 refund on Food => net income of 150
    create_transaction(account: @checking_account, amount: 100, category: @food_category)
    create_transaction(account: @checking_account, amount: -250, category: @food_category)

    net = IncomeStatement.new(@family).net_category_totals(period: Period.last_30_days)

    assert_equal 0, net.total_net_expense
    assert_equal 150, net.total_net_income

    food_net = net.net_income_categories.find { |ct| ct.category.id == @food_category.id }
    assert_not_nil food_net
    assert_equal 150, food_net.total

    # Should not appear on expense side
    assert_nil net.net_expense_categories.find { |ct| ct.category.id == @food_category.id }
  end

  test "empty account_ids returns no results for category stats" do
    results = IncomeStatement::CategoryStats.new(@family, account_ids: []).call
    assert_empty results
  end

  test "empty account_ids returns no results for family stats" do
    results = IncomeStatement::FamilyStats.new(@family, account_ids: []).call
    assert_empty results
  end

  test "returns zero totals when family has only tax-advantaged accounts" do
    # Create a fresh family with ONLY tax-advantaged accounts
    family_only_retirement = Family.create!(
      name: "Retirement Only Family",
      currency: "USD",
      locale: "en",
      date_format: "%Y-%m-%d"
    )

    # Create a 401k account (tax-deferred)
    retirement_account = family_only_retirement.accounts.create!(
      name: "401k",
      currency: "USD",
      balance: 100000,
      accountable: Investment.new(subtype: "401k")
    )

    # Create a Roth IRA account (tax-exempt)
    roth_account = family_only_retirement.accounts.create!(
      name: "Roth IRA",
      currency: "USD",
      balance: 50000,
      accountable: Investment.new(subtype: "roth_ira")
    )

    # Add transactions to these accounts (would normally be contributions/trades)
    # Using standard kind to simulate transactions that would normally appear
    Entry.create!(
      account: retirement_account,
      name: "401k Contribution",
      date: 5.days.ago,
      amount: 500,
      currency: "USD",
      entryable: Transaction.new(kind: "standard")
    )

    Entry.create!(
      account: roth_account,
      name: "Roth IRA Contribution",
      date: 3.days.ago,
      amount: 200,
      currency: "USD",
      entryable: Transaction.new(kind: "standard")
    )

    # Verify the accounts are correctly identified as tax-advantaged
    tax_advantaged_ids = family_only_retirement.tax_advantaged_account_ids
    assert_equal 2, tax_advantaged_ids.count
    assert_includes tax_advantaged_ids, retirement_account.id
    assert_includes tax_advantaged_ids, roth_account.id

    # Get income statement totals
    income_statement = IncomeStatement.new(family_only_retirement)
    totals = income_statement.totals(date_range: Period.last_30_days.date_range)

    # All transactions should be excluded, resulting in zero totals
    assert_equal 0, totals.transactions_count
    assert_equal Money.new(0, "USD"), totals.income_money
    assert_equal Money.new(0, "USD"), totals.expense_money
  end

  test "reuses totals_query for income and expense in the same period" do
    income_statement = IncomeStatement.new(@family)
    period = Period.last_30_days

    totals_query_calls = 0
    income_statement.singleton_class.prepend(Module.new do
      define_method(:totals_query) do |**kwargs|
        totals_query_calls += 1
        super(**kwargs)
      end
    end)

    income_statement.income_totals(period: period)
    income_statement.expense_totals(period: period)

    assert_equal 1, totals_query_calls
  end

  test "bill_expense_totals counts only the spending that paid bills, rolled into parents" do
    pay_bill(groceries_bill, date: Date.current)

    totals = bill_totals

    assert_equal 50, totals[@groceries_category.id]
    assert_equal 50, totals[@food_category.id]
    assert_equal 900 + 50, IncomeStatement.new(@family).expense_totals(period: Period.current_month)
                                                       .category_totals.find { |ct| ct.category == @food_category }.total
  end

  test "bill_expense_totals counts a payment once however many occurrences it settles" do
    bill = groceries_bill
    entry = pay_bill(bill, date: Date.current)
    expect_bill(bill, due_on: Date.current + 1.day, amount: 10).allocations.create!(
      entry: entry, allocated_amount: 10, currency: "USD", source: "auto_matched"
    )

    assert_equal 50, bill_totals[@food_category.id]
  end

  # Totals are cached for the day and linking a payment doesn't touch its
  # entry, so the cache has to notice the allocation itself.
  test "bill_expense_totals follows payments linked and unlinked the same day" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    bill = groceries_bill
    entry = pay_bill(bill, date: Date.current)
    assert_equal 50, bill_totals[@food_category.id]

    allocation = RecurringAllocation.find_by!(entry: entry)
    allocation.destroy!
    assert_equal 0, bill_totals[@food_category.id]

    relinked = allocation.recurring_occurrence.allocations.create!(
      entry: entry, allocated_amount: 50, currency: "USD", source: "auto_matched", state: "suggested"
    )
    assert_equal 0, bill_totals[@food_category.id]

    relinked.update!(state: "confirmed", source: "user_confirmed")
    assert_equal 50, bill_totals[@food_category.id]
  end

  # The Allocator lets an entry be matched again once its bill was deleted or
  # dismissed; the tombstone must not count it a second time, or at all.
  test "bill_expense_totals ignores payments of ended bills" do
    bill = groceries_bill
    pay_bill(bill, date: Date.current)
    bill.update_columns(status: "ended")

    assert_equal 0, bill_totals[@food_category.id]
  end

  # A split payment is excluded and its children count in its place: the
  # expense parts in their own categories, the transfer part not at all.
  test "bill_expense_totals counts the spending parts of a split payment" do
    fees = @family.categories.create!(name: "Fees")
    split_payment(pay_bill(groceries_bill, date: Date.current),
                  { amount: 30, category: @groceries_category },
                  { amount: 15, category: fees },
                  { amount: 5, kind: "funds_movement" })

    totals = bill_totals

    assert_equal 30, totals[@groceries_category.id]
    assert_equal 30, totals[@food_category.id]
    assert_equal 15, totals[fees.id]
    assert_equal 45, IncomeStatement.new(@family).bill_expense_totals(period: Period.current_month).total
  end

  # Mid-month, so the future-dated payment still falls inside the period.
  test "bill_expense_totals leaves out what expense_totals leaves out" do
    travel_to Date.current.beginning_of_month + 14.days do
      pay_bill(groceries_bill, date: Date.current).update!(excluded: true)
      pay_bill(create_bill(category: @groceries_category, amount: 60, name: "Future", account: @checking_account), date: Date.current + 1.day)
      hidden = @family.accounts.create!(name: "Hidden", currency: @family.currency, balance: 0,
                                        accountable: Depository.new, exclude_from_reports: true)
      pay_bill(create_bill(category: @groceries_category, amount: 70, name: "Hidden", account: hidden), date: Date.current)

      assert_equal 0, bill_totals[@food_category.id]
    end
  end

  test "preload_totals gives each period the same totals as loading it alone, overlapping ones included" do
    travel_to(Date.new(2026, 11, 15)) do
      september = Period.custom(start_date: Date.new(2026, 9, 1), end_date: Date.new(2026, 9, 30))
      overlapping = Period.custom(start_date: Date.new(2026, 9, 20), end_date: Date.new(2026, 10, 10))
      october = Period.custom(start_date: Date.new(2026, 10, 1), end_date: Date.new(2026, 10, 31))
      create_transaction(account: @checking_account, date: Date.new(2026, 9, 5), amount: 120, category: @food_category)
      create_transaction(account: @checking_account, date: Date.new(2026, 9, 25), amount: 80, category: @groceries_category)
      create_transaction(account: @checking_account, date: Date.new(2026, 10, 5), amount: -500, category: @income_category)
      create_transaction(account: @credit_card_account, date: Date.new(2026, 10, 20), amount: 60, category: @food_category)
      periods = [ september, overlapping, october ]

      expected = periods.map do |period|
        statement = IncomeStatement.new(@family)
        [ category_totals(statement.expense_totals(period: period)), category_totals(statement.income_totals(period: period)) ]
      end

      statement = IncomeStatement.new(@family)
      statement.preload_totals(periods)
      IncomeStatement::Totals.expects(:new).never

      actual = periods.map do |period|
        [ category_totals(statement.expense_totals(period: period)), category_totals(statement.income_totals(period: period)) ]
      end
      assert_equal expected, actual
      assert_equal 200, expected.first.first["Food"]
    end
  end

  test "preload_totals shares cache entries with single-period totals" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    cached = Period.custom(start_date: Date.new(2026, 9, 1), end_date: Date.new(2026, 9, 30))
    uncached = Period.custom(start_date: Date.new(2026, 10, 1), end_date: Date.new(2026, 10, 31))
    IncomeStatement.new(@family).expense_totals(period: cached)

    # Only the period missing from the cache is queried...
    preload_sql = totals_sql { IncomeStatement.new(@family).preload_totals([ cached, uncached ]) }
    assert_equal 1, preload_sql.size
    assert_includes preload_sql.first, "'2026-10-01'"
    assert_not_includes preload_sql.first, "'2026-09-01'"

    # ...and a single period then reads what the preload stored.
    assert_empty totals_sql { IncomeStatement.new(@family).expense_totals(period: uncached) }
  end

  test "call_by_window returns the same rows as totalling each window alone, a currency without a rate included" do
    ExchangeRate.where(from_currency: "JPY").or(ExchangeRate.where(to_currency: "JPY")).delete_all
    september = Date.new(2026, 9, 1)..Date.new(2026, 9, 30)
    october = Date.new(2026, 10, 1)..Date.new(2026, 10, 31)
    create_transaction(account: @checking_account, date: Date.new(2026, 9, 5), amount: 120, category: @food_category)
    create_transaction(account: @checking_account, date: Date.new(2026, 10, 5), amount: 900, currency: "JPY", category: @food_category)
    totals = ->(range, **options) do
      IncomeStatement::Totals.new(@family, transactions_scope: @family.transactions.where(entries: { date: range }), date_range: range, **options)
    end

    by_window = totals.call(september.begin..october.end, windows: [ september, october ]).call_by_window

    assert_equal totals.call(september).call.to_set, by_window.first.to_set
    assert_equal totals.call(october).call.to_set, by_window.second.to_set
    assert_equal [ true ], by_window.first.map(&:any_converted)
    assert_equal [ false ], by_window.second.map(&:any_converted)
  end

  test "Totals can't total by window and by month at once" do
    period = Period.custom(start_date: Date.new(2026, 9, 1), end_date: Date.new(2026, 9, 30))

    assert_raises(ArgumentError) do
      IncomeStatement::Totals.new(
        @family,
        transactions_scope: @family.transactions,
        date_range: period.date_range,
        windows: [ period.date_range ],
        group_by_month: true
      )
    end
  end

  private
    def category_totals(period_total)
      period_total.category_totals.reject { |ct| ct.total.zero? }.to_h { |ct| [ ct.category.name, ct.total ] }
    end

    # The SQL of the IncomeStatement::Totals queries run in the block.
    def totals_sql(&block)
      statements = []
      collect = ->(*, payload) { statements << payload[:sql] if payload[:sql].include?("SUM(entry_count) as transactions_count") }
      ActiveSupport::Notifications.subscribed(collect, "sql.active_record", &block)
      statements
    end

    # Adds a 250 grocery expense whose pending flag is +flag+ and asserts every
    # figure is the one without it: totals (Transaction.excluding_pending), the
    # family median and average (FamilyStats) and the category median
    # (CategoryStats), each of which reads the flag in its own SQL.
    def assert_statement_leaves_out_flagged_expense(flag)
      flagged = create_transaction(account: @checking_account, amount: 250, category: @groceries_category)
      flagged.entryable.update!(extra: { "plaid" => { "pending" => flag } })
      assert flagged.entryable.pending?, "pending? should call #{flag.inspect} pending"

      income_statement = IncomeStatement.new(@family)
      totals = income_statement.totals(date_range: Period.last_30_days.date_range)

      assert_equal 4, totals.transactions_count
      assert_equal Money.new(900, @family.currency), totals.expense_money
      assert_equal 900.0, income_statement.median_expense(interval: "month")
      assert_equal 900.0, income_statement.avg_expense(interval: "month")
      assert_equal 900.0, income_statement.median_expense(interval: "month", category: @groceries_category)
    end

    def groceries_bill
      create_bill(category: @groceries_category, amount: 50, name: "Veg box", account: @checking_account)
    end

    def bill_totals
      IncomeStatement.new(@family).bill_expense_totals(period: Period.current_month)
                     .category_totals.to_h { |ct| [ ct.category.id, ct.total ] }
    end
end
