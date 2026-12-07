require "test_helper"

class Api::V1::CashFlowsControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper
  setup do
    @user = users(:family_admin)
    @user.api_keys.active.destroy_all
    @auth = ApiKey.create!(user: @user, name: "Summary Read", scopes: [ "read" ],
      display_key: "test_ro_#{SecureRandom.hex(8)}", source: "mobile")
    Redis.new.del("api_rate_limit:#{@auth.id}")
  end

  test "requires authentication" do
    get "/api/v1/cash_flow"
    assert_response :unauthorized
  end

  test "supports read and read_write and defaults to family month" do
    @user.family.update!(timezone: "Pacific Time (US & Canada)")
    travel_to Time.utc(2024, 3, 1, 1) do
      %w[read read_write].each do |scope|
        @auth.update!(scopes: [ scope ])
        get "/api/v1/cash_flow", headers: api_headers(@auth)
        assert_response :success
        body = response.parsed_body
        assert_equal "2024-02-01", body["month"]
        assert_equal "2024-02-29", body["as_of"]
        assert_equal "America/Los_Angeles", body["time_zone"]
        assert_equal 29, body.dig("spending_comparison", "current").size
      end
    end
  end

  test "rejects invalid and future periods" do
    [ "2024-02-02", "2024-13-01", "not-a-date", "9999-01-01", "" ].each do |month|
      get "/api/v1/cash_flow", params: { month: month }, headers: api_headers(@auth)
      assert_response :unprocessable_entity
      assert_equal "invalid_month", response.parsed_body["error"]
    end
  end

  test "summary uses the authenticated user's finance account selection" do
    month = Date.new(2024, 2, 1)
    own = @user.family.accounts.create!(name: "Own", owner: @user, currency: "USD", balance: 0, accountable: Depository.new)
    other = @user.family.users.where.not(id: @user.id).first!
    excluded = @user.family.accounts.create!(name: "Read only share", owner: other, currency: "USD", balance: 0, accountable: Depository.new)
    excluded.account_shares.create!(user: @user, permission: "read_only", include_in_finances: false)
    create_transaction(account: own, amount: 12, date: month)
    create_transaction(account: excluded, amount: 900, date: month)
    get "/api/v1/cash_flow", params: { month: month.iso8601, include: "sankey" }, headers: api_headers(@auth)
    assert_response :success
    assert_equal "12.0", response.parsed_body.dig("sankey", "spending")
    assert_equal "12.0", response.parsed_body["spending"]
    assert_equal "12.0", response.parsed_body.dig("spending_comparison", "current_total")
  end

  test "refund-only category is not income in category or account sankey" do
    month = Date.new(2024, 2, 1)
    account = @user.family.accounts.create!(name: "Checking", currency: "USD", balance: 0, accountable: Depository.new)
    category = @user.family.categories.create!(name: "RefundOnly", color: "#123456")
    create_transaction(account: account, amount: -80, kind: "refund", category: category, date: month + 1.day)

    get "/api/v1/cash_flow", params: { month: month.iso8601, include: "sankey" }, headers: api_headers(@auth)
    assert_response :success
    body = response.parsed_body
    assert_equal 0, body["income"].to_d
    assert_equal 0, body.dig("sankey", "income").to_d, body.dig("sankey", "nodes").inspect

    get "/api/v1/cash_flow", params: { view: "sankey", group_by: "account", month: month.iso8601 }, headers: api_headers(@auth)
    assert_response :success
    assert_equal 0, response.parsed_body.dig("sankey", "income").to_d
  end

  test "graph is opt-in and date ranges do not calculate daily series" do
    get "/api/v1/cash_flow", headers: api_headers(@auth)
    assert_not response.parsed_body.key?("sankey")
    get "/api/v1/cash_flow", params: { include: "sankey" }, headers: api_headers(@auth)
    assert_response :success
    assert_equal "net_by_category", response.parsed_body.dig("sankey", "basis")
    IncomeStatement.any_instance.expects(:daily_expense_series).never
    get "/api/v1/cash_flow", params: { view: "sankey", start_date: "2000-01-01", end_date: "2024-02-29" }, headers: api_headers(@auth)
    assert_response :success
    assert_equal "2000-01-01", response.parsed_body.dig("period", "start_date")
    assert_not response.parsed_body.key?("spending_comparison")
  end

  test "rejects ambiguous or invalid graph ranges" do
    [ { start_date: "2024-01-01" }, { view: "sankey", start_date: "2024-01-01" },
      { view: "sankey", start_date: "2024-02-30", end_date: "2024-03-01" },
      { view: "sankey", start_date: "2024-02-01", end_date: "2024-01-01" },
      { view: "sankey", month: "2024-01-01", start_date: "2024-01-01", end_date: "2024-01-02" },
      { view: "invalid" }, { include: "invalid" } ].each do |query|
      get "/api/v1/cash_flow", params: query, headers: api_headers(@auth)
      assert_response :unprocessable_entity
    end
  end

  test "reads dates and modes with the API's shared readers" do
    get "/api/v1/cash_flow", params: { view: " sankey ", group_by: "account ", start_date: " 2024-01-01", end_date: "2024-01-31 " },
      headers: api_headers(@auth)
    assert_response :success
    assert_equal "2024-01-01", response.parsed_body.dig("period", "start_date")
    assert_equal "net_by_account", response.parsed_body.dig("sankey", "basis")

    get "/api/v1/cash_flow", params: { month: " 2024-01-01 " }, headers: api_headers(@auth)
    assert_response :success
    assert_equal "2024-01-01", response.parsed_body["month"]
  end

  test "the sankey view can be grouped by account" do
    get "/api/v1/cash_flow", params: { view: "sankey", group_by: "account" }, headers: api_headers(@auth)
    assert_response :success
    assert_equal "net_by_account", response.parsed_body.dig("sankey", "basis")

    [ { view: "sankey", group_by: "merchant" }, { group_by: "account" }, { include: "sankey", group_by: "account" } ].each do |query|
      get "/api/v1/cash_flow", params: query, headers: api_headers(@auth)
      assert_response :unprocessable_entity
      assert_equal "invalid_group_by", response.parsed_body["error"]
    end
  end

  test "group_by without the sankey view is refused before its value is read" do
    [ { group_by: "merchant" }, { group_by: "account" }, { group_by: "" }, { group_by: " " }, { include: "sankey", group_by: "merchant" } ].each do |query|
      get "/api/v1/cash_flow", params: query, headers: api_headers(@auth)
      assert_response :unprocessable_entity
      assert_equal "group_by requires view=sankey", response.parsed_body["message"], query.inspect
    end

    get "/api/v1/cash_flow", params: { view: "sankey", group_by: "merchant" }, headers: api_headers(@auth)
    assert_response :unprocessable_entity
    assert_equal "group_by must be category or account", response.parsed_body["message"]
  end

  test "include with view is refused before either value is read" do
    conflicting = [ {}, { month: "2024-01-01" }, { start_date: "2024-01-01", end_date: "2024-01-02" } ]
      .map { |period| period.merge(include: "sankey", view: "sankey") }
    conflicting += [ { include: "graph", view: "sankey" }, { include: "sankey", view: "graph" }, { include: "", view: "" } ]

    conflicting.each do |query|
      get "/api/v1/cash_flow", params: query, headers: api_headers(@auth)
      assert_response :unprocessable_entity
      assert_equal "invalid_view", response.parsed_body["error"]
      assert_equal "include and view cannot be combined", response.parsed_body["message"], query.inspect
    end
  end

  test "a browser session cannot authenticate the API" do
    sign_in @user
    get "/api/v1/cash_flow", params: { view: "sankey" }
    assert_response :unauthorized
    get "/api/v1/cash_flow", headers: { "X-Api-Key" => "invalid" }
    assert_response :unauthorized
  end

  test "API credentials keep their own identity during browser impersonation" do
    users(:family_member).family.update!(currency: "JPY")
    @auth.update!(user: users(:empty))
    sign_in users(:sure_support_staff)
    post join_impersonation_sessions_path, params: { impersonation_session_id: impersonation_sessions(:in_progress).id }
    get "/api/v1/cash_flow", params: { view: "sankey" }, headers: api_headers(@auth)
    assert_response :success
    assert_equal users(:empty).family.currency, response.parsed_body["currency"]
  end

  private
    def api_headers(auth)
      { "X-Api-Key" => auth.display_key }
    end
end
