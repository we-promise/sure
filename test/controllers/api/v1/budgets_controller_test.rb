# frozen_string_literal: true

require "test_helper"

class Api::V1::BudgetsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @family = @user.family
    @user.api_keys.active.destroy_all

    @api_key = ApiKey.create!(
      user: @user,
      name: "Test Read Key",
      scopes: [ "read" ],
      source: "web",
      display_key: "test_read_#{SecureRandom.hex(8)}"
    )

    @budget = @family.budgets.create!(
      start_date: 3.months.ago.beginning_of_month.to_date,
      end_date: 3.months.ago.end_of_month.to_date,
      budgeted_spending: 3000,
      expected_income: 5000,
      currency: "USD"
    )

    category = categories(:food_and_drink)
    @budget_category = @budget.budget_categories.create!(
      category: category,
      budgeted_spending: 500,
      currency: "USD"
    )

    other_family = families(:empty)
    @other_budget = other_family.budgets.create!(
      start_date: 4.months.ago.beginning_of_month.to_date,
      end_date: 4.months.ago.end_of_month.to_date,
      budgeted_spending: 1000,
      expected_income: 2000,
      currency: "USD"
    )
  end

  test "lists budgets scoped to the current family" do
    get api_v1_budgets_url, headers: api_headers(@api_key)

    assert_response :success
    response_data = JSON.parse(response.body)
    assert response_data.key?("budgets")
    assert response_data.key?("pagination")
    assert_includes response_data["budgets"].map { |budget| budget["id"] }, @budget.id
    assert_not_includes response_data["budgets"].map { |budget| budget["id"] }, @other_budget.id

    budget_response = response_data["budgets"].find { |budget| budget["id"] == @budget.id }
    %w[
      actual_spending
      actual_spending_cents
      actual_income
      actual_income_cents
      available_to_spend
      available_to_spend_cents
      available_to_allocate
      available_to_allocate_cents
      uncategorized
    ].each do |derived_field|
      assert_not budget_response.key?(derived_field), "Expected budget index to omit #{derived_field}"
    end
  end

  test "uncategorized line retains the budget currency after the family changes currency" do
    @family.update!(currency: "EUR")
    get api_v1_budget_url(@budget.id), headers: api_headers(@api_key)
    assert_response :success
    data = JSON.parse(response.body)
    assert_equal "USD", data.dig("uncategorized", "currency")
    assert_equal data["available_to_allocate_cents"], data.dig("uncategorized", "budgeted_spending_cents")
  end

  test "historical budget actuals retain their currency with nonzero spending after a family currency change" do
    date = @budget.start_date + 3.days
    Entry.create!(account: accounts(:depository), entryable: Transaction.new,
      name: "Historical uncategorized expense", date:, amount: 100, currency: "USD")
    Entry.create!(account: accounts(:depository), entryable: Transaction.new(category: @budget_category.category),
      name: "Historical category expense", date:, amount: 100, currency: "USD")
    ExchangeRate.upsert_all([ { from_currency: "USD", to_currency: "EUR", date:, rate: BigDecimal("0.8") } ],
      unique_by: %i[from_currency to_currency date])
    @family.update!(currency: "EUR")

    # Warm the family-currency cache first: budget snapshots must not reuse its EUR totals.
    assert_equal BigDecimal("160"), @family.income_statement.expense_totals(period: @budget.period).total
    get api_v1_budget_url(@budget.id), headers: api_headers(@api_key)
    assert_response :success
    data = JSON.parse(response.body)
    assert_equal 20_000, data["actual_spending_cents"]
    assert_equal "USD", data.dig("uncategorized", "currency")
    assert_equal 10_000, data.dig("uncategorized", "actual_spending_cents")
    assert_equal 240_000, data.dig("uncategorized", "available_to_spend_cents")

    get api_v1_budget_categories_url, params: { budget_id: @budget.id, per_page: 100 }, headers: api_headers(@api_key)
    assert_response :success
    line = JSON.parse(response.body)["budget_categories"].find { |item| item["id"] == @budget_category.id }
    assert_equal "USD", line["currency"]
    assert_equal 10_000, line["actual_spending_cents"]
    assert_equal 40_000, line["available_to_spend_cents"]
  end

  test "shows a budget" do
    get api_v1_budget_url(@budget.id), headers: api_headers(@api_key)

    assert_response :success
    response_data = JSON.parse(response.body)
    assert_equal @budget.id, response_data["id"]
    assert_equal @budget.start_date.to_s, response_data["start_date"]
    assert_equal "USD", response_data["currency"]
    assert_equal true, response_data["initialized"]
    assert_kind_of Integer, response_data["budgeted_spending_cents"]
    assert_kind_of Integer, response_data["actual_spending_cents"]
    assert_kind_of Integer, response_data["actual_income_cents"]
    assert_kind_of Integer, response_data["available_to_spend_cents"]
    assert_kind_of Integer, response_data["available_to_allocate_cents"]
  end

  test "show includes the uncategorized line the web budget page synthesizes" do
    Entry.create!(
      account: accounts(:depository),
      entryable: Transaction.create!(category: nil),
      date: @budget.start_date + 10.days,
      name: "Uncategorized API spending",
      amount: 75,
      currency: "USD"
    )

    get api_v1_budget_url(@budget.id), headers: api_headers(@api_key)

    assert_response :success
    uncategorized = JSON.parse(response.body)["uncategorized"]
    assert_equal BudgetCategory.uncategorized.id, uncategorized["id"]
    assert_equal "USD", uncategorized["currency"]
    # Budgeted with what is left after allocating to categories: 3,000 - 500.
    assert_equal 250_000, uncategorized["budgeted_spending_cents"]
    assert_equal 7_500, uncategorized["actual_spending_cents"]
    assert_equal 242_500, uncategorized["available_to_spend_cents"]
    assert_equal I18n.t(Category::UNCATEGORIZED_NAME_KEY), uncategorized.dig("category", "name")
    assert_equal Category::UNCATEGORIZED_COLOR, uncategorized.dig("category", "color")
    assert_equal "circle-dashed", uncategorized.dig("category", "lucide_icon")
  end

  test "show budgets nothing to the uncategorized line of an uninitialized budget" do
    @budget.update!(budgeted_spending: nil)
    Entry.create!(
      account: accounts(:depository),
      entryable: Transaction.create!(category: nil),
      date: @budget.start_date + 10.days,
      name: "Uncategorized API spending",
      amount: 40,
      currency: "USD"
    )

    get api_v1_budget_url(@budget.id), headers: api_headers(@api_key)

    assert_response :success
    uncategorized = JSON.parse(response.body)["uncategorized"]
    assert_equal false, JSON.parse(response.body)["initialized"]
    assert_equal 0, uncategorized["budgeted_spending_cents"]
    assert_equal 4_000, uncategorized["actual_spending_cents"]
    assert_equal(-4_000, uncategorized["available_to_spend_cents"])
  end

  test "returns not found for another family's budget" do
    get api_v1_budget_url(@other_budget.id), headers: api_headers(@api_key)

    assert_response :not_found
    response_data = JSON.parse(response.body)
    assert_equal "record_not_found", response_data["error"]
  end

  test "returns not found for malformed budget id" do
    get api_v1_budget_url("not-a-uuid"), headers: api_headers(@api_key)

    assert_response :not_found
    response_data = JSON.parse(response.body)
    assert_equal "record_not_found", response_data["error"]
  end

  test "filters budgets by date range" do
    get api_v1_budgets_url,
        params: { start_date: @budget.start_date.to_s, end_date: @budget.end_date.to_s },
        headers: api_headers(@api_key)

    assert_response :success
    response_data = JSON.parse(response.body)
    assert_includes response_data["budgets"].map { |budget| budget["id"] }, @budget.id
  end

  test "date filters bound budgets.start_date from below and budgets.end_date from above" do
    later = @family.budgets.create!(
      start_date: 2.months.ago.beginning_of_month.to_date,
      end_date: 2.months.ago.end_of_month.to_date,
      currency: "USD"
    )

    get api_v1_budgets_url, params: { start_date: later.start_date.to_s }, headers: api_headers(@api_key)
    ids = JSON.parse(response.body)["budgets"].map { |budget| budget["id"] }
    assert_includes ids, later.id
    assert_not_includes ids, @budget.id

    get api_v1_budgets_url, params: { end_date: @budget.end_date.to_s }, headers: api_headers(@api_key)
    ids = JSON.parse(response.body)["budgets"].map { |budget| budget["id"] }
    assert_includes ids, @budget.id
    assert_not_includes ids, later.id
  end

  test "date filters never reach another family's budgets" do
    get api_v1_budgets_url,
        params: { start_date: @other_budget.start_date.to_s, end_date: @other_budget.end_date.to_s },
        headers: api_headers(@api_key)

    assert_response :success
    assert_not_includes JSON.parse(response.body)["budgets"].map { |budget| budget["id"] }, @other_budget.id
  end

  # The accepted formats are pinned in BaseControllerTest.
  test "reads the date filters with the date reader" do
    %i[start_date end_date].each do |key|
      get api_v1_budgets_url, params: { key => "not-a-date" }, headers: api_headers(@api_key)

      assert_response :unprocessable_entity
      assert_equal "#{key} must be a date in YYYY-MM-DD format", JSON.parse(response.body)["message"]
    end
  end

  test "excludes another family member's personal budget" do
    @family.update!(personal_budgets: true)

    other_member_budget = @family.budgets.create!(
      user: users(:family_member),
      start_date: 5.months.ago.beginning_of_month.to_date,
      end_date: 5.months.ago.end_of_month.to_date,
      budgeted_spending: 800,
      currency: "USD"
    )

    get api_v1_budgets_url, headers: api_headers(@api_key)
    assert_response :success
    response_data = JSON.parse(response.body)
    assert_not_includes response_data["budgets"].map { |budget| budget["id"] }, other_member_budget.id

    get api_v1_budget_url(other_member_budget.id), headers: api_headers(@api_key)
    assert_response :not_found
  end

  test "includes another family member's personal budget once they share it" do
    @family.update!(personal_budgets: true)

    other_member_budget = @family.budgets.create!(
      user: users(:family_member),
      start_date: 5.months.ago.beginning_of_month.to_date,
      end_date: 5.months.ago.end_of_month.to_date,
      budgeted_spending: 800,
      currency: "USD"
    )
    BudgetShare.create!(owner: users(:family_member), viewer: @user, permission: "read_only")

    get api_v1_budgets_url, headers: api_headers(@api_key)
    assert_response :success
    response_data = JSON.parse(response.body)
    assert_includes response_data["budgets"].map { |budget| budget["id"] }, other_member_budget.id

    get api_v1_budget_url(other_member_budget.id), headers: api_headers(@api_key)
    assert_response :success
  end

  test "tells the household budget from personal budgets of the same month" do
    @family.update!(personal_budgets: true)
    member = users(:family_member)
    BudgetShare.create!(owner: member, viewer: @user, permission: "read_only")
    month = { start_date: @budget.start_date, end_date: @budget.end_date, currency: "USD" }
    own_budget = @family.budgets.create!(user: @user, **month)
    shared_budget = @family.budgets.create!(user: member, **month)

    get api_v1_budgets_url,
        params: { start_date: @budget.start_date.to_s, end_date: @budget.end_date.to_s },
        headers: api_headers(@api_key)
    assert_response :success

    owners = JSON.parse(response.body)["budgets"].to_h { |budget| [ budget["id"], budget["owner"] ] }
    assert_equal 3, owners.size
    assert_nil owners.fetch(@budget.id)
    assert_equal({ "id" => @user.id, "name" => @user.display_name }, owners.fetch(own_budget.id))
    assert_equal({ "id" => member.id, "name" => member.display_name }, owners.fetch(shared_budget.id))

    get api_v1_budget_url(shared_budget.id), headers: api_headers(@api_key)
    assert_response :success
    assert_equal({ "id" => member.id, "name" => member.display_name }, JSON.parse(response.body)["owner"])

    get api_v1_budget_url(@budget.id), headers: api_headers(@api_key)
    assert_response :success
    response_data = JSON.parse(response.body)
    assert response_data.key?("owner")
    assert_nil response_data["owner"]
  end

  test "requires authentication" do
    get api_v1_budgets_url

    assert_response :unauthorized
  end

  test "requires read scope" do
    api_key_without_read = ApiKey.new(
      user: @user,
      name: "No Read Key",
      scopes: [],
      source: "mobile",
      display_key: "no_read_#{SecureRandom.hex(8)}"
    )
    api_key_without_read.save!(validate: false)

    get api_v1_budgets_url, headers: api_headers(api_key_without_read)

    assert_response :forbidden
  ensure
    api_key_without_read&.destroy
  end
end
