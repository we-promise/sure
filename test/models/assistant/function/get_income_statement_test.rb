require "test_helper"

class Assistant::Function::GetIncomeStatementTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @family = @user.family
    @fn = Assistant::Function::GetIncomeStatement.new(@user)
    @params = {
      "start_date" => 1.year.ago.to_date.to_s,
      "end_date" => Date.current.to_s
    }
  end

  test "has correct name" do
    assert_equal "get_income_statement", @fn.name
  end

  test "is not in strict mode" do
    refute @fn.to_definition[:strict]
  end

  test "happy path shape is unchanged" do
    result = @fn.call(@params)

    assert result[:income][:total].present?
    assert result[:expense][:total].present?
    assert result[:income].key?(:by_category)
    assert result[:insights][:net_income].present?
    assert_not result.key?(:monthly_series)
    assert_not result.key?(:previous_period)
  end

  test "only categories with subcategories list any" do
    %i[en de].each do |locale|
      result = I18n.with_locale(locale) { @fn.call(@params) }

      %i[income expense].each do |classification|
        subcategories = result[classification][:by_category].to_h do |category|
          [ category[:name], category[:subcategory_totals].pluck(:name) ]
        end

        assert_equal [ "Restaurants" ], subcategories["Food & Drink"]
        assert_empty subcategories.fetch(I18n.t("models.category.uncategorized", locale: locale))
        assert_empty subcategories.fetch(I18n.t("models.category.other_investments", locale: locale))
      end
    end
  end

  # #5828: the monthly insights used to be family-wide, whatever the dates.
  test "insights cover only the requested period" do
    account = accounts(:depository)
    create_transaction(account: account, amount: 300, date: Date.new(2021, 1, 10))
    create_transaction(account: account, amount: 100, date: Date.new(2021, 2, 10))
    create_transaction(account: account, amount: 150, date: Date.new(2021, 3, 5))
    create_transaction(account: account, amount: 50, date: Date.new(2021, 3, 20))
    create_transaction(account: account, amount: -1000, date: Date.new(2021, 3, 25))
    create_transaction(account: account, amount: 5000, date: Date.new(2021, 6, 10))
    create_transaction(account: account, amount: -9000, date: Date.new(2021, 6, 25))

    insights = @fn.call("start_date" => "2021-01-01", "end_date" => "2021-03-31")[:insights]

    assert_equal format_money(200), insights[:median_monthly_expenses]
    assert_equal format_money(200), insights[:avg_monthly_expenses]
    assert_equal format_money(1000), insights[:median_monthly_income]
  end

  test "insights count a month whose only expense is zero" do
    account = accounts(:depository)
    create_transaction(account: account, amount: 0, date: Date.new(2021, 1, 10))
    create_transaction(account: account, amount: 100, date: Date.new(2021, 2, 10))

    insights = @fn.call("start_date" => "2021-01-01", "end_date" => "2021-02-28")[:insights]

    assert_equal format_money(50), insights[:median_monthly_expenses]
    assert_equal format_money(50), insights[:avg_monthly_expenses]
  end

  test "insights leave out a month with no expense that converts to the family currency" do
    account = accounts(:depository)
    create_transaction(account: account, amount: 100, currency: "EUR", date: Date.new(2021, 1, 10))
    create_transaction(account: account, amount: 100, date: Date.new(2021, 2, 10))

    insights = @fn.call("start_date" => "2021-01-01", "end_date" => "2021-02-28")[:insights]

    assert_equal format_money(100), insights[:median_monthly_expenses]
    assert_equal format_money(100), insights[:avg_monthly_expenses]
  end

  test "insights are zero for a period without transactions" do
    insights = @fn.call("start_date" => "2001-01-01", "end_date" => "2001-12-31")[:insights]

    assert_equal format_money(0), insights[:median_monthly_income]
    assert_equal format_money(0), insights[:median_monthly_expenses]
    assert_equal format_money(0), insights[:avg_monthly_expenses]
  end

  test "group_by month returns one bucket per calendar month" do
    result = @fn.call(@params.merge(
      "start_date" => "2025-01-15",
      "end_date" => "2025-03-10",
      "group_by" => "month"
    ))

    series = result[:monthly_series]

    assert_equal 3, series.size
    assert_equal Date.parse("2025-01-15"), series.first[:start_date]
    assert_equal Date.parse("2025-01-31"), series.first[:end_date]
    assert_equal Date.parse("2025-03-10"), series.last[:end_date]
    series.each do |bucket|
      assert bucket[:income].present?
      assert bucket[:expenses].present?
      assert bucket[:net].present?
    end
  end

  test "group_by month breaks each bucket's expenses down by top-level category" do
    account = accounts(:depository)
    account.entries.create!(
      name: "January dinner", date: Date.parse("2019-01-20"), amount: 40, currency: "USD",
      entryable: Transaction.new(category: categories(:food_and_drink))
    )
    account.entries.create!(
      name: "February restaurant", date: Date.parse("2019-02-10"), amount: 25, currency: "USD",
      entryable: Transaction.new(category: categories(:subcategory))
    )

    result = @fn.call(@params.merge(
      "start_date" => "2019-01-01",
      "end_date" => "2019-02-28",
      "group_by" => "month"
    ))

    january, february = result[:monthly_series]

    assert_equal [ { name: "Food & Drink", total: "$40.00", subcategory_totals: [] } ], january[:expenses_by_category]
    # A subcategory rolls up into its parent and is also listed under it, like the period-wide by_category
    assert_equal [
      { name: "Food & Drink", total: "$25.00", subcategory_totals: [ { name: "Restaurants", total: "$25.00" } ] }
    ], february[:expenses_by_category]
  end

  test "group_by month keeps categories whose parent is missing as top-level" do
    orphan = @family.categories.create!(name: "Orphaned Category")
    orphan.update_column(:parent_id, SecureRandom.uuid)
    accounts(:depository).entries.create!(
      name: "Orphan spend", date: Date.parse("2019-01-20"), amount: 30, currency: "USD",
      entryable: Transaction.new(category: orphan.reload)
    )

    result = @fn.call(@params.merge(
      "start_date" => "2019-01-01",
      "end_date" => "2019-01-31",
      "group_by" => "month"
    ))

    assert_equal [ { name: "Orphaned Category", total: "$30.00", subcategory_totals: [] } ],
      result[:monthly_series].first[:expenses_by_category]
  end

  test "a month's categories leave out a currency without a rate, as its expenses do" do
    account = accounts(:depository)
    create_transaction(account: account, name: "Dinner", date: Date.new(2019, 1, 20), amount: 40, category: categories(:food_and_drink))
    create_transaction(account: account, name: "Seoul dinner", date: Date.new(2019, 1, 21), amount: 90_000, currency: "KRW", category: categories(:food_and_drink))
    create_transaction(account: account, name: "Seoul rent", date: Date.new(2019, 1, 22), amount: 900_000, currency: "KRW", category: categories(:income))

    result = @fn.call("start_date" => "2019-01-01", "end_date" => "2019-01-31", "group_by" => "month")
    january = result[:monthly_series].sole

    assert_equal "$40.00", january[:expenses]
    assert_equal [ { name: "Food & Drink", total: "$40.00", subcategory_totals: [] } ], january[:expenses_by_category]
    assert_equal [ "KRW" ], result.dig(:missing_exchange_rates, :currencies)
  end

  test "description says each month lists subcategory totals" do
    assert_includes Assistant::Function::GetIncomeStatement.description, "subcategory_totals"
  end

  test "group_by month leaves zero-spend categories out of a bucket" do
    result = @fn.call(@params.merge(
      "start_date" => "2019-01-01",
      "end_date" => "2019-01-31",
      "group_by" => "month"
    ))

    assert_equal [], result[:monthly_series].first[:expenses_by_category]
  end

  test "group_by month with account_ids keeps buckets to totals only" do
    account = @family.accounts.visible.first

    result = @fn.call(@params.merge("account_ids" => [ account.id ], "group_by" => "month"))

    result[:monthly_series].each do |bucket|
      assert_not bucket.key?(:expenses_by_category)
    end
  end

  test "description says what the monthly series holds" do
    assert_includes Assistant::Function::GetIncomeStatement.description, "expenses_by_category"
  end

  test "group_by month caps the bucket count" do
    result = @fn.call(
      "start_date" => "2020-01-01",
      "end_date" => "2025-12-31",
      "group_by" => "month"
    )

    assert_equal "too_many_periods", result[:error]
  end

  test "compare_previous_period returns an equal-length prior window with deltas" do
    result = @fn.call(@params.merge(
      "start_date" => "2025-06-01",
      "end_date" => "2025-06-30",
      "compare_previous_period" => true
    ))

    previous = result[:previous_period]

    assert_equal Date.parse("2025-05-02"), previous[:start_date]
    assert_equal Date.parse("2025-05-31"), previous[:end_date]
    assert previous[:income_change].key?(:amount)
    assert previous[:expenses_change].key?(:percent)
  end

  test "account_ids scopes totals and omits the category breakdown" do
    account = @family.accounts.visible.first

    result = @fn.call(@params.merge("account_ids" => [ account.id ]))

    assert_nil result[:income][:by_category]
    assert result[:breakdown_omitted_reason].present?
    assert result[:net].present?
  end

  test "account_ids results report the selected accounts' invested total when investing is not spending" do
    @family.update!(investment_contributions_as_spending: false)
    account = @family.accounts.visible.first
    other = @family.accounts.visible.where.not(id: account.id).first
    account.entries.create!(date: Date.current, amount: 250, currency: @family.currency, name: "To ISA",
                            entryable: Transaction.new(kind: "investment_contribution"))
    other.entries.create!(date: Date.current, amount: 900, currency: @family.currency, name: "To SIPP",
                          entryable: Transaction.new(kind: "investment_contribution"))

    result = @fn.call(@params.merge("account_ids" => [ account.id ]))

    assert_equal @fn.send(:format_money, 250), result.dig(:invested, :total)
  end

  test "account_ids results omit invested while investing counts as spending" do
    result = @fn.call(@params.merge("account_ids" => [ @family.accounts.visible.first.id ]))

    assert_not result.key?(:invested)
  end

  test "unknown account ids return a soft failure naming them" do
    bogus = SecureRandom.uuid

    result = @fn.call(@params.merge("account_ids" => [ bogus ]))

    assert_equal "unknown_account_ids", result[:error]
    assert_equal [ bogus ], result[:unknown_ids]
  end

  test "inaccessible account ids are treated as unknown" do
    result = Assistant::Function::GetIncomeStatement.new(users(:family_member)).call(
      @params.merge("account_ids" => [ accounts(:investment).id ])
    )

    assert_equal "unknown_account_ids", result[:error]
  end

  test "accounts excluded from reports are rejected instead of returning silent zeros" do
    excluded = @family.accounts.visible.first
    excluded.update!(exclude_from_reports: true)

    result = @fn.call(@params.merge("account_ids" => [ excluded.id ]))

    assert_equal "unknown_account_ids", result[:error]
    assert_includes result[:unknown_ids], excluded.id
  end

  test "invalid dates return an invalid_date error" do
    result = @fn.call("start_date" => "bogus", "end_date" => "2024-01-01")

    assert_equal "invalid_date", result[:error]
  end

  # The assistant and MCP paths run without a session, so Current.user is nil
  # and an unscoped IncomeStatement reports family-wide totals. Every read in
  # this tool must resolve through the user-scoped statement, or the numbers it
  # reports disagree with the account ids it validates against.
  test "totals stay scoped to the requesting user when there is no session" do
    Current.session = nil
    other = users(:family_member)

    foreign = Account.create!(
      family: @family,
      name: "Another members checking",
      currency: "USD",
      balance: 0,
      owner: other,
      accountable: Depository.new
    )
    foreign.entries.create!(
      name: "Spend outside this users finances",
      date: Date.current,
      amount: 1234.56,
      currency: "USD",
      entryable: Transaction.new(category: categories(:food_and_drink))
    )
    @family.reload

    assert_not_includes @user.finance_accounts.pluck(:id), foreign.id,
      "precondition: the foreign account must sit outside the requesting users finances"

    period = Period.custom(
      start_date: Date.parse(@params["start_date"]),
      end_date: Date.parse(@params["end_date"])
    )
    scoped = @family.income_statement(user: @user).expense_totals(period: period).total
    unscoped = @family.income_statement(user: nil).expense_totals(period: period).total

    assert_operator unscoped, :>, scoped,
      "precondition: the unscoped statement must actually differ, or this test proves nothing"

    result = @fn.call(@params)

    assert_equal scoped.to_f.round(2),
      result[:expense][:total].gsub(/[^\d.-]/, "").to_f.round(2)
  end

  test "eligible account validation and reported totals agree on scope" do
    Current.session = nil
    other = users(:family_member)

    foreign = Account.create!(
      family: @family,
      name: "Another members savings",
      currency: "USD",
      balance: 0,
      owner: other,
      accountable: Depository.new
    )

    # Rejected as ineligible, so its money must not reach the totals either.
    result = @fn.call(@params.merge("account_ids" => [ foreign.id ]))

    assert_equal "unknown_account_ids", result[:error]
    assert_includes result[:unknown_ids], foreign.id
  end

  private

    def format_money(amount)
      Money.new(amount, @family.currency).format
    end
end
