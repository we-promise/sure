require "test_helper"

class Transaction::SearchTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:dylan_family)
    @checking_account = accounts(:depository)
    @credit_card_account = accounts(:credit_card)
    @loan_account = accounts(:loan)

    # Clean up existing entries/transactions from fixtures to ensure test isolation
    @family.accounts.each { |account| account.entries.delete_all }
  end

  test "search filters by transaction types using kind enum" do
    # Create different types of transactions using the helper method
    standard_entry = create_transaction(
      account: @checking_account,
      amount: 100,
      category: categories(:food_and_drink),
      kind: "standard"
    )

    transfer_entry = create_transaction(
      account: @checking_account,
      amount: 200,
      kind: "funds_movement"
    )

    payment_entry = create_transaction(
      account: @credit_card_account,
      amount: -300,
      kind: "cc_payment"
    )

    loan_payment_entry = create_transaction(
      account: @loan_account,
      amount: 400,
      kind: "loan_payment"
    )

    one_time_entry = create_transaction(
      account: @checking_account,
      amount: 500,
      kind: "one_time"
    )

    # Test transfer type filter (includes loan_payment)
    transfer_results = Transaction::Search.new(@family, filters: { types: [ "transfer" ] }).transactions_scope
    transfer_ids = transfer_results.pluck(:id)

    assert_includes transfer_ids, transfer_entry.entryable.id
    assert_includes transfer_ids, payment_entry.entryable.id
    assert_includes transfer_ids, loan_payment_entry.entryable.id
    assert_not_includes transfer_ids, one_time_entry.entryable.id
    assert_not_includes transfer_ids, standard_entry.entryable.id

    # Test expense type filter (excludes the neutral transfer kinds, includes
    # one_time and the loan payments the totals count as expenses)
    expense_results = Transaction::Search.new(@family, filters: { types: [ "expense" ] }).transactions_scope
    expense_ids = expense_results.pluck(:id)

    assert_includes expense_ids, standard_entry.entryable.id
    assert_includes expense_ids, one_time_entry.entryable.id
    assert_includes expense_ids, loan_payment_entry.entryable.id
    assert_not_includes expense_ids, transfer_entry.entryable.id
    assert_not_includes expense_ids, payment_entry.entryable.id

    # Test income type filter
    income_entry = create_transaction(
      account: @checking_account,
      amount: -600,
      kind: "standard"
    )

    income_results = Transaction::Search.new(@family, filters: { types: [ "income" ] }).transactions_scope
    income_ids = income_results.pluck(:id)

    assert_includes income_ids, income_entry.entryable.id
    assert_not_includes income_ids, standard_entry.entryable.id
    assert_not_includes income_ids, loan_payment_entry.entryable.id
    assert_not_includes income_ids, transfer_entry.entryable.id

    # Test combined expense and income filter (the expense rows, loan
    # payments and one_time included, plus the income rows)
    non_transfer_results = Transaction::Search.new(@family, filters: { types: [ "expense", "income" ] }).transactions_scope
    non_transfer_ids = non_transfer_results.pluck(:id)

    assert_includes non_transfer_ids, standard_entry.entryable.id
    assert_includes non_transfer_ids, income_entry.entryable.id
    assert_includes non_transfer_ids, one_time_entry.entryable.id
    assert_includes non_transfer_ids, loan_payment_entry.entryable.id
    assert_not_includes non_transfer_ids, transfer_entry.entryable.id
    assert_not_includes non_transfer_ids, payment_entry.entryable.id
  end

  test "search category filter handles uncategorized transactions correctly with kind filtering" do
    # Create uncategorized transactions of different kinds
    uncategorized_standard = create_transaction(
      account: @checking_account,
      amount: 100,
      kind: "standard"
    )

    uncategorized_transfer = create_transaction(
      account: @checking_account,
      amount: 200,
      kind: "funds_movement"
    )

    uncategorized_cc_payment = create_transaction(
      account: @credit_card_account,
      amount: 250,
      kind: "cc_payment"
    )

    uncategorized_one_time = create_transaction(
      account: @checking_account,
      amount: 275,
      kind: "one_time"
    )

    # Search for uncategorized transactions
    uncategorized_results = Transaction::Search.new(@family, filters: { categories: [ Category::UNCATEGORIZED_FILTER_VALUE ] }).transactions_scope
    uncategorized_ids = uncategorized_results.pluck(:id)

    # Should include standard uncategorized transactions
    assert_includes uncategorized_ids, uncategorized_standard.entryable.id

    # UNCATEGORIZED_EXCLUDED_KINDS (funds_movement, cc_payment) are paired legs
    # of a Transfer between the user's own accounts, so there is nothing to
    # categorize and they never land in the uncategorized bucket.
    assert_not_includes uncategorized_ids, uncategorized_transfer.entryable.id
    assert_not_includes uncategorized_ids, uncategorized_cc_payment.entryable.id

    # one_time is NOT excluded: it's a real expense/income the user flagged so
    # it doesn't skew budget medians, and it is still categorizable. Excluding
    # it would make an uncategorized one-time transaction undiscoverable
    # through its actual category state.
    assert_includes uncategorized_ids, uncategorized_one_time.entryable.id,
      "one_time is excluded from budget analytics, not from categorization"
  end

  test "uncategorized filter lists budget-tracked transfers (loan_payment, investment_contribution)" do
    # Regression for https://github.com/we-promise/sure/issues/2592
    # The dashboard Cashflow widget counts uncategorized loan_payment /
    # investment_contribution transactions under Outflows → Uncategorized,
    # but the Transactions page filter used TRANSFER_KINDS and hid them, so
    # the widget's figure could not be reproduced from the list — and the
    # transactions could not be found, let alone categorized. These two kinds
    # are budget-tracked outflows (the intentional-tracking contract also
    # asserted by the BudgetCategoriesController drilldown tests), so they
    # stay listed.
    loan_payment = create_transaction(account: @loan_account, amount: 300, kind: "loan_payment")
    investment_contribution = create_transaction(account: @checking_account, amount: 400, kind: "investment_contribution")

    uncategorized_ids = Transaction::Search.new(@family, filters: { categories: [ Category::UNCATEGORIZED_FILTER_VALUE ] })
                                   .transactions_scope.pluck(:id)

    assert_includes uncategorized_ids, loan_payment.entryable.id,
      "uncategorized loan_payment is visible on the dashboard; the list must include it (see #2592)"
    assert_includes uncategorized_ids, investment_contribution.entryable.id,
      "uncategorized investment_contribution is visible on the dashboard; the list must include it (see #2592)"
  end

  test "uncategorized filter and Entry.uncategorized_transactions agree on every kind" do
    # The Transactions filter, the uncategorized badge count and the Quick
    # Categorize wizard must describe the same set, or the badge promises rows
    # the list won't show (and vice versa). Both read
    # Transaction::UNCATEGORIZED_EXCLUDED_KINDS; this pins them together.
    made = Transaction.kinds.keys.index_with do |kind|
      account = kind == "loan_payment" ? @loan_account : @checking_account
      create_transaction(account: account, amount: 100, kind: kind).entryable.id
    end

    filter_ids = Transaction::Search.new(@family, filters: { categories: [ Category::UNCATEGORIZED_FILTER_VALUE ] })
                                    .transactions_scope.pluck(:id).to_set
    wizard_ids = @family.entries.uncategorized_transactions.pluck(:entryable_id).to_set

    made.each do |kind, id|
      assert_equal filter_ids.include?(id), wizard_ids.include?(id),
        "#{kind}: Transactions filter and Entry.uncategorized_transactions disagree"
    end

    Transaction::UNCATEGORIZED_EXCLUDED_KINDS.each do |kind|
      assert_not_includes filter_ids, made.fetch(kind), "#{kind} must not be uncategorizable"
    end
    (Transaction.kinds.keys - Transaction::UNCATEGORIZED_EXCLUDED_KINDS).each do |kind|
      assert_includes filter_ids, made.fetch(kind), "#{kind} has no category and must be listed"
    end
  end

  test "filtering for only Uncategorized returns only uncategorized transactions" do
    # Create a mix of categorized and uncategorized transactions
    categorized = create_transaction(
      account: @checking_account,
      amount: 100,
      category: categories(:food_and_drink)
    )

    uncategorized = create_transaction(
      account: @checking_account,
      amount: 200
    )

    # Filter for only uncategorized
    results = Transaction::Search.new(@family, filters: { categories: [ Category::UNCATEGORIZED_FILTER_VALUE ] }).transactions_scope
    result_ids = results.pluck(:id)

    # Should only include uncategorized transaction
    assert_includes result_ids, uncategorized.entryable.id
    assert_not_includes result_ids, categorized.entryable.id
    assert_equal 1, result_ids.size
  end

  test "filtering for Uncategorized plus a real category returns both" do
    # Create a travel category for testing
    travel_category = @family.categories.create!(
      name: "Travel",
      color: "#3b82f6"
    )

    # Create transactions with different categories
    food_transaction = create_transaction(
      account: @checking_account,
      amount: 100,
      category: categories(:food_and_drink)
    )

    travel_transaction = create_transaction(
      account: @checking_account,
      amount: 150,
      category: travel_category
    )

    uncategorized = create_transaction(
      account: @checking_account,
      amount: 200
    )

    # Filter for food category + uncategorized
    results = Transaction::Search.new(@family, filters: { categories: [ "Food & Drink", Category::UNCATEGORIZED_FILTER_VALUE ] }).transactions_scope
    result_ids = results.pluck(:id)

    # Should include both food and uncategorized
    assert_includes result_ids, food_transaction.entryable.id
    assert_includes result_ids, uncategorized.entryable.id
    # Should NOT include travel
    assert_not_includes result_ids, travel_transaction.entryable.id
    assert_equal 2, result_ids.size
  end

  test "filtering excludes uncategorized when not in filter" do
    # Create a mix of transactions
    categorized = create_transaction(
      account: @checking_account,
      amount: 100,
      category: categories(:food_and_drink)
    )

    uncategorized = create_transaction(
      account: @checking_account,
      amount: 200
    )

    # Filter for only food category (without Uncategorized)
    results = Transaction::Search.new(@family, filters: { categories: [ "Food & Drink" ] }).transactions_scope
    result_ids = results.pluck(:id)

    # Should only include categorized transaction
    assert_includes result_ids, categorized.entryable.id
    assert_not_includes result_ids, uncategorized.entryable.id
    assert_equal 1, result_ids.size
  end

  test "new family-based API works correctly" do
    # Create transactions for testing
    transaction1 = create_transaction(
      account: @checking_account,
      amount: 100,
      category: categories(:food_and_drink),
      kind: "standard"
    )

    transaction2 = create_transaction(
      account: @checking_account,
      amount: 200,
      kind: "funds_movement"
    )

    # Test new family-based API
    search = Transaction::Search.new(@family, filters: { types: [ "expense" ] })
    results = search.transactions_scope
    result_ids = results.pluck(:id)

    # Should include expense transactions
    assert_includes result_ids, transaction1.entryable.id
    # Should exclude transfer transactions
    assert_not_includes result_ids, transaction2.entryable.id

    # Test that the relation builds from family.transactions correctly
    assert_equal @family.transactions.joins(entry: :account).where(
      "entries.amount >= 0 AND NOT (transactions.kind IN (?))", Transaction::TRANSFER_KINDS
    ).count, results.count
  end

  test "transfer filter includes investment_contribution transactions" do
    investment_contribution = create_transaction(
      account: @checking_account,
      amount: 500,
      kind: "investment_contribution"
    )

    funds_movement = create_transaction(
      account: @checking_account,
      amount: 200,
      kind: "funds_movement"
    )

    search = Transaction::Search.new(@family, filters: { types: [ "transfer" ] })
    result_ids = search.transactions_scope.pluck(:id)

    assert_includes result_ids, investment_contribution.entryable.id
    assert_includes result_ids, funds_movement.entryable.id
  end

  test "expense filter excludes investment_contribution transactions when investing isn't counted as spending" do
    @family.update!(investment_contributions_as_spending: false)
    investment_contribution = create_transaction(
      account: @checking_account,
      amount: 500,
      kind: "investment_contribution"
    )

    standard_expense = create_transaction(
      account: @checking_account,
      amount: 100,
      kind: "standard"
    )

    search = Transaction::Search.new(@family, filters: { types: [ "expense" ] })
    result_ids = search.transactions_scope.pluck(:id)

    assert_not_includes result_ids, investment_contribution.entryable.id
    assert_includes result_ids, standard_expense.entryable.id
  end

  test "the type filter requires a family" do
    [ [ "expense" ], [ "transfer" ], [ "expense", "income", "transfer" ] ].each do |types|
      error = assert_raises(ArgumentError, types.inspect) do
        Transaction::Search.apply_type_filter(Transaction.joins(:entry), types, nil)
      end
      assert_equal "family is required to filter by type", error.message
    end
  end

  test "family-based API requires family parameter" do
    assert_raises(NoMethodError) do
      search = Transaction::Search.new({ types: [ "expense" ] })
      search.transactions_scope  # This will fail when trying to call .transactions on a Hash
    end
  end

  test "apply_category_filter requires family when categories are present" do
    assert_raises(ArgumentError) do
      Transaction::Search.apply_category_filter(Transaction.all, [ "Food & Drink" ], nil)
    end
  end

  # Totals method tests (lifted from Transaction::TotalsTest)

  test "totals computes basic expense and income totals" do
    # Create expense transaction
    expense_entry = create_transaction(
      account: @checking_account,
      amount: 100,
      category: categories(:food_and_drink),
      kind: "standard"
    )

    # Create income transaction
    income_entry = create_transaction(
      account: @checking_account,
      amount: -200,
      kind: "standard"
    )

    search = Transaction::Search.new(@family)
    totals = search.totals

    assert_equal 2, totals.count
    assert_equal Money.new(100, "USD"), totals.expense_money # $100
    assert_equal Money.new(200, "USD"), totals.income_money  # $200
  end

  test "totals excludes scheduled (future-dated) transactions by default" do
    create_transaction(account: @checking_account, amount: 100, kind: "standard", date: Date.current)
    create_transaction(account: @checking_account, amount: 5000, kind: "standard", date: 3.days.from_now.to_date)

    search = Transaction::Search.new(@family)
    totals = search.totals

    assert_equal 1, totals.count
    assert_equal 1, totals.excluded_scheduled_count
    assert_equal Money.new(100, "USD"), totals.expense_money
  end

  test "totals includes scheduled transactions when an explicit end_date filter is set" do
    create_transaction(account: @checking_account, amount: 100, kind: "standard", date: Date.current)
    create_transaction(account: @checking_account, amount: 5000, kind: "standard", date: 3.days.from_now.to_date)

    search = Transaction::Search.new(@family, filters: { end_date: 10.days.from_now.to_date.to_s })
    totals = search.totals

    assert_equal 2, totals.count
    assert_equal 0, totals.excluded_scheduled_count
    assert_equal Money.new(5100, "USD"), totals.expense_money
  end

  test "totals includes scheduled transactions when start_date is after today" do
    create_transaction(account: @checking_account, amount: 100, kind: "standard", date: Date.current)
    create_transaction(account: @checking_account, amount: 200, kind: "standard", date: 10.days.from_now.to_date)

    search = Transaction::Search.new(@family, filters: { start_date: 1.day.from_now.to_date.to_s })
    totals = search.totals

    assert_equal 1, totals.count
    assert_equal 0, totals.excluded_scheduled_count
    assert_equal Money.new(200, "USD"), totals.expense_money
  end

  test "totals handles multi-currency transactions with exchange rates" do
    # Create EUR transaction
    eur_entry = create_transaction(
      account: @checking_account,
      amount: 100,
      currency: "EUR",
      kind: "standard"
    )

    # Create exchange rate EUR -> USD
    ExchangeRate.create!(
      from_currency: "EUR",
      to_currency: "USD",
      rate: 1.1,
      date: eur_entry.date
    )

    # Create USD transaction
    usd_entry = create_transaction(
      account: @checking_account,
      amount: 50,
      currency: "USD",
      kind: "standard"
    )

    search = Transaction::Search.new(@family)
    totals = search.totals

    assert_equal 2, totals.count
    # EUR 100 * 1.1 + USD 50 = 110 + 50 = 160
    assert_equal Money.new(160, "USD"), totals.expense_money
    assert_equal Money.new(0, "USD"), totals.income_money
  end

  test "totals handles missing exchange rates gracefully" do
    # Create EUR transaction without exchange rate
    eur_entry = create_transaction(
      account: @checking_account,
      amount: 100,
      currency: "EUR",
      kind: "standard"
    )

    search = Transaction::Search.new(@family)
    totals = search.totals

    # Still counted as a transaction, but its amount is left out of the
    # totals: at 1 it read as $100 (#3640).
    assert_equal 1, totals.count
    assert_equal Money.new(0, "USD"), totals.expense_money
    assert_equal Money.new(0, "USD"), totals.income_money
  end

  test "totals respects category filters" do
    # Create transactions in different categories
    food_entry = create_transaction(
      account: @checking_account,
      amount: 100,
      category: categories(:food_and_drink),
      kind: "standard"
    )

    other_entry = create_transaction(
      account: @checking_account,
      amount: 50,
      category: categories(:income),
      kind: "standard"
    )

    # Filter by food category only
    search = Transaction::Search.new(@family, filters: { categories: [ "Food & Drink" ] })
    totals = search.totals

    assert_equal 1, totals.count
    assert_equal Money.new(100, "USD"), totals.expense_money # Only food transaction
    assert_equal Money.new(0, "USD"), totals.income_money
  end

  test "totals cache invalidates when family currency changes" do
    create_transaction(
      account: @checking_account,
      amount: 100,
      category: categories(:food_and_drink),
      kind: "standard"
    )

    search_usd = Transaction::Search.new(@family, filters: {})
    before_key = search_usd.cache_key_base
    totals_usd = search_usd.totals

    assert_equal Money.new(100, "USD"), totals_usd.expense_money

    @family.update!(currency: "EUR")
    search_eur = Transaction::Search.new(@family.reload, filters: {})
    after_key = search_eur.cache_key_base
    totals_eur = search_eur.totals

    assert_not_equal before_key, after_key
    assert_equal "EUR", totals_eur.expense_money.currency.iso_code
  end

  # An amount with no rate is left out of the totals. A rate stored after the
  # first render must reach them, or the totals stay short once the
  # missing-rate notice has gone.
  test "totals include an amount once its rate is stored after the first render" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    krw = @family.accounts.create!(name: "Seoul", balance: 0, currency: "KRW", accountable: Depository.new)
    create_transaction(account: krw, amount: 130_000, currency: "KRW", category: categories(:food_and_drink), kind: "standard")

    before = Transaction::Search.new(@family, filters: {}).totals.expense_money

    ExchangeRate.create!(from_currency: "KRW", to_currency: "USD", date: Date.current, rate: 0.00075)
    after = Transaction::Search.new(@family.reload, filters: {}).totals.expense_money

    assert_equal Money.new(97.5, "USD"), after - before, "the KRW expense at its new rate"
  end

  test "totals is served from cache when nothing has changed" do
    cache = ActiveSupport::Cache::MemoryStore.new
    Rails.stubs(:cache).returns(cache)

    search1 = Transaction::Search.new(@family)
    key1 = search1.cache_key_base
    result1 = search1.totals

    search2 = Transaction::Search.new(@family.reload)
    key2 = search2.cache_key_base

    assert_equal key1, key2
    assert_not_nil cache.read("transaction_search_totals/v6/#{ExchangeRate::CONVERSION_CACHE_VERSION}/#{key2}")
    assert_equal result1, search2.totals
  end

  # main's v4 shape: excluded_scheduled_count, but no transfer_count or
  # expense_count, and sums that counted excluded entries. Named (not an
  # anonymous Data class) so it can be Marshal-dumped into the cache.
  V4Totals = Data.define(
    :count, :excluded_scheduled_count, :income_money, :expense_money,
    :transfer_inflow_money, :transfer_outflow_money
  )

  test "totals does not serve a value cached under the v4 key" do
    cache = ActiveSupport::Cache::MemoryStore.new
    Rails.stubs(:cache).returns(cache)
    create_transaction(account: @checking_account, amount: 100, kind: "standard")

    search = Transaction::Search.new(@family)
    stale = V4Totals.new(
      count: 9, excluded_scheduled_count: 0, income_money: Money.new(999, "USD"),
      expense_money: Money.new(999, "USD"),
      transfer_inflow_money: Money.new(0, "USD"), transfer_outflow_money: Money.new(0, "USD")
    )
    cache.write("transaction_search_totals/v4/#{ExchangeRate::CONVERSION_CACHE_VERSION}/#{search.cache_key_base}", stale)

    assert_equal Money.new(100, "USD"), search.totals.expense_money
  end

  test "totals excludes excluded entries from income and expense" do
    create_transaction(account: @checking_account, amount: 100, kind: "standard")
    excluded_income = create_transaction(account: @checking_account, amount: -200, kind: "standard", excluded: true)

    search = Transaction::Search.new(@family)
    totals = search.totals

    assert_equal Money.new(0, "USD"), totals.income_money
    assert_equal Money.new(100, "USD"), totals.expense_money
    # The list still shows the excluded entry, and the count still matches the list.
    assert_includes search.transactions_scope.map(&:id), excluded_income.entryable_id
    assert_equal search.transactions_scope.count, totals.count
    assert_equal 2, totals.count
  end

  test "expense_count covers only the rows the expense sum includes" do
    create_transaction(account: @checking_account, amount: 100, kind: "standard")
    create_transaction(account: @checking_account, amount: 200, kind: "standard", excluded: true)
    create_transaction(account: @checking_account, amount: -50, kind: "standard") # income row, outside the expense sum
    krw = @family.accounts.create!(name: "Seoul", balance: 0, currency: "KRW", accountable: Depository.new)
    create_transaction(account: krw, amount: 130_000, currency: "KRW", kind: "standard") # no KRW rate, outside the expense sum

    totals = Transaction::Search.new(@family).totals

    assert_equal Money.new(100, "USD"), totals.expense_money
    assert_equal 1, totals.expense_count
    # The count still matches the list: all four rows.
    assert_equal 4, totals.count
  end

  test "totals excludes excluded transfers" do
    create_transaction(account: @checking_account, amount: -50, kind: "funds_movement")
    create_transaction(account: @checking_account, amount: -300, kind: "funds_movement", excluded: true)
    create_transaction(account: @checking_account, amount: 70, kind: "funds_movement")
    create_transaction(account: @checking_account, amount: 400, kind: "funds_movement", excluded: true)

    totals = Transaction::Search.new(@family).totals

    assert_equal Money.new(50, "USD"), totals.transfer_inflow_money
    assert_equal Money.new(70, "USD"), totals.transfer_outflow_money
  end

  test "totals counts transfers whether or not they are excluded" do
    create_transaction(account: @checking_account, amount: 100, kind: "standard")
    create_transaction(account: @checking_account, amount: -50, kind: "funds_movement")
    create_transaction(account: @checking_account, amount: -300, kind: "funds_movement", excluded: true)

    totals = Transaction::Search.new(@family).totals
    transfer_totals = Transaction::Search.new(@family, filters: { "types" => [ "transfer" ] }).totals

    assert_equal 2, totals.transfer_count
    assert_equal 3, totals.count
    assert_equal 2, transfer_totals.transfer_count
    assert_equal transfer_totals.count, transfer_totals.transfer_count
  end

  test "totals excludes an excluded split child" do
    parent = create_transaction(account: @checking_account, amount: 100, kind: "standard")
    kept, excluded = parent.split!([
      { name: "Kept", amount: 60 },
      { name: "Excluded", amount: 40, excluded: true }
    ])

    search = Transaction::Search.new(@family)

    assert_equal Money.new(60, "USD"), search.totals.expense_money
    assert_equal [ excluded.entryable_id, kept.entryable_id ].sort, search.transactions_scope.map(&:id).sort
  end

  # The dashboard and get_income_statement count loan payments (and, when the
  # family counts investing as spending, investment contributions) as
  # expenses whatever their sign (IncomeStatement::ScopedTransactionsQuery).
  # The summary must too, or a category's card and its click-through disagree.
  test "totals counts a loan payment as an expense" do
    create_transaction(account: @checking_account, amount: 500, kind: "loan_payment")
    create_transaction(account: @checking_account, amount: 100, kind: "standard")

    totals = Transaction::Search.new(@family).totals

    assert_equal Money.new(600, "USD"), totals.expense_money
    assert_equal Money.new(0, "USD"), totals.transfer_outflow_money
    assert_equal 2, totals.expense_count
  end

  test "totals counts a loan payment's inflow leg as an expense" do
    create_transaction(account: @loan_account, amount: -500, kind: "loan_payment")

    totals = Transaction::Search.new(@family).totals

    assert_equal Money.new(500, "USD"), totals.expense_money
    assert_equal Money.new(0, "USD"), totals.income_money
    assert_equal Money.new(0, "USD"), totals.transfer_inflow_money
    assert_equal Money.new(0, "USD"), totals.transfer_outflow_money
  end

  test "totals counts a loan payment transfer's outflow as an expense and keeps its inflow leg a transfer" do
    transfer = Transfer::Creator.new(
      family: @family, source_account_id: @checking_account.id, destination_account_id: @loan_account.id,
      date: Date.current, amount: 500
    ).create
    assert_equal "loan_payment", transfer.outflow_transaction.kind
    assert_equal "funds_movement", transfer.inflow_transaction.kind

    totals = Transaction::Search.new(@family).totals

    assert_equal Money.new(500, "USD"), totals.expense_money
    assert_equal Money.new(0, "USD"), totals.income_money
    assert_equal Money.new(500, "USD"), totals.transfer_inflow_money
    assert_equal Money.new(0, "USD"), totals.transfer_outflow_money
  end

  test "totals converts a foreign-currency loan payment at its rate" do
    entry = create_transaction(account: @checking_account, amount: 500, currency: "EUR", kind: "loan_payment")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", rate: 1.1, date: entry.date)

    totals = Transaction::Search.new(@family).totals

    assert_equal Money.new(550, "USD"), totals.expense_money
  end

  test "totaled_currencies names the currencies of the transfer kinds counted as expenses" do
    @family.update!(investment_contributions_as_spending: false)
    create_transaction(account: @checking_account, amount: 100, kind: "standard")
    create_transaction(account: @checking_account, amount: 500, currency: "KRW", kind: "loan_payment")
    create_transaction(account: @checking_account, amount: 300, currency: "GBP", kind: "investment_contribution")
    create_transaction(account: @checking_account, amount: 200, currency: "JPY", kind: "funds_movement")

    assert_equal %w[KRW USD], Transaction::Search.new(@family).totaled_currencies.sort

    @family.update!(investment_contributions_as_spending: true)

    assert_equal %w[GBP KRW USD], Transaction::Search.new(@family.reload).totaled_currencies.sort
  end

  test "totals counts an investment contribution as an expense when the family counts investing as spending" do
    @family.update!(investment_contributions_as_spending: true)
    create_transaction(account: @checking_account, amount: 300, kind: "investment_contribution")

    totals = Transaction::Search.new(@family).totals

    assert_equal Money.new(300, "USD"), totals.expense_money
    assert_equal Money.new(0, "USD"), totals.transfer_outflow_money
  end

  test "totals keeps an investment contribution a transfer when investing isn't counted as spending" do
    @family.update!(investment_contributions_as_spending: false)
    create_transaction(account: @checking_account, amount: 300, kind: "investment_contribution")

    totals = Transaction::Search.new(@family).totals

    assert_equal Money.new(0, "USD"), totals.expense_money
    assert_equal Money.new(300, "USD"), totals.transfer_outflow_money
  end

  test "totals keeps a counted kind with an internal-movement label a transfer" do
    @family.update!(investment_contributions_as_spending: true)
    entry = create_transaction(account: @checking_account, amount: 300, kind: "investment_contribution")
    entry.entryable.update!(investment_activity_label: "Sweep In")

    totals = Transaction::Search.new(@family).totals

    assert_equal Money.new(0, "USD"), totals.expense_money
    assert_equal Money.new(300, "USD"), totals.transfer_outflow_money
    assert_equal 1, totals.transfer_count
  end

  test "totals keeps funds movements and card payments as transfers" do
    create_transaction(account: @checking_account, amount: 200, kind: "funds_movement")
    create_transaction(account: @checking_account, amount: 150, kind: "cc_payment")
    create_transaction(account: @loan_account, amount: -200, kind: "funds_movement")

    totals = Transaction::Search.new(@family).totals

    assert_equal Money.new(0, "USD"), totals.expense_money
    assert_equal Money.new(0, "USD"), totals.income_money
    assert_equal Money.new(350, "USD"), totals.transfer_outflow_money
    assert_equal Money.new(200, "USD"), totals.transfer_inflow_money
  end

  # MerchantsController#show and the dashboard's Money flow Expenses link read
  # totals through this filter.
  test "totals with the expense type filter counts loan payments as the unfiltered totals do" do
    create_transaction(account: @checking_account, amount: 500, kind: "loan_payment")
    create_transaction(account: @checking_account, amount: 100, kind: "standard")
    create_transaction(account: @checking_account, amount: 200, kind: "funds_movement")

    unfiltered = Transaction::Search.new(@family).totals
    totals = Transaction::Search.new(@family, filters: { types: [ "expense" ] }).totals

    assert_equal Money.new(600, "USD"), unfiltered.expense_money
    assert_equal unfiltered.expense_money, totals.expense_money
    assert_equal 2, totals.expense_count
    assert_equal 2, totals.count
  end

  test "the income and expense type filter is the expense rows plus the income rows" do
    @family.update!(investment_contributions_as_spending: true)
    standard = create_transaction(account: @checking_account, amount: 100, kind: "standard")
    loan_payment = create_transaction(account: @checking_account, amount: 500, kind: "loan_payment")
    contribution = create_transaction(account: @checking_account, amount: 300, kind: "investment_contribution")
    income = create_transaction(account: @checking_account, amount: -50, kind: "standard")
    create_transaction(account: @checking_account, amount: 200, kind: "funds_movement")
    create_transaction(account: @checking_account, amount: -200, kind: "funds_movement")

    expense_ids = Transaction::Search.new(@family, filters: { types: [ "expense" ] }).transactions_scope.map(&:id)
    search = Transaction::Search.new(@family, filters: { types: [ "income", "expense" ] })

    assert_equal [ standard, loan_payment, contribution, income ].map(&:entryable_id).sort, search.transactions_scope.map(&:id).sort
    assert_empty expense_ids - search.transactions_scope.map(&:id)
    assert_equal Money.new(900, "USD"), search.totals.expense_money
  end

  # The property cost link and the bank fees insight link pass this flag, so
  # their lists leave out the transfers their own counts leave out.
  test "exclude_transfers leaves every transfer kind out" do
    standard = create_transaction(account: @checking_account, amount: 100, kind: "standard")
    income = create_transaction(account: @checking_account, amount: -50, kind: "standard")
    create_transaction(account: @checking_account, amount: 500, kind: "loan_payment")
    create_transaction(account: @checking_account, amount: 300, kind: "investment_contribution")
    create_transaction(account: @checking_account, amount: 200, kind: "funds_movement")

    search = Transaction::Search.new(@family, filters: { types: [ "income", "expense" ], exclude_transfers: true })

    assert_equal [ standard.entryable_id, income.entryable_id ].sort, search.transactions_scope.map(&:id).sort
    assert_equal Money.new(100, "USD"), search.totals.expense_money
    assert_equal 5, Transaction::Search.new(@family, filters: { exclude_transfers: false }).transactions_scope.count
  end

  test "the expense type filter counts the same investment contributions as the totals" do
    @family.update!(investment_contributions_as_spending: true)
    counted = create_transaction(account: @checking_account, amount: 300, kind: "investment_contribution")
    labelled = create_transaction(account: @checking_account, amount: 40, kind: "investment_contribution")
    labelled.entryable.update!(investment_activity_label: "Sweep In")

    assert_equal [ counted.entryable_id ], Transaction::Search.new(@family, filters: { types: [ "expense" ] }).transactions_scope.map(&:id)

    @family.update!(investment_contributions_as_spending: false)

    assert_empty Transaction::Search.new(@family.reload, filters: { types: [ "expense" ] }).transactions_scope
  end

  test "transfer_count leaves out the transfer kinds counted as expenses" do
    create_transaction(account: @checking_account, amount: 500, kind: "loan_payment")

    loan_only = Transaction::Search.new(@family, filters: { types: [ "transfer" ] }).totals

    assert_equal 1, loan_only.count
    assert_equal 0, loan_only.transfer_count

    @checking_account.entries.delete_all
    create_transaction(account: @checking_account, amount: 200, kind: "funds_movement")

    neutral_only = Transaction::Search.new(@family, filters: { types: [ "transfer" ] }).totals

    assert_equal 1, neutral_only.transfer_count
    assert_equal neutral_only.count, neutral_only.transfer_count
  end

  test "totals cache changes when investment_contributions_as_spending toggles" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    @family.update!(investment_contributions_as_spending: true)
    create_transaction(account: @checking_account, amount: 300, kind: "investment_contribution")

    before = Transaction::Search.new(@family.reload).totals.expense_money
    @family.update!(investment_contributions_as_spending: false)
    after = Transaction::Search.new(@family.reload).totals.expense_money

    assert_equal Money.new(300, "USD"), before - after
  end

  test "totals matches the income statement for a loan payment category" do
    loan_payments = @family.categories.create!(name: "Mortgage repayments", color: "#6471eb")
    create_transaction(account: @checking_account, amount: 500, kind: "loan_payment", category: loan_payments)
    create_transaction(account: @checking_account, amount: 100, kind: "standard", category: loan_payments)
    labelled = create_transaction(account: @checking_account, amount: 70, kind: "loan_payment", category: loan_payments)
    labelled.entryable.update!(investment_activity_label: "Transfer")

    period = Period.custom(start_date: Date.current - 1.day, end_date: Date.current)
    statement_total = IncomeStatement.new(@family, user: users(:family_admin))
      .expense_totals(period: period)
      .category_totals.find { |ct| ct.category.id == loan_payments.id }.total

    totals = Transaction::Search.new(
      @family,
      filters: { categories: [ loan_payments.name ], start_date: period.start_date.to_s, end_date: period.end_date.to_s }
    ).totals

    assert_equal 600, statement_total
    assert_equal Money.new(statement_total, "USD"), totals.expense_money
  end

  test "category filter includes subcategories" do
    # Create a transaction with the parent category
    parent_entry = create_transaction(
      account: @checking_account,
      amount: 100,
      category: categories(:food_and_drink),
      kind: "standard"
    )

    # Create a transaction with the subcategory (fixture :subcategory has name "Restaurants", parent "Food & Drink")
    subcategory_entry = create_transaction(
      account: @checking_account,
      amount: 75,
      category: categories(:subcategory),
      kind: "standard"
    )

    # Create a transaction with a different category
    other_entry = create_transaction(
      account: @checking_account,
      amount: 50,
      category: categories(:income),
      kind: "standard"
    )

    # Filter by parent category only - should include both parent and subcategory transactions
    search = Transaction::Search.new(@family, filters: { categories: [ "Food & Drink" ] })
    results = search.transactions_scope
    result_ids = results.pluck(:id)

    # Should include both parent and subcategory transactions
    assert_includes result_ids, parent_entry.entryable.id
    assert_includes result_ids, subcategory_entry.entryable.id
    # Should not include transactions with different category
    assert_not_includes result_ids, other_entry.entryable.id

    # Verify totals also include subcategory transactions
    totals = search.totals
    assert_equal 2, totals.count
    assert_equal Money.new(175, "USD"), totals.expense_money # 100 + 75
  end

  test "totals respects type filters" do
    # Create expense and income transactions
    expense_entry = create_transaction(
      account: @checking_account,
      amount: 100,
      kind: "standard"
    )

    income_entry = create_transaction(
      account: @checking_account,
      amount: -200,
      kind: "standard"
    )

    # Filter by expense type only
    search = Transaction::Search.new(@family, filters: { types: [ "expense" ] })
    totals = search.totals

    assert_equal 1, totals.count
    assert_equal Money.new(100, "USD"), totals.expense_money
    assert_equal Money.new(0, "USD"), totals.income_money
  end

  test "totals handles empty results" do
    search = Transaction::Search.new(@family)
    totals = search.totals

    assert_equal 0, totals.count
    assert_equal Money.new(0, "USD"), totals.expense_money
    assert_equal Money.new(0, "USD"), totals.income_money
  end

  test "category filter handles non-existent category names without SQL error" do
    # Create a transaction with an existing category
    existing_entry = create_transaction(
      account: @checking_account,
      amount: 100,
      category: categories(:food_and_drink),
      kind: "standard"
    )

    # Search for non-existent category names (parent_category_ids will be empty)
    # This should not cause a SQL error with "IN ()"
    search = Transaction::Search.new(@family, filters: { categories: [ "Non-Existent Category 1", "Non-Existent Category 2" ] })
    results = search.transactions_scope
    result_ids = results.pluck(:id)

    # Should not include any transactions since categories don't exist
    assert_not_includes result_ids, existing_entry.entryable.id
    assert_equal 0, result_ids.length

    # Verify totals also work without error
    totals = search.totals
    assert_equal 0, totals.count
    assert_equal Money.new(0, "USD"), totals.expense_money
  end

  test "search matches entries name OR notes with ILIKE" do
    # Transaction with matching text in name only
    name_match = create_transaction(
      account: @checking_account,
      amount: 100,
      kind: "standard",
      name: "Grocery Store"
    )

    # Transaction with matching text in notes only
    notes_match = create_transaction(
      account: @checking_account,
      amount: 50,
      kind: "standard",
      name: "Credit Card Payment",
      notes: "Payment of 50 USD at Grocery Mart on 2026-11-01"
    )

    # Transaction with no matching text
    no_match = create_transaction(
      account: @checking_account,
      amount: 75,
      kind: "standard",
      name: "Gas station",
      notes: "Fuel refill"
    )

    search = Transaction::Search.new(
      @family,
      filters: { search: "grocery" }
    )

    results = search.transactions_scope
    result_ids = results.pluck(:id)

    # Should match name
    assert_includes result_ids, name_match.entryable.id

    # Should match notes
    assert_includes result_ids, notes_match.entryable.id

    # Should not match unrelated transactions
    assert_not_includes result_ids, no_match.entryable.id
  end

  test "uncategorized filter works regardless of current locale since the filter value is a stable sentinel" do
    # The category filter now matches on the stable Category::UNCATEGORIZED_FILTER_VALUE sentinel
    # (not the translated display name), so the current locale can no longer affect matching.
    uncategorized1 = create_transaction(
      account: @checking_account,
      amount: 100,
      kind: "standard"
    )

    uncategorized2 = create_transaction(
      account: @checking_account,
      amount: 200,
      kind: "standard"
    )

    categorized = create_transaction(
      account: @checking_account,
      amount: 300,
      category: categories(:food_and_drink),
      kind: "standard"
    )

    LanguagesHelper::SUPPORTED_LOCALES.each do |locale|
      I18n.with_locale(locale) do
        results = Transaction::Search.new(@family, filters: { categories: [ Category::UNCATEGORIZED_FILTER_VALUE ] }).transactions_scope
        result_ids = results.pluck(:id)

        assert_includes result_ids, uncategorized1.entryable.id
        assert_includes result_ids, uncategorized2.entryable.id
        assert_not_includes result_ids, categorized.entryable.id
      end
    end
  end

  test "a real category literally named like the localized Uncategorized label remains selectable" do
    # Regression test: filter values are opaque sentinels (Category::UNCATEGORIZED_FILTER_VALUE), not the
    # translated display name, so a category a user happens to name "Uncategorized" can't be misdetected
    # as the synthetic filter option.
    lookalike_category = @family.categories.create!(
      name: Category.uncategorized_name,
      color: "#123456"
    )

    lookalike_transaction = create_transaction(
      account: @checking_account,
      amount: 100,
      category: lookalike_category,
      kind: "standard"
    )

    uncategorized_transaction = create_transaction(
      account: @checking_account,
      amount: 200,
      kind: "standard"
    )

    results = Transaction::Search.new(@family, filters: { categories: [ lookalike_category.name ] }).transactions_scope
    result_ids = results.pluck(:id)

    assert_includes result_ids, lookalike_transaction.entryable.id
    assert_not_includes result_ids, uncategorized_transaction.entryable.id
  end

  test "filtering for only No merchant returns only transactions without a merchant" do
    with_merchant = create_transaction(
      account: @checking_account,
      amount: 100,
      merchant: merchants(:netflix),
      kind: "standard"
    )

    without_merchant = create_transaction(
      account: @checking_account,
      amount: 200,
      kind: "standard"
    )

    results = Transaction::Search.new(@family, filters: { merchants: [ Merchant::NO_MERCHANT_FILTER_VALUE ] }).transactions_scope
    result_ids = results.pluck(:id)

    assert_includes result_ids, without_merchant.entryable.id
    assert_not_includes result_ids, with_merchant.entryable.id
  end

  test "filtering for No merchant plus a real merchant returns both" do
    with_netflix = create_transaction(
      account: @checking_account,
      amount: 100,
      merchant: merchants(:netflix),
      kind: "standard"
    )

    with_amazon = create_transaction(
      account: @checking_account,
      amount: 150,
      merchant: merchants(:amazon),
      kind: "standard"
    )

    without_merchant = create_transaction(
      account: @checking_account,
      amount: 200,
      kind: "standard"
    )

    results = Transaction::Search.new(
      @family,
      filters: { merchants: [ merchants(:netflix).name, Merchant::NO_MERCHANT_FILTER_VALUE ] }
    ).transactions_scope
    result_ids = results.pluck(:id)

    assert_includes result_ids, with_netflix.entryable.id
    assert_includes result_ids, without_merchant.entryable.id
    assert_not_includes result_ids, with_amazon.entryable.id
  end

  test "filtering excludes transactions without a merchant when No merchant is not in the filter" do
    with_merchant = create_transaction(
      account: @checking_account,
      amount: 100,
      merchant: merchants(:netflix),
      kind: "standard"
    )

    without_merchant = create_transaction(
      account: @checking_account,
      amount: 200,
      kind: "standard"
    )

    results = Transaction::Search.new(@family, filters: { merchants: [ merchants(:netflix).name ] }).transactions_scope
    result_ids = results.pluck(:id)

    assert_includes result_ids, with_merchant.entryable.id
    assert_not_includes result_ids, without_merchant.entryable.id
  end

  test "filtering for only Untagged returns only transactions without tags" do
    with_tag = create_transaction(
      account: @checking_account,
      amount: 100,
      tags: [ tags(:one) ],
      kind: "standard"
    )

    without_tag = create_transaction(
      account: @checking_account,
      amount: 200,
      kind: "standard"
    )

    results = Transaction::Search.new(@family, filters: { tags: [ Tag::UNTAGGED_FILTER_VALUE ] }).transactions_scope
    result_ids = results.pluck(:id)

    assert_includes result_ids, without_tag.entryable.id
    assert_not_includes result_ids, with_tag.entryable.id
  end

  test "filtering for Untagged plus a real tag returns both" do
    with_trips_tag = create_transaction(
      account: @checking_account,
      amount: 100,
      tags: [ tags(:one) ],
      kind: "standard"
    )

    with_other_tag = create_transaction(
      account: @checking_account,
      amount: 150,
      tags: [ tags(:two) ],
      kind: "standard"
    )

    without_tag = create_transaction(
      account: @checking_account,
      amount: 200,
      kind: "standard"
    )

    results = Transaction::Search.new(
      @family,
      filters: { tags: [ tags(:one).name, Tag::UNTAGGED_FILTER_VALUE ] }
    ).transactions_scope
    result_ids = results.pluck(:id)

    assert_includes result_ids, with_trips_tag.entryable.id
    assert_includes result_ids, without_tag.entryable.id
    assert_not_includes result_ids, with_other_tag.entryable.id
  end

  test "filtering excludes transactions without tags when Untagged is not in the filter" do
    with_tag = create_transaction(
      account: @checking_account,
      amount: 100,
      tags: [ tags(:one) ],
      kind: "standard"
    )

    without_tag = create_transaction(
      account: @checking_account,
      amount: 200,
      kind: "standard"
    )

    results = Transaction::Search.new(@family, filters: { tags: [ tags(:one).name ] }).transactions_scope
    result_ids = results.pluck(:id)

    assert_includes result_ids, with_tag.entryable.id
    assert_not_includes result_ids, without_tag.entryable.id
  end

  test "a real merchant literally named like the localized No merchant label remains selectable" do
    # Regression test: filter values are opaque sentinels (Merchant::NO_MERCHANT_FILTER_VALUE), not the
    # translated display name, so a merchant a user happens to name "No merchant" can't be misdetected
    # as the synthetic filter option.
    lookalike_merchant = @family.merchants.create!(
      name: Merchant.no_merchant_name,
      color: "#123456"
    )

    lookalike_transaction = create_transaction(
      account: @checking_account,
      amount: 100,
      merchant: lookalike_merchant,
      kind: "standard"
    )

    without_merchant = create_transaction(
      account: @checking_account,
      amount: 200,
      kind: "standard"
    )

    results = Transaction::Search.new(@family, filters: { merchants: [ lookalike_merchant.name ] }).transactions_scope
    result_ids = results.pluck(:id)

    assert_includes result_ids, lookalike_transaction.entryable.id
    assert_not_includes result_ids, without_merchant.entryable.id
  end

  test "a real tag literally named like the localized Untagged label remains selectable" do
    lookalike_tag = @family.tags.create!(name: Tag.untagged_name)

    lookalike_transaction = create_transaction(
      account: @checking_account,
      amount: 100,
      tags: [ lookalike_tag ],
      kind: "standard"
    )

    without_tag = create_transaction(
      account: @checking_account,
      amount: 200,
      kind: "standard"
    )

    results = Transaction::Search.new(@family, filters: { tags: [ lookalike_tag.name ] }).transactions_scope
    result_ids = results.pluck(:id)

    assert_includes result_ids, lookalike_transaction.entryable.id
    assert_not_includes result_ids, without_tag.entryable.id
  end

  test "Untagged filter works with controller-style reverse_chronological ordering" do
    # Regression test for a PostgreSQL error: a top-level `.distinct` combined with `reverse_chronological`'s
    # CASE-expression ORDER BY raises PG::InvalidColumnReference, since DISTINCT requires every ORDER BY
    # expression to appear in the select list. apply_tag_filter must not add one.
    with_tag = create_transaction(
      account: @checking_account,
      amount: 100,
      tags: [ tags(:one), tags(:two) ],
      kind: "standard"
    )

    without_tag = create_transaction(
      account: @checking_account,
      amount: 200,
      kind: "standard"
    )

    results = Transaction::Search.new(@family, filters: { tags: [ Tag::UNTAGGED_FILTER_VALUE ] }).transactions_scope

    assert_nothing_raised do
      results.reverse_chronological.to_a
    end

    result_ids = results.pluck(:id)
    assert_includes result_ids, without_tag.entryable.id
    assert_not_includes result_ids, with_tag.entryable.id
  end

  test "empty accessible_account_ids yields no visible transactions" do
    create_transaction(account: @checking_account, amount: 100)

    search = Transaction::Search.new(@family, filters: {}, accessible_account_ids: [])

    assert_empty search.transactions_scope
  end

  test "totals handles empty accessible_account_ids without raising" do
    create_transaction(account: @checking_account, amount: 100)

    search = Transaction::Search.new(@family, filters: {}, accessible_account_ids: [])
    totals = search.totals

    assert_equal 0, totals.count
    assert_equal Money.new(0, @family.currency), totals.expense_money
    assert_equal Money.new(0, @family.currency), totals.income_money
    assert_equal Money.new(0, @family.currency), totals.transfer_inflow_money
    assert_equal Money.new(0, @family.currency), totals.transfer_outflow_money
  end

  test "status filter matches pending transactions for every supported provider" do
    confirmed = create_transaction(account: @checking_account, amount: 100, kind: "standard")

    # One pending transaction per provider in PENDING_PROVIDERS. Regression for the
    # status filter only checking simplefin/plaid/lunchflow and silently dropping
    # enable_banking pending transactions.
    pending_by_provider = Transaction::PENDING_PROVIDERS.index_with do |provider|
      entry = create_transaction(account: @checking_account, amount: 100, kind: "standard")
      entry.entryable.update!(extra: { provider => { "pending" => true } })
      entry.entryable.id
    end

    pending_ids = Transaction::Search.new(@family, filters: { status: [ "pending" ] }).transactions_scope.pluck(:id)
    confirmed_ids = Transaction::Search.new(@family, filters: { status: [ "confirmed" ] }).transactions_scope.pluck(:id)

    pending_by_provider.each do |provider, txn_id|
      assert_includes pending_ids, txn_id, "#{provider} pending txn should match the pending filter"
      assert_not_includes confirmed_ids, txn_id, "#{provider} pending txn should be excluded from the confirmed filter"
    end

    assert_includes confirmed_ids, confirmed.entryable.id
    assert_not_includes pending_ids, confirmed.entryable.id
  end

  test "reconcile_status filter matches the selected manual reconciliation statuses" do
    unreconciled = create_transaction(account: @checking_account, amount: 100, kind: "standard")
    cleared = create_transaction(account: @checking_account, amount: 100, kind: "standard")
    reconciled = create_transaction(account: @checking_account, amount: 100, kind: "standard")

    cleared.update!(reconciled_status: "cleared")
    reconciled.update!(reconciled_status: "reconciled")

    cleared_ids = Transaction::Search.new(@family, filters: { reconcile_status: [ "cleared" ] }).transactions_scope.pluck(:id)
    assert_includes cleared_ids, cleared.entryable.id
    assert_not_includes cleared_ids, unreconciled.entryable.id
    assert_not_includes cleared_ids, reconciled.entryable.id

    cleared_or_reconciled_ids = Transaction::Search.new(@family, filters: { reconcile_status: [ "cleared", "reconciled" ] }).transactions_scope.pluck(:id)
    assert_includes cleared_or_reconciled_ids, cleared.entryable.id
    assert_includes cleared_or_reconciled_ids, reconciled.entryable.id
    assert_not_includes cleared_or_reconciled_ids, unreconciled.entryable.id
  end

  test "reconcile_status filter is a no-op when blank" do
    entry = create_transaction(account: @checking_account, amount: 100, kind: "standard")

    ids = Transaction::Search.new(@family, filters: { reconcile_status: [] }).transactions_scope.pluck(:id)

    assert_includes ids, entry.entryable.id
  end

  test "reconcile_status filter excludes synced accounts even though they default to unreconciled" do
    manual_entry = create_transaction(account: @checking_account, amount: 100, kind: "standard")
    synced_account = accounts(:connected)
    synced_entry = create_transaction(account: synced_account, amount: 100, kind: "standard")

    assert_equal "unreconciled", manual_entry.reconciled_status
    assert_equal "unreconciled", synced_entry.reconciled_status

    ids = Transaction::Search.new(@family, filters: { reconcile_status: [ "unreconciled" ] }).transactions_scope.pluck(:id)

    assert_includes ids, manual_entry.entryable.id
    assert_not_includes ids, synced_entry.entryable.id
  end

  # Regression for https://github.com/we-promise/sure/issues/3174
  # The summary box (COUNT / SUM) on the Transactions page inflated when a
  # transaction was tagged with multiple of the filtered tags, because the
  # previous INNER JOIN produced one row per matching tag while the list
  # deduplicated. These tests pin the invariant: totals.count must equal
  # the deduplicated transaction count.
  test "tag filter matches transactions with any of the filtered tags, once each" do
    tag_a = @family.tags.create!(name: "TagA")
    tag_b = @family.tags.create!(name: "TagB")
    tag_c = @family.tags.create!(name: "TagC")

    # One transaction carrying two of the filtered tags.
    double_tagged = create_transaction(account: @checking_account, amount: 100, kind: "standard")
    double_tagged.entryable.tags << tag_a
    double_tagged.entryable.tags << tag_b

    # One transaction carrying one of the filtered tags.
    single_tagged = create_transaction(account: @checking_account, amount: 50, kind: "standard")
    single_tagged.entryable.tags << tag_a

    # One transaction carrying only a tag NOT in the filter set.
    unrelated = create_transaction(account: @checking_account, amount: 75, kind: "standard")
    unrelated.entryable.tags << tag_c

    search = Transaction::Search.new(@family, filters: { tags: [ "TagA", "TagB" ] })
    result_ids = search.transactions_scope.distinct.pluck(:id)

    assert_includes result_ids, double_tagged.entryable.id
    assert_includes result_ids, single_tagged.entryable.id
    assert_not_includes result_ids, unrelated.entryable.id
  end

  # Pins the exact bug from #3174: the list count and the summary count must
  # match even when a transaction is tagged with more than one filtered tag.
  test "totals.count is not inflated when a transaction has multiple matching tags" do
    tag_a = @family.tags.create!(name: "FanA")
    tag_b = @family.tags.create!(name: "FanB")

    double_tagged = create_transaction(account: @checking_account, amount: 100, kind: "standard")
    double_tagged.entryable.tags << tag_a
    double_tagged.entryable.tags << tag_b

    single_tagged = create_transaction(account: @checking_account, amount: 50, kind: "standard")
    single_tagged.entryable.tags << tag_a

    # Sanity: the list deduplicates — exactly 2 rows.
    list_count = Transaction::Search.new(@family, filters: { tags: [ "FanA", "FanB" ] })
                                    .transactions_scope.count

    # The summary box must return the same number — without the EXISTS-style
    # subquery fix, `.joins(:tags)` produced 3 rows (2 for double_tagged + 1
    # for single_tagged), so `tot.count` returned 3.
    totals = Transaction::Search.new(@family, filters: { tags: [ "FanA", "FanB" ] }).totals

    assert_equal 2, list_count
    assert_equal 2, totals.count, "summary count must equal the deduplicated list count (see #3174)"
    assert_equal Money.new(150, "USD"), totals.expense_money, "SUM must not double-count tagged rows"
  end

  # Extends the invariant to a three-way tag fan-out, so a future INNER JOIN
  # regression can't hide behind the two-tag case above.
  test "totals.count is stable when a transaction has three matching tags" do
    t1 = @family.tags.create!(name: "Triple1")
    t2 = @family.tags.create!(name: "Triple2")
    t3 = @family.tags.create!(name: "Triple3")

    triple_tagged = create_transaction(account: @checking_account, amount: 42, kind: "standard")
    triple_tagged.entryable.tags << t1
    triple_tagged.entryable.tags << t2
    triple_tagged.entryable.tags << t3

    totals = Transaction::Search.new(@family, filters: { tags: [ "Triple1", "Triple2", "Triple3" ] }).totals

    assert_equal 1, totals.count, "a single transaction tagged with all three must be counted once"
    assert_equal Money.new(42, "USD"), totals.expense_money
  end

  test "ai_status current returns transactions whose auto-assigned category still applies" do
    tx_a = create_transaction(account: @checking_account, amount: 100, kind: "standard").entryable
    tx_a.enrich_attribute(:category_id, categories(:food_and_drink).id, source: "ai")

    tx_b = create_transaction(account: @checking_account, amount: 50, kind: "standard").entryable
    tx_b.enrich_attribute(:category_id, categories(:income).id, source: "bayes")

    tx_c = create_transaction(account: @checking_account, amount: 25, kind: "standard").entryable
    tx_c.enrich_attribute(:category_id, categories(:income).id, source: "ai")
    tx_c.update!(category: categories(:food_and_drink))

    tx_d = create_transaction(account: @checking_account, amount: 10, kind: "standard").entryable

    result_ids = Transaction::Search.new(@family, filters: { ai_status: [ "current" ] })
                                  .transactions_scope.pluck(:id)

    assert_equal [ tx_a.id, tx_b.id ].sort, result_ids.sort
    assert_not_includes result_ids, tx_c.id, "a changed-afterwards category is history, not current"
    assert_not_includes result_ids, tx_d.id
  end

  test "ai_status history returns transactions changed after auto-categorization" do
    tx_a = create_transaction(account: @checking_account, amount: 100, kind: "standard").entryable
    tx_a.enrich_attribute(:category_id, categories(:food_and_drink).id, source: "ai")

    tx_c = create_transaction(account: @checking_account, amount: 25, kind: "standard").entryable
    tx_c.enrich_attribute(:category_id, categories(:income).id, source: "ai")
    tx_c.update!(category: categories(:food_and_drink))

    tx_d = create_transaction(account: @checking_account, amount: 10, kind: "standard").entryable

    result_ids = Transaction::Search.new(@family, filters: { ai_status: [ "history" ] })
                                  .transactions_scope.pluck(:id)

    assert_equal [ tx_c.id ], result_ids
    assert_not_includes result_ids, tx_a.id, "a still-current assignment is not history"
    assert_not_includes result_ids, tx_d.id
  end

  test "ai_status with both values returns any automatic enrichment" do
    tx_a = create_transaction(account: @checking_account, amount: 100, kind: "standard").entryable
    tx_a.enrich_attribute(:category_id, categories(:food_and_drink).id, source: "ai")

    tx_c = create_transaction(account: @checking_account, amount: 25, kind: "standard").entryable
    tx_c.enrich_attribute(:category_id, categories(:income).id, source: "ai")
    tx_c.update!(category: categories(:food_and_drink))

    tx_d = create_transaction(account: @checking_account, amount: 10, kind: "standard").entryable

    result_ids = Transaction::Search.new(@family, filters: { ai_status: [ "current", "history" ] })
                                  .transactions_scope.pluck(:id)

    assert_equal [ tx_a.id, tx_c.id ].sort, result_ids.sort
    assert_not_includes result_ids, tx_d.id
  end

  test "ai_status empty or absent leaves the scope unchanged" do
    tx = create_transaction(account: @checking_account, amount: 100, kind: "standard").entryable

    assert_equal [ tx.id ], Transaction::Search.new(@family).transactions_scope.pluck(:id)
    assert_equal [ tx.id ], Transaction::Search.new(@family, filters: { ai_status: [] }).transactions_scope.pluck(:id)
  end

  test "ai_status ignores values outside the whitelist" do
    tx = create_transaction(account: @checking_account, amount: 100, kind: "standard").entryable

    result_ids = Transaction::Search.new(@family, filters: { ai_status: [ "bogus" ] })
                                  .transactions_scope.pluck(:id)

    assert_equal [ tx.id ], result_ids
  end

  test "a transaction with matching ai and bayes rows is returned and counted once" do
    tx = create_transaction(account: @checking_account, amount: 100, kind: "standard").entryable
    tx.enrich_attribute(:category_id, categories(:food_and_drink).id, source: "ai")
    tx.update!(category: categories(:income))
    tx.enrich_attribute(:category_id, categories(:food_and_drink).id, source: "bayes")

    search = Transaction::Search.new(@family, filters: { ai_status: [ "current" ] })

    assert_equal [ tx.id ], search.transactions_scope.pluck(:id)
    assert_equal 1, search.totals.count, "two matching enrichment rows must not double-count (see #3174)"
  end

  test "ai_status composes with the categories filter" do
    tx_a = create_transaction(account: @checking_account, amount: 100, kind: "standard").entryable
    tx_a.enrich_attribute(:category_id, categories(:food_and_drink).id, source: "ai")

    tx_b = create_transaction(account: @checking_account, amount: 50, kind: "standard").entryable
    tx_b.enrich_attribute(:category_id, categories(:income).id, source: "ai")

    result_ids = Transaction::Search.new(@family, filters: { ai_status: [ "current" ], categories: [ "Food & Drink" ] })
                                  .transactions_scope.pluck(:id)

    assert_equal [ tx_a.id ], result_ids
  end

  test "clearing the category after auto-categorization counts as history" do
    tx = create_transaction(account: @checking_account, amount: 100, kind: "standard").entryable
    tx.enrich_attribute(:category_id, categories(:food_and_drink).id, source: "ai")
    tx.update!(category: nil)

    history_ids = Transaction::Search.new(@family, filters: { ai_status: [ "history" ] })
                                   .transactions_scope.pluck(:id)
    current_ids = Transaction::Search.new(@family, filters: { ai_status: [ "current" ] })
                                   .transactions_scope.pluck(:id)

    assert_equal [ tx.id ], history_ids
    assert_empty current_ids
  end

  test "attachment_status with returns only transactions that have a file" do
    with_file = create_transaction(account: @checking_account, amount: 100, kind: "standard").entryable
    attach_file(with_file)

    without_file = create_transaction(account: @checking_account, amount: 50, kind: "standard").entryable

    result_ids = Transaction::Search.new(@family, filters: { attachment_status: [ "with" ] })
                                  .transactions_scope.pluck(:id)

    assert_equal [ with_file.id ], result_ids
    assert_not_includes result_ids, without_file.id
  end

  test "attachment_status without returns only transactions that have no file" do
    with_file = create_transaction(account: @checking_account, amount: 100, kind: "standard").entryable
    attach_file(with_file)

    without_file = create_transaction(account: @checking_account, amount: 50, kind: "standard").entryable

    result_ids = Transaction::Search.new(@family, filters: { attachment_status: [ "without" ] })
                                  .transactions_scope.pluck(:id)

    assert_equal [ without_file.id ], result_ids
  end

  test "attachment_status with both, no or unknown values leaves the scope unchanged" do
    with_file = create_transaction(account: @checking_account, amount: 100, kind: "standard").entryable
    attach_file(with_file)

    without_file = create_transaction(account: @checking_account, amount: 50, kind: "standard").entryable

    expected = [ with_file.id, without_file.id ].sort

    [ [ "with", "without" ], [], [ "bogus" ] ].each do |statuses|
      result_ids = Transaction::Search.new(@family, filters: { attachment_status: statuses })
                                    .transactions_scope.pluck(:id)

      assert_equal expected, result_ids.sort, "attachment_status #{statuses.inspect} must not filter"
    end
  end

  test "a transaction with several files is returned and counted once" do
    tx = create_transaction(account: @checking_account, amount: 100, kind: "standard").entryable
    attach_file(tx, filename: "invoice.pdf")
    attach_file(tx, filename: "receipt.pdf")

    search = Transaction::Search.new(@family, filters: { attachment_status: [ "with" ] })

    assert_equal [ tx.id ], search.transactions_scope.pluck(:id)
    assert_equal 1, search.totals.count
  end

  test "split children count as attached when the file is on their parent" do
    parent = create_transaction(account: @checking_account, amount: 100, kind: "standard")
    attach_file(parent.entryable)
    child_ids = parent.split!([ { name: "Part one", amount: 60 }, { name: "Part two", amount: 40 } ]).map(&:entryable_id)

    plain = create_transaction(account: @checking_account, amount: 25, kind: "standard").entryable

    with_ids = Transaction::Search.new(@family, filters: { attachment_status: [ "with" ] })
                                .transactions_scope.pluck(:id)
    without_ids = Transaction::Search.new(@family, filters: { attachment_status: [ "without" ] })
                                   .transactions_scope.pluck(:id)

    assert_equal child_ids.sort, with_ids.sort
    assert_equal [ plain.id ], without_ids
  end

  test "a split child's own file does not mark its siblings as attached" do
    parent = create_transaction(account: @checking_account, amount: 100, kind: "standard")
    with_file, without_file = parent.split!([ { name: "Part one", amount: 60 }, { name: "Part two", amount: 40 } ]).map(&:entryable)
    attach_file(with_file)

    with_ids = Transaction::Search.new(@family, filters: { attachment_status: [ "with" ] })
                                .transactions_scope.pluck(:id)
    without_ids = Transaction::Search.new(@family, filters: { attachment_status: [ "without" ] })
                                   .transactions_scope.pluck(:id)

    assert_equal [ with_file.id ], with_ids
    assert_equal [ without_file.id ], without_ids
  end

  # The API's filters (Api::V1::TransactionsController#index) are attributes
  # whose defaults leave the web query exactly as it was.
  test "the defaults reproduce the web query" do
    web_query = @family.transactions.merge(Entry.excluding_split_parents)
                       .where(accounts: { status: [ "draft", "active" ] })

    assert_equal web_query.to_sql, Transaction::Search.new(@family).transactions_scope.to_sql

    filters = { search: "coffee", merchants: [ merchants(:netflix).name ], start_date: "2026-01-01" }
    web_query = Transaction::Search.apply_merchant_filter(web_query, filters[:merchants])
    web_query = EntrySearch.apply_search_filter(web_query, filters[:search])
    web_query = EntrySearch.apply_date_filters(web_query, filters[:start_date], nil)

    assert_equal web_query.to_sql, Transaction::Search.new(@family, filters:).transactions_scope.to_sql
  end

  test "include_split_parents keeps split parents next to their children" do
    parent = create_transaction(account: @checking_account, amount: 100)
    children = parent.split!([ { name: "One", amount: 60 }, { name: "Two", amount: 40 } ]).map(&:entryable_id)

    assert_equal children.sort, search_ids
    search = Transaction::Search.new(@family, include_split_parents: true)
    assert_equal [ parent.entryable_id, *children ].sort, search.transactions_scope.pluck(:id).sort
    assert_not_equal Transaction::Search.new(@family).cache_key_base, search.cache_key_base
  end

  # Callers such as the assistant pass user input as filters, so the caller's
  # options are not among them.
  test "caller options are keywords, not filters" do
    %i[include_split_parents exclude_split_parents search_merchant_names].each do |key|
      assert_raises(ActiveModel::UnknownAttributeError, key.to_s) do
        Transaction::Search.new(@family, filters: { key => false })
      end
    end
  end

  test "excluded keeps only rows with that excluded flag" do
    counted = create_transaction(account: @checking_account, amount: 10)
    excluded = create_transaction(account: @checking_account, amount: 20, excluded: true)

    assert_equal [ counted.entryable_id ], search_ids(excluded: false)
    assert_equal [ excluded.entryable_id ], search_ids(excluded: true)
    assert_equal [ counted, excluded ].map(&:entryable_id).sort, search_ids(excluded: nil)
  end

  test "category_ids, merchant_ids and tag_ids match ids exactly, and an empty list matches nothing" do
    parent = categories(:food_and_drink)
    child = @family.categories.create!(name: "Search child #{SecureRandom.hex(3)}", parent:, color: "#000000")
    in_parent = create_transaction(account: @checking_account, category: parent, merchant: merchants(:netflix), tags: [ tags(:one) ])
    in_child = create_transaction(account: @checking_account, category: child, merchant: merchants(:amazon), tags: [ tags(:one), tags(:two) ])
    bare = create_transaction(account: @checking_account)

    assert_equal [ in_parent.entryable_id ], search_ids(category_ids: [ parent.id ])
    assert_equal [ in_child.entryable_id ], search_ids(merchant_ids: [ merchants(:amazon).id ])
    assert_equal [ in_parent, in_child ].map(&:entryable_id).sort, search_ids(tag_ids: [ tags(:one).id, tags(:two).id ])
    %i[category_ids merchant_ids tag_ids].each do |key|
      assert_empty search_ids(key => []), "#{key}: [] must match nothing"
      assert_equal [ in_parent, in_child, bare ].map(&:entryable_id).sort, search_ids(key => nil)
    end
  end

  # The API passes its account list into the web form's account_ids; the
  # API's reader never hands over [], so only Ruby callers see the difference.
  test "account_ids is the web form's list, where an empty list is no filter" do
    mine = create_transaction(account: @checking_account)

    assert_equal search_ids(account_ids: nil), search_ids(account_ids: [])
    assert_includes search_ids(account_ids: []), mine.entryable_id
  end

  test "account_id, category_id and merchant_id narrow their lists, so both must match" do
    other_account = accounts(:credit_card)
    mine = create_transaction(account: @checking_account, category: categories(:food_and_drink), merchant: merchants(:netflix))
    create_transaction(account: other_account, category: categories(:food_and_drink), merchant: merchants(:netflix))

    assert_equal [ mine.entryable_id ], search_ids(account_id: @checking_account.id, account_ids: [ @checking_account.id, other_account.id ])
    assert_empty search_ids(account_id: @checking_account.id, account_ids: [ other_account.id ])
    assert_equal [ mine.entryable_id ], search_ids(account_id: @checking_account.id.upcase), "UUIDs match in any case"
    assert_empty search_ids(category_id: categories(:food_and_drink).id, category_ids: [ SecureRandom.uuid ])
    assert_empty search_ids(merchant_id: merchants(:netflix).id, merchant_ids: [ SecureRandom.uuid ])
    assert_includes search_ids(merchant_id: merchants(:netflix).id, merchant_ids: [ merchants(:netflix).id ]), mine.entryable_id
  end

  test "min_amount and max_amount bound the signed amount, inclusively" do
    refund = create_transaction(account: @checking_account, amount: -50)
    small = create_transaction(account: @checking_account, amount: 10)
    large = create_transaction(account: @checking_account, amount: 100)

    assert_equal [ small, large ].map(&:entryable_id).sort, search_ids(min_amount: BigDecimal("10"))
    assert_equal [ refund, small ].map(&:entryable_id).sort, search_ids(max_amount: BigDecimal("10"))
    assert_equal [ small.entryable_id ], search_ids(min_amount: BigDecimal("-49.99"), max_amount: BigDecimal("10"))
  end

  test "nature splits rows by the sign of the amount, transfers included" do
    inflow = create_transaction(account: @checking_account, amount: -50)
    outflow = create_transaction(account: @checking_account, amount: 10)
    transfer_out = create_transaction(account: @checking_account, amount: 20, kind: "funds_movement")
    create_transaction(account: @checking_account, amount: 0)

    assert_equal [ inflow.entryable_id ], search_ids(nature: "inflow")
    assert_equal [ outflow, transfer_out ].map(&:entryable_id).sort, search_ids(nature: "outflow")
  end

  test "search_merchant_names also matches the merchant name, with one merchants join" do
    by_merchant = create_transaction(account: @checking_account, merchant: merchants(:netflix), name: "Monthly plan")
    create_transaction(account: @checking_account, merchant: merchants(:amazon), name: "Order")

    assert_empty search_ids(search: merchants(:netflix).name)
    by_name = Transaction::Search.new(@family, filters: { search: merchants(:netflix).name }, search_merchant_names: true)
    assert_equal [ by_merchant.entryable_id ], by_name.transactions_scope.pluck(:id)
    assert_not_equal Transaction::Search.new(@family, filters: { search: merchants(:netflix).name }).cache_key_base, by_name.cache_key_base

    search = Transaction::Search.new(@family, filters: { search: "plan", merchants: [ merchants(:netflix).name ] }, search_merchant_names: true)
    assert_equal 1, search.transactions_scope.to_sql.scan("JOIN merchants").size
    assert_equal [ by_merchant.entryable_id ], search.transactions_scope.pluck(:id)
  end

  test "budget keeps only the rows the budget drill-down counts" do
    budget = @family.budgets.create!(start_date: 7.months.ago.beginning_of_month.to_date,
      end_date: 7.months.ago.end_of_month.to_date, budgeted_spending: 1000, currency: "USD")
    budget.current_user = users(:family_admin)
    counted = create_transaction(account: @checking_account, amount: 30, date: budget.start_date + 3.days)
    create_transaction(account: @checking_account, amount: 30, date: budget.start_date - 1.day)
    create_transaction(account: @checking_account, amount: 500, date: budget.start_date + 3.days, kind: "funds_movement")

    search = Transaction::Search.new(@family, budget:)
    assert_equal [ counted.entryable_id ], search.transactions_scope.pluck(:id)
    assert_includes search.cache_key_base, budget.id
    assert_not_equal Transaction::Search.new(@family).cache_key_base, search.cache_key_base
  end

  test "cached budget totals follow each viewer's reporting accounts" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    account_shares(:depository_shared_with_member).update!(include_in_finances: false)
    budget = @family.budgets.create!(start_date: 7.months.ago.beginning_of_month.to_date,
      end_date: 7.months.ago.end_of_month.to_date, budgeted_spending: 1000, currency: "USD")
    category = categories(:food_and_drink)
    create_transaction(account: @checking_account, amount: 40, category:, date: budget.start_date + 3.days)

    totals_for = ->(user) do
      viewer_budget = Budget.find(budget.id).tap { |b| b.current_user = user }
      search = Transaction::Search.new(@family, filters: { categories: [ category.name ] },
        accessible_account_ids: [ @checking_account.id ], budget: viewer_budget)
      [ search.transactions_scope.count, search.totals ]
    end

    admin_count, admin_totals = totals_for.(users(:family_admin))
    member_count, member_totals = totals_for.(users(:family_member))

    assert_equal [ 1, Money.new(40, "USD") ], [ admin_count, admin_totals.expense_money ]
    assert_equal [ 0, 0, Money.new(0, "USD") ], [ member_count, member_totals.count, member_totals.expense_money ]
  end

  private
    def search_ids(filters = {})
      Transaction::Search.new(@family, filters:).transactions_scope.pluck(:id).sort
    end

    # Attaches a small PDF to the transaction.
    def attach_file(transaction, filename: "invoice.pdf")
      transaction.attachments.attach(io: StringIO.new("invoice"), filename: filename, content_type: "application/pdf")
    end
end
