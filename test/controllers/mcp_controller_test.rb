require "test_helper"
require Rails.root.join("db/migrate/20261209100000_remove_legacy_mobile_oauth_applications")

class McpControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper

  MCP_PROTOCOL_VERSION = "2025-06-18"

  setup do
    started_at = Time.current.utc.change(usec: 0)
    Setting.create!(var: "mcp_legacy_scope_transition", value: true, created_at: started_at)
    @deadline = started_at + 90.days
    @user = users(:family_admin)
    @token = "test-mcp-token-#{SecureRandom.hex(8)}"
    MobileDevice.instance_variable_set(:@shared_oauth_application, nil)
  end

  # -- Authentication --

  test "returns 401 without authorization header" do
    post "/mcp", params: jsonrpc_request("initialize").to_json,
         headers: { "Content-Type" => "application/json" }

    assert_response :unauthorized
    assert_equal "unauthorized", JSON.parse(response.body)["error"]
    assert response.headers["WWW-Authenticate"].present?, "Must include WWW-Authenticate header"
    assert_includes response.headers["WWW-Authenticate"], "oauth-protected-resource/mcp"
    # RFC 6750 §3 scope hint, per the MCP authorization spec's Scope Selection
    # Strategy: tells a client the least-privilege scope to request first.
    assert_includes response.headers["WWW-Authenticate"], 'scope="mcp:read"'
  end

  test "returns 401 with wrong token" do
    post "/mcp", params: jsonrpc_request("initialize").to_json,
         headers: mcp_headers("wrong-token")

    assert_response :unauthorized
    assert response.headers["WWW-Authenticate"].present?
  end

  test "authenticates via legacy Doorkeeper bearer token before the deadline" do
    travel_to @deadline - 1.second do
      app = Doorkeeper::Application.create!(
        name: "Test MCP Client #{SecureRandom.hex(4)}",
        redirect_uri: "https://claude.ai/callback",
        confidential: false
      )
      token = Doorkeeper::AccessToken.create!( # pipelock:ignore
        application: app,
        resource_owner_id: @user.id,
        scopes: "read_write",
        expires_in: 1.year
      )

      post "/mcp", params: jsonrpc_request("initialize").to_json,
           headers: mcp_headers(token.token)

      assert_response :ok
      result = JSON.parse(response.body)["result"]
      assert_mcp_initialize_response(result)
    end
  end

  test "authenticates a token issued to a dynamically registered MCP client (default read scope)" do
    app = register_mcp_client
    token = authorize_mcp_client(app, expected_scope: "mcp:read")

    post "/mcp", params: jsonrpc_request("initialize").to_json,
         headers: mcp_headers(token)

    assert_response :ok
    assert_mcp_initialize_response(JSON.parse(response.body)["result"])
  end

  test "neither OAuth MCP scope grants REST API access" do
    %w[mcp:read mcp:read_write].each do |scope|
      app = register_mcp_client(scope: scope)
      token = authorize_mcp_client(app, expected_scope: scope)

      get "/api/v1/accounts", headers: { "Authorization" => "Bearer #{token}" }

      assert_response :unauthorized
    end
  end

  test "an existing MCP writer can reauthorize with the narrower scope from the challenge and refresh it" do
    app = Doorkeeper::Application.create!(
      name: "Existing MCP Client",
      redirect_uri: "https://claude.ai/callback",
      confidential: false,
      scopes: "mcp:read_write"
    )

    post "/mcp", params: jsonrpc_request("initialize").to_json,
         headers: { "Content-Type" => "application/json" }
    assert_response :unauthorized
    advertised_scope = response.headers.fetch("WWW-Authenticate")[/scope="([^"]+)"/, 1]
    token = authorize_mcp_client(app, expected_scope: "mcp:read", scope: advertised_scope)
    refresh_token = response.parsed_body.fetch("refresh_token")

    post "/mcp", params: jsonrpc_request("tools/list").to_json, headers: mcp_headers(token)
    assert_response :ok
    assert_not_includes response.parsed_body.dig("result", "tools").pluck("name"), "update_transaction"
    assert_equal "mcp:read_write", app.reload.scopes.to_s

    post "/oauth/token", params: { grant_type: "refresh_token", client_id: app.uid, refresh_token: refresh_token }
    assert_response :ok
    assert_equal "mcp:read", response.parsed_body.fetch("scope")
  end

  test "a mixed scope registration defaults to read and only grants write on an explicit authorization" do
    app = register_mcp_client(scope: "mcp:read mcp:read_write")
    authorize_mcp_client(app, expected_scope: "mcp:read")
    token = authorize_mcp_client(app, expected_scope: "mcp:read_write", scope: "mcp:read_write")

    post "/mcp", params: jsonrpc_request("tools/list").to_json, headers: mcp_headers(token)
    assert_response :ok
    assert_includes response.parsed_body.dig("result", "tools").pluck("name"), "update_transaction"
  end

  test "malformed registration scope cannot grant write even when authorization omits scope" do
    app = register_mcp_client(scope: { "mcp:read_write" => false })
    assert_equal "mcp:read", app.scopes.to_s
    authorize_mcp_client(app, expected_scope: "mcp:read")
  end

  test "an unchanged API registration can reauthorize but cannot regain MCP access at the cutoff" do
    app = Doorkeeper::Application.create!(
      name: "Public API client", redirect_uri: "https://example.com/callback",
      confidential: false, scopes: "read_write"
    )
    travel_to @deadline do
      token = authorize_mcp_client(app, expected_scope: "read_write")
      post "/mcp", params: jsonrpc_request("initialize").to_json, headers: mcp_headers(token)
      assert_response :forbidden
      assert_equal "insufficient_scope", response.parsed_body["error"]
    end
  end

  test "a legacy connector can re-register and authorize at the cutoff" do
    travel_to @deadline do
      app = register_mcp_client
      token = authorize_mcp_client(app, expected_scope: "mcp:read")

      post "/mcp", params: jsonrpc_request("initialize").to_json,
           headers: mcp_headers(token)

      assert_response :ok
      assert_mcp_initialize_response(JSON.parse(response.body)["result"])

      delete "/api/v1/users/me", headers: { "Authorization" => "Bearer #{token}" }

      assert_response :unauthorized
    end
  end

  test "unchanged public clients can refresh legacy tokens during the deprecation window" do
    travel_to @deadline - 1.day do
      app = Doorkeeper::Application.create!(
        name: "Legacy MCP Client",
        redirect_uri: "https://claude.ai/callback",
        confidential: false,
        scopes: "read_write"
      )
      token = Doorkeeper::AccessToken.create!( # pipelock:ignore
        application: app,
        resource_owner_id: @user.id,
        scopes: "read_write",
        expires_in: 1.year,
        use_refresh_token: true
      )

      post "/oauth/token", params: {
        grant_type: "refresh_token",
        client_id: app.uid,
        refresh_token: token.plaintext_refresh_token
      }

      assert_response :ok
      token_response = JSON.parse(response.body)
      assert_equal "read_write", token_response["scope"]

      post "/mcp", params: jsonrpc_request("initialize").to_json,
           headers: mcp_headers(token_response.fetch("access_token"))

      assert_response :ok
      assert_mcp_initialize_response(JSON.parse(response.body)["result"])
    end
  end

  test "rejects legacy tokens at and after the deadline with insufficient_scope" do
    app = Doorkeeper::Application.create!(
      name: "Legacy MCP Client",
      redirect_uri: "https://claude.ai/callback",
      confidential: false,
      scopes: "mcp:read_write"
    )

    [ @deadline, @deadline + 1.second ].each do |time|
      travel_to time do
        token = Doorkeeper::AccessToken.create!( # pipelock:ignore
          application: app,
          resource_owner_id: @user.id,
          scopes: "read_write",
          expires_in: 1.year
        )

        post "/mcp", params: jsonrpc_request("initialize").to_json,
             headers: mcp_headers(token.plaintext_token)

        assert_response :forbidden
        assert_equal "insufficient_scope", JSON.parse(response.body)["error"]
        assert_includes response.headers["WWW-Authenticate"], 'scope="mcp:read"'
      end
    end
  end

  test "tokens containing the MCP scope remain valid after the legacy scope deadline" do
    app = register_mcp_client

    travel_to @deadline + 1.day do
      [ "mcp:read_write", "mcp:read_write read_write" ].each do |scope|
        token = Doorkeeper::AccessToken.create!( # pipelock:ignore
          application: app,
          resource_owner_id: @user.id,
          scopes: scope,
          expires_in: 1.year
        )

        post "/mcp", params: jsonrpc_request("initialize").to_json,
             headers: mcp_headers(token.plaintext_token)

        assert_response :ok
        assert_mcp_initialize_response(JSON.parse(response.body)["result"])
      end
    end
  end

  test "new MCP registration cannot request the global API scope" do
    app = register_mcp_client
    sign_in(@user)

    assert_no_difference "Doorkeeper::AccessGrant.count" do
      post "/oauth/authorize", params: {
        client_id: app.uid,
        redirect_uri: app.redirect_uri,
        response_type: "code",
        scope: "read_write",
        code_challenge: Base64.urlsafe_encode64(Digest::SHA256.digest(SecureRandom.urlsafe_base64(64)), padding: false),
        code_challenge_method: "S256"
      }
    end

    assert_response :redirect
    query = Rack::Utils.parse_query(URI.parse(response.location).query)
    assert_equal "invalid_scope", query["error"]
    assert_nil query["code"]
  end

  test "MCP consent screen describes the default read-only permission" do
    app = register_mcp_client
    sign_in(@user)

    get "/oauth/authorize", params: {
      client_id: app.uid,
      redirect_uri: app.redirect_uri,
      response_type: "code",
      code_challenge: Base64.urlsafe_encode64(Digest::SHA256.digest(SecureRandom.urlsafe_base64(64)), padding: false),
      code_challenge_method: "S256"
    }

    assert_response :ok
    assert_select "li span", text: "Read your financial data through MCP"
    assert_select 'input[name=scope][value="mcp:read"]'
  end

  test "a valid API read token does not gain access to MCP" do
    app = Doorkeeper::Application.create!(
      name: "Test MCP Client #{SecureRandom.hex(4)}",
      redirect_uri: "https://claude.ai/callback",
      confidential: false
    )
    token = Doorkeeper::AccessToken.create!( # pipelock:ignore
      application: app,
      resource_owner_id: @user.id,
      scopes: "read",
      expires_in: 1.year
    )

    post "/mcp", params: jsonrpc_request("initialize").to_json,
         headers: mcp_headers(token.token)

    assert_response :forbidden
    body = JSON.parse(response.body)
    assert_equal "insufficient_scope", body["error"]
    assert_equal "mcp:read", body["scope"]
    assert_equal "This token lacks MCP access. Reauthorize with an MCP scope or re-add this connector.", body["error_description"]
    challenge = response.headers["WWW-Authenticate"]
    assert_includes challenge, 'error="insufficient_scope"'
    assert_includes challenge, 'scope="mcp:read"'
    assert_includes challenge, "oauth-protected-resource/mcp"
  end

  test "returns 401 for expired Doorkeeper tokens regardless of scope" do
    app = Doorkeeper::Application.create!(
      name: "Test MCP Client #{SecureRandom.hex(4)}",
      redirect_uri: "https://claude.ai/callback",
      confidential: false
    )
    %w[mcp:read mcp:read_write read read_write].each do |scope|
      token = Doorkeeper::AccessToken.create!( # pipelock:ignore
        application: app,
        resource_owner_id: @user.id,
        scopes: scope,
        expires_in: -1.second # already expired at creation time
      )

      post "/mcp", params: jsonrpc_request("initialize").to_json,
           headers: mcp_headers(token.token)

      assert_response :unauthorized
      assert_equal "unauthorized", JSON.parse(response.body)["error"]
    end
  end

  test "returns 401 for a revoked token even when it lacks the MCP scope" do
    app = Doorkeeper::Application.create!(
      name: "Revoked MCP Client",
      redirect_uri: "https://claude.ai/callback",
      confidential: false
    )
    token = Doorkeeper::AccessToken.create!( # pipelock:ignore
      application: app,
      resource_owner_id: @user.id,
      scopes: "read",
      expires_in: 1.year,
      revoked_at: Time.current
    )

    post "/mcp", params: jsonrpc_request("initialize").to_json,
         headers: mcp_headers(token.token)

    assert_response :unauthorized
    assert_equal "unauthorized", JSON.parse(response.body)["error"]
  end

  test "rejects token for deactivated user" do
    inactive_user = users(:family_member)
    inactive_user.update!(active: false)
    app = Doorkeeper::Application.create!(
      name: "Test MCP Client #{SecureRandom.hex(4)}",
      redirect_uri: "https://claude.ai/callback",
      confidential: false
    )
    token = Doorkeeper::AccessToken.create!( # pipelock:ignore
      application: app,
      resource_owner_id: inactive_user.id,
      scopes: "read",
      expires_in: 1.year
    )

    post "/mcp", params: jsonrpc_request("initialize").to_json,
         headers: mcp_headers(token.token)

    assert_response :unauthorized
  ensure
    inactive_user&.update!(active: true)
  end

  test "env-var token still works after the legacy OAuth scope deadline" do
    travel_to @deadline + 1.day do
      with_mcp_env do
        post "/mcp", params: jsonrpc_request("initialize").to_json,
             headers: mcp_headers(@token)

        assert_response :ok
      end
    end
  end

  test "env-var token still works when it also matches an OAuth token without MCP scope" do
    app = Doorkeeper::Application.create!(
      name: "Static MCP Client",
      redirect_uri: "https://claude.ai/callback",
      confidential: false
    )
    token = Doorkeeper::AccessToken.create!( # pipelock:ignore
      application: app,
      resource_owner_id: @user.id,
      scopes: "read",
      expires_in: 1.year
    )
    @token = token.plaintext_token

    with_mcp_env do
      post "/mcp", params: jsonrpc_request("initialize").to_json,
           headers: mcp_headers(@token)

      assert_response :ok
      assert_mcp_initialize_response(JSON.parse(response.body)["result"])
    end
  end

  test "env-var token works for a user whose email row is still legacy plaintext" do
    store_legacy_plaintext_email(@user)

    with_mcp_env do
      post "/mcp", params: jsonrpc_request("initialize").to_json,
           headers: mcp_headers(@token)

      assert_response :ok
    end
  end

  test "env-var token is rejected for a deactivated user" do
    inactive_user = users(:family_member)
    inactive_user.update!(active: false)

    with_env_overrides("MCP_API_TOKEN" => @token, "MCP_USER_EMAIL" => inactive_user.email) do # pipelock:ignore
      Rails.logger.expects(:warn).with(regexp_matches(/MCP_USER_EMAIL/)).once

      post "/mcp", params: jsonrpc_request("initialize").to_json,
           headers: mcp_headers(@token)

      assert_response :unauthorized
    end
  ensure
    inactive_user&.update!(active: true)
  end

  test "returns 401 and warns when env-var token matches but MCP_USER_EMAIL finds no user" do
    with_env_overrides("MCP_API_TOKEN" => @token, "MCP_USER_EMAIL" => "nonexistent@example.com") do # pipelock:ignore
      Rails.logger.expects(:warn).with(regexp_matches(/MCP_USER_EMAIL/)).once

      post "/mcp", params: jsonrpc_request("initialize").to_json,
           headers: mcp_headers(@token)

      assert_response :unauthorized
    end
  end

  # -- Read-only access mode --

  test "MCP_API_TOKEN keeps read-write behavior when MCP_READ_ONLY and MCP_API_TOKEN_SCOPE are unset" do
    with_mcp_env do
      post "/mcp", params: jsonrpc_request("tools/list").to_json,
           headers: mcp_headers(@token)

      assert_response :ok
      tool_names = JSON.parse(response.body)["result"]["tools"].map { |t| t["name"] }
      assert_includes tool_names, "update_transaction"
      assert_includes tool_names, "update_budget"
    end
  end

  WRITE_TOOL_NAMES = %w[
    import_bank_statement create_goal create_tag update_tag create_category
    update_category update_transaction update_budget upload_account_statement
    record_valuation create_bill update_bill record_bill_payment
  ].freeze

  # -- OAuth scope: mcp:read --

  test "OAuth read scope authenticates and exposes only read tools" do
    token = create_oauth_token(scope: "mcp:read") # pipelock:ignore

    post "/mcp", params: jsonrpc_request("tools/list").to_json,
         headers: mcp_headers(token.token)

    assert_response :ok
    tool_names = JSON.parse(response.body)["result"]["tools"].map { |t| t["name"] }

    assert_includes tool_names, "get_transactions"
    assert_includes tool_names, "get_accounts"
    assert_includes tool_names, "get_categories"
    WRITE_TOOL_NAMES.each { |name| assert_not_includes tool_names, name }
  end

  test "OAuth read scope exposes exactly the approved tools even with preview features enabled" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    token = create_oauth_token(scope: "mcp:read") # pipelock:ignore

    post "/mcp", params: jsonrpc_request("tools/list").to_json,
         headers: mcp_headers(token.token)

    assert_response :ok
    tool_names = JSON.parse(response.body)["result"]["tools"].map { |t| t["name"] }

    expected = %w[
      get_account_statement get_accounts get_balance_sheet get_bill_audit get_bill_details
      get_bills get_categories get_holdings get_income_statement get_insights get_merchants
      get_paycheck_plan get_recurring_transactions get_rule_options get_rules get_statement_coverage
      get_tags get_transactions get_transfer_match_candidates get_uncategorized_transactions
      get_valuations list_account_statements preview_rule
    ]
    assert_equal expected.sort, tool_names.sort
  end

  test "OAuth read scope can inspect uncategorized transactions and transfer candidates without changing entries" do
    outflow = create_transaction(account: accounts(:depository), amount: 87).transaction
    inflow = create_transaction(account: accounts(:connected), amount: -87).transaction
    token = create_oauth_token(scope: "mcp:read") # pipelock:ignore
    headers = mcp_headers(token.plaintext_token)

    assert_no_changes -> { [ outflow.reload.attributes, inflow.reload.attributes, Transfer.count, Entry.count ] } do
      post "/mcp", params: jsonrpc_request("tools/call", { name: "get_uncategorized_transactions" }).to_json, headers: headers
      assert_response :ok
      report = response.parsed_body.fetch("result")
      assert_not report["isError"]
      assert_operator JSON.parse(report.dig("content", 0, "text")).dig("summary", "transaction_count"), :>=, 2

      post "/mcp", params: jsonrpc_request("tools/call", {
        name: "get_transfer_match_candidates", arguments: { transaction_id: outflow.id }
      }).to_json, headers: headers
      assert_response :ok
      result = response.parsed_body.fetch("result")
      assert_not result["isError"]
      assert_includes JSON.parse(result.dig("content", 0, "text")).fetch("candidates").pluck("transaction_id"), inflow.id
    end
  end

  test "tools/call refuses a write tool by exact name for an OAuth read-scope token, identically to an unknown tool" do
    token = create_oauth_token(scope: "mcp:read") # pipelock:ignore
    transaction = transactions(:one)
    original_category_id = transaction.category_id

    post "/mcp", params: jsonrpc_request("tools/call", {
      name: "update_transaction",
      arguments: { id: transaction.id, notes: "should never be written" }
    }, id: 55).to_json, headers: mcp_headers(token.token)

    assert_response :ok
    body = JSON.parse(response.body)
    assert_equal(-32602, body["error"]["code"])
    assert_includes body["error"]["message"], "Unknown tool: update_transaction"

    post "/mcp", params: jsonrpc_request("tools/call", {
      name: "nonexistent_tool",
      arguments: {}
    }, id: 56).to_json, headers: mcp_headers(token.token)

    unknown_tool_body = JSON.parse(response.body)
    assert_equal body["error"]["message"].sub("update_transaction", "nonexistent_tool"), unknown_tool_body["error"]["message"],
      "A hidden write tool and a genuinely unknown tool must be indistinguishable"

    transaction.reload
    assert_equal original_category_id, transaction.category_id
    assert_not_equal "should never be written", transaction.entry.notes
  end

  test "read-only MCP financial tools use stored rates and report missing rates without fetching" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    accounts(:depository).update!(currency: "EUR")
    accounts(:investment).update!(currency: "EUR")
    holdings(:one).update!(currency: "EUR")

    payday = Date.current + 3.days
    income = @user.family.recurring_transactions.create!(
      name: "Payday", account: accounts(:connected), currency: "USD", amount: -2000,
      bill_type: "income", manual: true, status: "active", expected_day_of_month: payday.day,
      last_occurrence_date: 1.month.ago.to_date, next_expected_date: payday
    )
    income.recurring_occurrences.destroy_all
    income.recurring_occurrences.create!(
      family: @user.family, original_due_on: payday, due_on: payday,
      currency: "USD", expected_amount: 2000, status: "scheduled"
    )

    token = create_oauth_token(scope: "mcp:read") # pipelock:ignore
    headers = mcp_headers(token.token)
    tools = {
      "get_holdings" => { page: 1, accounts: [ accounts(:investment).name ] },
      "get_balance_sheet" => { start_date: Date.current.iso8601, end_date: Date.current.iso8601 },
      "get_paycheck_plan" => {}
    }

    post "/mcp", params: jsonrpc_request("tools/list").to_json, headers: headers
    assert_response :ok
    listed = response.parsed_body.dig("result", "tools").pluck("name")
    assert_empty tools.keys - listed

    ExchangeRate.expects(:provider).never
    ExchangeRate::BalanceRefresh.expects(:enqueue).never
    assert_no_difference [ "ExchangeRate.count", "ExchangeRatePair.count" ] do
      tools.each do |name, arguments|
        post "/mcp", params: jsonrpc_request("tools/call", { name: name, arguments: arguments }).to_json, headers: headers
        assert_response :ok
        result = response.parsed_body.fetch("result")
        assert result["isError"], "#{name} must not present unconverted amounts as valid"
        error = JSON.parse(result.dig("content", 0, "text"))
        assert_equal "missing_exchange_rate", error["error"]
        assert_equal "EUR", error["from_currency"]
        assert_equal "USD", error["to_currency"]
        assert_equal "No stored exchange rate is available from EUR to USD for #{Date.current.iso8601}.", error["message"]
      end
    end

    # An older stored rate must work without attempting to refresh it.
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: 2.weeks.ago.to_date, rate: 2)
    assert_no_difference [ "ExchangeRate.count", "ExchangeRatePair.count" ] do
      results = tools.to_h do |name, arguments|
        post "/mcp", params: jsonrpc_request("tools/call", { name: name, arguments: arguments }).to_json, headers: headers
        assert_response :ok
        result = response.parsed_body.fetch("result")
        assert_not result["isError"], "#{name}: #{result.inspect}"
        [ name, JSON.parse(result.dig("content", 0, "text")) ]
      end

      assert_equal "$4,300.00", results.dig("get_holdings", "total_value")
      assert_equal "$613,550.00", results.dig("get_balance_sheet", "assets", "current")
      bridge = results.dig("get_paycheck_plan", "periods").find { |period| period["bridge"] }
      assert_equal "$15,000.00", bridge["cash_on_hand"]
    end
  end

  test "the global read-only switch blocks rate fetches even for an MCP write token" do
    accounts(:investment).update!(currency: "EUR")
    holdings(:one).update!(currency: "EUR")
    token = create_oauth_token(scope: "mcp:read_write") # pipelock:ignore
    headers = mcp_headers(token.token)
    request = jsonrpc_request("tools/call", {
      name: "get_holdings", arguments: { page: 1, accounts: [ accounts(:investment).name ] }
    }).to_json

    provider = mock("exchange rate provider")
    ExchangeRate.stubs(:provider).returns(provider)
    ExchangeRate.stubs(:fallback_provider?).returns(false)
    quote = OpenStruct.new(from: "EUR", to: "USD", date: Date.current, rate: 2)
    provider.expects(:fetch_exchange_rate).with(from: "EUR", to: "USD", date: Date.current).once
      .returns(Provider::Response.new(success?: true, data: quote, error: nil))
    ExchangeRate::BalanceRefresh.expects(:enqueue).once

    with_env_overrides("MCP_READ_ONLY" => "true") do
      assert_no_difference "ExchangeRate.count" do
        post "/mcp", params: request, headers: headers
        assert_response :ok
        result = response.parsed_body.fetch("result")
        assert result["isError"]
        assert_equal "missing_exchange_rate", JSON.parse(result.dig("content", 0, "text"))["error"]
      end
    end

    assert_difference "ExchangeRate.count", 1 do
      post "/mcp", params: request, headers: headers
      assert_response :ok
      result = response.parsed_body.fetch("result")
      assert_not result["isError"]
      assert_equal "$4,300.00", JSON.parse(result.dig("content", 0, "text"))["total_value"]
    end
  end

  test "tools/call executes a read tool normally for an OAuth read-scope token" do
    token = create_oauth_token(scope: "mcp:read") # pipelock:ignore

    post "/mcp", params: jsonrpc_request("tools/call", {
      name: "get_accounts",
      arguments: {}
    }).to_json, headers: mcp_headers(token.token)

    assert_response :ok
    result = JSON.parse(response.body)["result"]
    assert_not result["isError"]
    inner = JSON.parse(result["content"][0]["text"])
    assert inner.key?("accounts")
  end

  # get_budget reads like the other Get* tools but is deliberately excluded
  # from the read-only allowlist: its default (current-month) path calls
  # Budget.find_or_bootstrap, which creates a Budget row on first access. A
  # read-scoped credential must not be able to trigger that via tools/list
  # or tools/call, and must not be able to create the month's budget as a
  # side effect of an unrelated family gaining a first budget this month.
  test "get_budget is not exposed to an OAuth read-scope token, and cannot be called" do
    token = create_oauth_token(scope: "mcp:read") # pipelock:ignore

    post "/mcp", params: jsonrpc_request("tools/list").to_json,
         headers: mcp_headers(token.token)
    assert_response :ok
    tool_names = JSON.parse(response.body)["result"]["tools"].map { |t| t["name"] }
    assert_not_includes tool_names, "get_budget"

    assert_no_difference "Budget.count" do
      post "/mcp", params: jsonrpc_request("tools/call", {
        name: "get_budget",
        arguments: {}
      }, id: 61).to_json, headers: mcp_headers(token.token)

      assert_response :ok
      body = JSON.parse(response.body)
      assert_equal(-32602, body["error"]["code"])
      assert_includes body["error"]["message"], "Unknown tool: get_budget"
    end
  end

  test "OAuth read_write scope keeps the full MCP surface available" do
    token = create_oauth_token(scope: "mcp:read_write") # pipelock:ignore

    post "/mcp", params: jsonrpc_request("tools/list").to_json,
         headers: mcp_headers(token.token)

    assert_response :ok
    tool_names = JSON.parse(response.body)["result"]["tools"].map { |t| t["name"] }
    assert_includes tool_names, "update_transaction"
    assert_includes tool_names, "update_budget"
  end

  # -- MCP_API_TOKEN_SCOPE (static token, same read/read_write levels as OAuth) --

  test "MCP_API_TOKEN_SCOPE=read restricts the static token to read-only tools" do
    with_env_overrides("MCP_API_TOKEN" => @token, "MCP_USER_EMAIL" => @user.email, "MCP_API_TOKEN_SCOPE" => "read") do # pipelock:ignore
      post "/mcp", params: jsonrpc_request("tools/list").to_json,
           headers: mcp_headers(@token)

      assert_response :ok
      tool_names = JSON.parse(response.body)["result"]["tools"].map { |t| t["name"] }
      assert_includes tool_names, "get_accounts"
      WRITE_TOOL_NAMES.each { |name| assert_not_includes tool_names, name }
    end
  end

  test "MCP_API_TOKEN_SCOPE=read_write matches the historical default" do
    with_env_overrides("MCP_API_TOKEN" => @token, "MCP_USER_EMAIL" => @user.email, "MCP_API_TOKEN_SCOPE" => "read_write") do # pipelock:ignore
      post "/mcp", params: jsonrpc_request("tools/list").to_json,
           headers: mcp_headers(@token)

      assert_response :ok
      tool_names = JSON.parse(response.body)["result"]["tools"].map { |t| t["name"] }
      assert_includes tool_names, "update_transaction"
    end
  end

  test "an invalid MCP_API_TOKEN_SCOPE fails authentication instead of defaulting to read_write" do
    with_env_overrides("MCP_API_TOKEN" => @token, "MCP_USER_EMAIL" => @user.email, "MCP_API_TOKEN_SCOPE" => "admin") do # pipelock:ignore
      Rails.logger.expects(:warn).with(regexp_matches(/MCP_API_TOKEN_SCOPE/)).once

      post "/mcp", params: jsonrpc_request("initialize").to_json,
           headers: mcp_headers(@token)

      assert_response :unauthorized
    end
  end

  # -- Global kill switch --

  test "MCP_READ_ONLY=true blocks write tools even for the historical MCP_API_TOKEN" do
    with_mcp_env do
      with_env_overrides("MCP_READ_ONLY" => "true") do
        post "/mcp", params: jsonrpc_request("tools/list").to_json,
             headers: mcp_headers(@token)

        assert_response :ok
        tool_names = JSON.parse(response.body)["result"]["tools"].map { |t| t["name"] }
        WRITE_TOOL_NAMES.each { |name| assert_not_includes tool_names, name }

        post "/mcp", params: jsonrpc_request("tools/call", {
          name: "update_budget",
          arguments: { budgeted_spending: 1 }
        }, id: 57).to_json, headers: mcp_headers(@token)

        body = JSON.parse(response.body)
        assert_equal(-32602, body["error"]["code"])
      end
    end
  end

  test "MCP_READ_ONLY=true also restricts an OAuth read_write connection" do
    token = create_oauth_token(scope: "mcp:read_write") # pipelock:ignore

    with_env_overrides("MCP_READ_ONLY" => "true") do
      post "/mcp", params: jsonrpc_request("tools/list").to_json,
           headers: mcp_headers(token.token)

      assert_response :ok
      tool_names = JSON.parse(response.body)["result"]["tools"].map { |t| t["name"] }
      WRITE_TOOL_NAMES.each { |name| assert_not_includes tool_names, name }
    end
  end

  # Black-box adversarial test: the full public HTTP surface only, no
  # internal helpers — registration, authorization-code + PKCE, token
  # issuance, tools/list, then a direct tools/call on a write tool's exact
  # name that tools/list never advertised. A client that already knows (or
  # guesses) a hidden tool's name must still be unable to run it, and the
  # database must show no trace of the attempt.
  test "adversarial: a client that never asked for read_write cannot reach a write tool by name" do
    with_mcp_cache do
      post "/register",
        params: {
          client_name: "Adversarial Client",
          redirect_uris: [ "https://claude.ai/callback" ]
          # No "scope" — least privilege by default gives this client "read".
        }.to_json,
        headers: { "Content-Type" => "application/json" }
      assert_response :created
      app = Doorkeeper::Application.find_by!(uid: JSON.parse(response.body)["client_id"])
      assert_equal "mcp:read", app.scopes.to_s

      sign_in(@user)
      verifier = SecureRandom.urlsafe_base64(64)
      challenge = Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false)

      post "/oauth/authorize", params: {
        client_id: app.uid,
        redirect_uri: app.redirect_uri,
        response_type: "code",
        code_challenge: challenge,
        code_challenge_method: "S256"
      }
      code = Rack::Utils.parse_query(URI.parse(response.location).query)["code"]

      post "/oauth/token", params: {
        grant_type: "authorization_code",
        client_id: app.uid,
        redirect_uri: app.redirect_uri,
        code: code,
        code_verifier: verifier
      }
      access_token = JSON.parse(response.body)["access_token"]
      assert access_token.present?

      post "/mcp", params: jsonrpc_request("initialize").to_json,
           headers: mcp_headers(access_token)
      assert_response :ok
      session_id = JSON.parse(response.body).dig("result", "sessionId")

      post "/mcp", params: jsonrpc_request("tools/list").to_json,
           headers: mcp_headers(access_token).merge("Mcp-Session-Id" => session_id)
      assert_response :ok
      advertised_tools = JSON.parse(response.body)["result"]["tools"].map { |t| t["name"] }
      assert_not_includes advertised_tools, "update_transaction"

      transaction = transactions(:one)
      assert_no_changes -> { [ transaction.reload.category_id, transaction.entry.notes ] } do
        post "/mcp", params: jsonrpc_request("tools/call", {
          name: "update_transaction",
          arguments: { id: transaction.id, notes: "planted by an adversarial client" }
        }, id: 900).to_json, headers: mcp_headers(access_token).merge("Mcp-Session-Id" => session_id)
      end

      assert_response :ok
      body = JSON.parse(response.body)
      assert_equal(-32602, body["error"]["code"])
      assert_includes body["error"]["message"], "Unknown tool: update_transaction"
    end
  end

  # -- Session privilege preservation --

  test "renewing an OAuth read-only session preserves its cap even when reused with a write token" do
    with_mcp_cache do
      reader = create_oauth_token(scope: "mcp:read") # pipelock:ignore
      writer = create_oauth_token(scope: "mcp:read_write") # pipelock:ignore
      post "/mcp", params: jsonrpc_request("initialize").to_json, headers: mcp_headers(reader.plaintext_token)
      assert_response :ok
      session_id = response.headers.fetch("Mcp-Session-Id")

      [ reader, writer ].each do |token|
        travel 20.hours
        post "/mcp", params: jsonrpc_request("tools/list").to_json,
             headers: mcp_headers(token.plaintext_token).merge("Mcp-Session-Id" => session_id)
        assert_response :ok
        assert_not_includes response.parsed_body.dig("result", "tools").pluck("name"), "update_transaction"
      end

      post "/mcp", params: jsonrpc_request("tools/call", {
        name: "update_transaction", arguments: { id: transactions(:one).id }
      }).to_json, headers: mcp_headers(writer.plaintext_token).merge("Mcp-Session-Id" => session_id)
      assert_response :ok
      assert_equal(-32602, response.parsed_body.dig("error", "code"))
    end
  end

  test "a session minted with an OAuth read_write token keeps write tools available on reuse" do
    with_mcp_cache do
      token = create_oauth_token(scope: "mcp:read_write") # pipelock:ignore

      post "/mcp", params: jsonrpc_request("initialize").to_json,
           headers: mcp_headers(token.token)
      assert_response :ok
      session_id = response.headers["Mcp-Session-Id"]

      post "/mcp", params: jsonrpc_request("tools/list").to_json,
           headers: mcp_headers(token.token).merge(
             "Mcp-Protocol-Version" => MCP_PROTOCOL_VERSION,
             "Mcp-Session-Id" => session_id
           )

      assert_response :ok
      tool_names = JSON.parse(response.body)["result"]["tools"].map { |t| t["name"] }
      assert_includes tool_names, "update_transaction"
    end
  end

  test "an ambiguous access_mode in a cached session never grants more than the current credential already has" do
    with_mcp_cache do
      with_mcp_env do
        session_id = SecureRandom.uuid
        Rails.cache.write("mcp:session:#{session_id}", { user_id: @user.id, access_mode: "not_a_real_mode" }, expires_in: 1.day)
        readonly_token = create_oauth_token(scope: "mcp:read") # pipelock:ignore

        post "/mcp", params: jsonrpc_request("tools/list").to_json,
             headers: mcp_headers(readonly_token.token).merge(
               "Mcp-Protocol-Version" => MCP_PROTOCOL_VERSION,
               "Mcp-Session-Id" => session_id
             )

        assert_response :ok
        tool_names = JSON.parse(response.body)["result"]["tools"].map { |t| t["name"] }
        WRITE_TOOL_NAMES.each { |name| assert_not_includes tool_names, name }
      end
    end
  end

  test "a legacy cache entry storing a bare user id is still accepted, at its historical read-write level" do
    with_mcp_cache do
      with_mcp_env do
        session_id = SecureRandom.uuid
        Rails.cache.write("mcp:session:#{session_id}", @user.id, expires_in: 1.day)

        post "/mcp", params: jsonrpc_request("tools/list").to_json,
             headers: mcp_headers(@token).merge(
               "Mcp-Protocol-Version" => MCP_PROTOCOL_VERSION,
               "Mcp-Session-Id" => session_id
             )

        assert_response :ok
        tool_names = JSON.parse(response.body)["result"]["tools"].map { |t| t["name"] }
        assert_includes tool_names, "update_transaction", "legacy sessions predate read-only tokens and were always read-write"
      end
    end
  end

  # -- JSON-RPC protocol --

  test "returns parse error for invalid JSON" do
    with_mcp_env do
      # Send with text/plain to bypass Rails JSON middleware parsing
      post "/mcp", params: "not valid json",
           headers: mcp_headers(@token).merge("Content-Type" => "text/plain")

      assert_response :ok
      body = JSON.parse(response.body)
      assert_equal(-32700, body["error"]["code"])
      assert_includes body["error"]["message"], "Parse error"
    end
  end

  test "returns invalid request for missing jsonrpc version" do
    with_mcp_env do
      post "/mcp", params: { method: "initialize" }.to_json,
           headers: mcp_headers(@token)

      assert_response :ok
      body = JSON.parse(response.body)
      assert_equal(-32600, body["error"]["code"])
    end
  end

  test "an explicit null id is rejected rather than executed" do
    with_mcp_env do
      transaction = transactions(:one)
      original_category_id = transaction.category_id

      # "id" is present (so this is not a notification) but null (not a
      # usable request id either) -- must not dispatch update_transaction.
      post "/mcp", params: {
        jsonrpc: "2.0", id: nil, method: "tools/call",
        params: { name: "update_transaction", arguments: { id: transaction.id, notes: "should never be written" } }
      }.to_json, headers: mcp_headers(@token)

      assert_response :ok
      body = JSON.parse(response.body)
      assert_nil body["id"]
      assert_equal(-32600, body["error"]["code"])

      transaction.reload
      assert_equal original_category_id, transaction.category_id
      assert_not_equal "should never be written", transaction.entry.notes
    end
  end

  test "returns method not found for unknown method with request id preserved" do
    with_mcp_env do
      post "/mcp", params: jsonrpc_request("unknown/method", {}, id: 77).to_json,
           headers: mcp_headers(@token)

      assert_response :ok
      body = JSON.parse(response.body)
      assert_equal(-32601, body["error"]["code"])
      assert_includes body["error"]["message"], "unknown/method"
      assert_equal 77, body["id"], "Error response must echo the request id"
    end
  end

  # -- Notifications (requests without id) --
  #
  # MCP Streamable HTTP: a notification (no "id") gets 202 Accepted with an
  # empty body, not 204 — the historical initialize / notifications/initialized
  # workflow still works, only the status code changed.

  test "notifications are accepted with 202 and no body, as MCP's Streamable HTTP transport requires" do
    with_mcp_env do
      post "/mcp", params: jsonrpc_notification("notifications/initialized").to_json,
           headers: mcp_headers(@token)

      assert_response :accepted
      assert_equal "", response.body, "Notification must not produce a response body"
    end
  end

  test "tools/call sent as notification does not execute" do
    Usage.expects(:capture).with("mcp_call_served_daily").never
    with_mcp_env do
      post "/mcp", params: jsonrpc_notification("tools/call", { name: "get_balance_sheet", arguments: {} }).to_json,
           headers: mcp_headers(@token)

      assert_response :accepted
      assert_equal "", response.body, "Notification-style tools/call must not execute or respond"
    end
  end

  test "an unknown notification method is accepted with no body too" do
    with_mcp_env do
      post "/mcp", params: jsonrpc_notification("notifications/unknown").to_json,
           headers: mcp_headers(@token)

      assert_response :accepted
      assert_equal "", response.body
    end
  end

  test "the handshake's notifications/initialized, sent with the negotiated session, is accepted" do
    with_mcp_cache do
      with_mcp_env do
        post "/mcp", params: jsonrpc_request("initialize").to_json, headers: mcp_headers(@token)
        assert_response :ok
        session_id = response.headers["Mcp-Session-Id"]

        post "/mcp", params: jsonrpc_notification("notifications/initialized").to_json,
             headers: mcp_headers(@token).merge("Mcp-Protocol-Version" => MCP_PROTOCOL_VERSION, "Mcp-Session-Id" => session_id)

        assert_response :accepted
        assert_equal "", response.body
      end
    end
  end

  # -- Unsupported methods --

  test "GET /mcp returns 405 Method Not Allowed instead of 404" do
    with_mcp_env do
      get "/mcp", headers: mcp_headers(@token).merge("Accept" => "text/event-stream")

      assert_response :method_not_allowed
      assert_equal "POST", response.headers["Allow"]
    end
  end

  test "DELETE /mcp returns 405 Method Not Allowed instead of 404" do
    with_mcp_env do
      delete "/mcp", headers: mcp_headers(@token)

      assert_response :method_not_allowed
      assert_equal "POST", response.headers["Allow"]
    end
  end

  test "GET /mcp with an expired session id returns 404" do
    with_mcp_cache do
      with_mcp_env do
        session_id = initialize_mcp_session
        Rails.cache.delete("mcp:session:#{session_id}")

        get "/mcp", headers: mcp_headers(@token).merge("Accept" => "text/event-stream", "Mcp-Session-Id" => session_id)

        assert_response :not_found
      end
    end
  end

  test "DELETE /mcp with an expired session id returns 404" do
    with_mcp_cache do
      with_mcp_env do
        session_id = initialize_mcp_session
        Rails.cache.delete("mcp:session:#{session_id}")

        delete "/mcp", headers: mcp_headers(@token).merge("Mcp-Session-Id" => session_id)

        assert_response :not_found
      end
    end
  end

  test "GET /mcp with a valid session id returns 405" do
    with_mcp_cache do
      with_mcp_env do
        session_id = initialize_mcp_session

        get "/mcp", headers: mcp_headers(@token).merge("Accept" => "text/event-stream", "Mcp-Session-Id" => session_id)

        assert_response :method_not_allowed
        assert_equal "POST", response.headers["Allow"]
      end
    end
  end

  test "DELETE /mcp with a valid session id returns 405" do
    with_mcp_cache do
      with_mcp_env do
        session_id = initialize_mcp_session

        delete "/mcp", headers: mcp_headers(@token).merge("Mcp-Session-Id" => session_id)

        assert_response :method_not_allowed
        assert_equal "POST", response.headers["Allow"]
      end
    end
  end

  test "GET /mcp without a token still returns 401" do
    get "/mcp", headers: { "Accept" => "text/event-stream" }

    assert_response :unauthorized
  end

  # -- initialize --

  test "initialize returns server info and capabilities" do
    with_mcp_env do
      post "/mcp", params: jsonrpc_request("initialize", { protocolVersion: MCP_PROTOCOL_VERSION }).to_json,
           headers: mcp_headers(@token)

      assert_response :ok
      body = JSON.parse(response.body)
      result = body["result"]

      assert_equal "2.0", body["jsonrpc"]
      assert_equal 1, body["id"]
      assert_mcp_initialize_response(result)
      assert_equal "sure", result["serverInfo"]["name"]
      assert result["capabilities"].key?("tools")
    end
  end

  test "initialize echoes a supported legacy protocol version" do
    with_mcp_env do
      post "/mcp", params: jsonrpc_request("initialize", { protocolVersion: "2025-03-26" }).to_json,
           headers: mcp_headers(@token)

      assert_response :ok
      result = JSON.parse(response.body)["result"]
      assert_equal "2025-03-26", result["protocolVersion"]
      assert_equal "2025-03-26", response.headers["Mcp-Protocol-Version"]
      assert_match(/\A[0-9a-f-]{36}\z/, result["sessionId"])
    end
  end

  test "initialize negotiates unsupported protocol versions to the default version" do
    with_mcp_env do
      post "/mcp", params: jsonrpc_request("initialize", { protocolVersion: "2099-01-01" }, id: 24).to_json,
           headers: mcp_headers(@token)

      assert_response :ok
      body = JSON.parse(response.body)
      assert_equal 24, body["id"]
      assert_equal MCP_PROTOCOL_VERSION, body.dig("result", "protocolVersion")
      assert_equal MCP_PROTOCOL_VERSION, response.headers["Mcp-Protocol-Version"]
    end
  end

  # -- ping --

  test "ping returns an empty result without a session" do
    with_mcp_env do
      post "/mcp", params: { jsonrpc: "2.0", id: 2, method: "ping" }.to_json,
           headers: mcp_headers(@token).merge("Mcp-Protocol-Version" => "2025-03-26")

      assert_response :ok
      assert_equal({ "jsonrpc" => "2.0", "id" => 2, "result" => {} }, JSON.parse(response.body))
      assert_equal "2025-03-26", response.headers["Mcp-Protocol-Version"]
    end
  end

  test "ping echoes a valid session id and returns 404 after expiry" do
    with_mcp_cache do
      with_mcp_env do
        session_id = initialize_mcp_session
        headers = mcp_headers(@token).merge("Mcp-Session-Id" => session_id)
        ping = jsonrpc_request("ping", id: "probe").to_json

        post "/mcp", params: ping, headers: headers

        assert_response :ok
        assert_equal session_id, response.headers["Mcp-Session-Id"]
        assert_equal({ "jsonrpc" => "2.0", "id" => "probe", "result" => {} }, JSON.parse(response.body))

        Rails.cache.delete("mcp:session:#{session_id}")
        post "/mcp", params: ping, headers: headers

        assert_response :not_found
      end
    end
  end

  test "positional (array-valued) JSON-RPC params degrade to no named params instead of crashing" do
    with_mcp_env do
      # JSON-RPC 2.0 allows "params" to be an Array; nothing Sure implements
      # uses positional params, but tools/list needs none, so this must not
      # 500 on Array#dig receiving a String key.
      post "/mcp", params: { jsonrpc: "2.0", id: 70, method: "tools/list", params: [] }.to_json,
           headers: mcp_headers(@token)

      assert_response :ok
      body = JSON.parse(response.body)
      assert_equal 70, body["id"]
      assert_kind_of Array, body["result"]["tools"]
    end
  end

  test "legacy 2025-03-26 workflow is unchanged: initialize, notifications/initialized, tools/list, tools/call" do
    with_mcp_cache do
      with_mcp_env do
        post "/mcp", params: jsonrpc_request("initialize", { protocolVersion: "2025-03-26" }).to_json,
             headers: mcp_headers(@token)
        assert_response :ok
        session_id = JSON.parse(response.body).dig("result", "sessionId")

        post "/mcp", params: jsonrpc_notification("notifications/initialized").to_json,
             headers: mcp_headers(@token).merge("Mcp-Protocol-Version" => "2025-03-26", "Mcp-Session-Id" => session_id)
        assert_response :accepted
        assert response.body.blank?

        post "/mcp", params: jsonrpc_request("tools/list").to_json,
             headers: mcp_headers(@token).merge("Mcp-Protocol-Version" => "2025-03-26", "Mcp-Session-Id" => session_id)
        assert_response :ok
        tools_result = JSON.parse(response.body)["result"]
        assert_not tools_result.key?("resultType"), "legacy dialect must not gain resultType"
        assert_kind_of Array, tools_result["tools"]

        post "/mcp", params: jsonrpc_request("tools/call", { name: "get_balance_sheet", arguments: {} }).to_json,
             headers: mcp_headers(@token).merge("Mcp-Protocol-Version" => "2025-03-26", "Mcp-Session-Id" => session_id)
        assert_response :ok
        call_result = JSON.parse(response.body)["result"]
        assert_not call_result.key?("resultType")
      end
    end
  end

  # -- tools/list --

  test "tools/list returns all assistant function tools" do
    with_mcp_env do
      post "/mcp", params: jsonrpc_request("tools/list").to_json,
           headers: mcp_headers(@token)

      assert_response :ok
      body = JSON.parse(response.body)
      tools = body["result"]["tools"]

      assert_kind_of Array, tools
      assert_equal Assistant.function_classes(@user).size, tools.size

      tool_names = tools.map { |t| t["name"] }
      assert_includes tool_names, "get_transactions"
      assert_includes tool_names, "get_accounts"
      assert_includes tool_names, "get_holdings"
      assert_includes tool_names, "set_opening_balance"
      assert_includes tool_names, "get_balance_sheet"
      assert_includes tool_names, "get_income_statement"
      assert_includes tool_names, "update_transaction"
      assert_includes tool_names, "split_transaction"
      assert_includes tool_names, "unsplit_transaction"
      assert_includes tool_names, "update_budget"
      assert_includes tool_names, "get_transfer_match_candidates"
      assert_includes tool_names, "match_transfer"
      assert_includes tool_names, "review_transfer"

      # Each tool has required fields
      tools.each do |tool|
        assert tool["name"].present?, "Tool missing name"
        assert tool["description"].present?, "Tool #{tool['name']} missing description"
        assert tool["inputSchema"].present?, "Tool #{tool['name']} missing inputSchema"
        assert_equal "object", tool["inputSchema"]["type"]
      end
    end
  end

  test "tools stay available to external agents when the in-app assistant is off" do
    @user.family.update!(assistant_type: "mcp_only")

    with_mcp_env do
      post "/mcp", params: jsonrpc_request("tools/list").to_json,
           headers: mcp_headers(@token)

      assert_response :ok
      assert_equal Assistant.function_classes(@user).size,
                   JSON.parse(response.body)["result"]["tools"].size

      post "/mcp", params: jsonrpc_request("tools/call", { name: "get_accounts", arguments: {} }).to_json,
           headers: mcp_headers(@token)

      assert_response :ok
      result = JSON.parse(response.body)["result"]
      assert_not result["isError"]
      assert JSON.parse(result["content"][0]["text"]).key?("accounts")
    end
  end

  test "tools/list accepts and echoes a valid MCP session id" do
    with_mcp_cache do
      with_mcp_env do
        post "/mcp", params: jsonrpc_request("initialize").to_json,
             headers: mcp_headers(@token)

        assert_response :ok
        session_id = response.headers["Mcp-Session-Id"]
        assert session_id.present?, "initialize should return an MCP session id"

        post "/mcp", params: jsonrpc_request("tools/list").to_json,
             headers: mcp_headers(@token).merge(
               "Mcp-Protocol-Version" => MCP_PROTOCOL_VERSION,
               "Mcp-Session-Id" => session_id
             )

        assert_response :ok
        assert_equal MCP_PROTOCOL_VERSION, response.headers["Mcp-Protocol-Version"]
        assert_equal session_id, response.headers["Mcp-Session-Id"]
        assert_kind_of Array, JSON.parse(response.body).dig("result", "tools")
      end
    end
  end

  test "an active MCP session stays valid past its original TTL" do
    with_mcp_cache do
      with_mcp_env do
        session_id = initialize_mcp_session
        headers = mcp_headers(@token).merge("Mcp-Session-Id" => session_id)

        travel 20.hours
        post "/mcp", params: jsonrpc_request("tools/list").to_json, headers: headers
        assert_response :ok

        travel 20.hours
        post "/mcp", params: jsonrpc_request("tools/list").to_json, headers: headers
        assert_response :ok

        travel McpController::MCP_SESSION_TTL + 1.minute
        post "/mcp", params: jsonrpc_request("tools/list").to_json, headers: headers
        assert_response :not_found
      end
    end
  end

  test "notifications refresh an active MCP session and reject it after idle expiry" do
    with_mcp_cache do
      with_mcp_env do
        session_id = initialize_mcp_session
        headers = mcp_headers(@token).merge("Mcp-Session-Id" => session_id)
        notification = jsonrpc_notification("notifications/initialized").to_json

        2.times do
          travel 20.hours
          post "/mcp", params: notification, headers: headers
          assert_response :accepted
          assert_empty response.body
        end

        assert_equal({ user_id: @user.id, access_mode: "read_write" }, Rails.cache.read("mcp:session:#{session_id}"))

        travel McpController::MCP_SESSION_TTL + 1.minute
        post "/mcp", params: notification, headers: headers
        assert_response :not_found
        assert_empty response.body
      end
    end
  end

  test "tools/list rejects an invalid MCP session id" do
    with_mcp_env do
      post "/mcp", params: jsonrpc_request("tools/list", {}, id: 25).to_json,
           headers: mcp_headers(@token).merge(
             "Mcp-Protocol-Version" => MCP_PROTOCOL_VERSION,
             "Mcp-Session-Id" => SecureRandom.uuid
           )

      assert_response :not_found
      body = JSON.parse(response.body)
      assert_equal 25, body["id"]
      assert_equal(-32600, body["error"]["code"])
      assert_includes body["error"]["message"], "Invalid MCP session id"
    end
  end

  test "another user cannot take over an MCP session id" do
    other_user = users(:family_member)
    app = Doorkeeper::Application.create!(name: "Test MCP Client #{SecureRandom.hex(4)}", redirect_uri: "https://claude.ai/callback", confidential: false)
    other_token = Doorkeeper::AccessToken.create!(application: app, resource_owner_id: other_user.id, scopes: "mcp:read_write", expires_in: 1.year) # pipelock:ignore

    with_mcp_cache do
      with_mcp_env do
        session_id = initialize_mcp_session

        post "/mcp", params: jsonrpc_request("tools/list").to_json,
             headers: mcp_headers(other_token.token).merge("Mcp-Session-Id" => session_id)

        assert_response :not_found

        post "/mcp", params: jsonrpc_notification("notifications/initialized").to_json,
             headers: mcp_headers(other_token.token).merge("Mcp-Session-Id" => session_id)

        assert_response :not_found
        assert_empty response.body
        assert_equal({ user_id: @user.id, access_mode: "read_write" }, Rails.cache.read("mcp:session:#{session_id}"))
      end
    end
  end

  test "tools/list rejects unsupported MCP protocol version headers" do
    with_mcp_env do
      post "/mcp", params: jsonrpc_request("tools/list", {}, id: 26).to_json,
           headers: mcp_headers(@token).merge("Mcp-Protocol-Version" => "2099-01-01")

      assert_response :bad_request
      body = JSON.parse(response.body)
      assert_equal 26, body["id"]
      assert_equal(-32600, body["error"]["code"])
      assert_includes body["error"]["message"], "2099-01-01"
    end
  end

  test "tools/list omits preview tools for a user without preview features" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => false))

    with_mcp_env do
      post "/mcp", params: jsonrpc_request("tools/list").to_json,
           headers: mcp_headers(@token)

      assert_response :ok
      tool_names = JSON.parse(response.body)["result"]["tools"].map { |t| t["name"] }

      assert_includes tool_names, "get_transactions"
      Assistant::PREVIEW_FUNCTION_CLASSES.each do |fn_class|
        assert_not_includes tool_names, fn_class.name
      end
    end
  end

  test "an external agent's document search sends nothing for a user who has AI off" do
    use_ai_routes
    @user.update!(ai_enabled: false)
    @user.family.update!(vector_store_id: "vs_test123")
    adapter = mock("vector_store_adapter")
    adapter.expects(:search).never
    VectorStore::Registry.stubs(:adapter).returns(adapter)

    with_mcp_env do
      post "/mcp", params: jsonrpc_request("tools/call", { name: "search_family_files", arguments: { query: "tax return" } }).to_json,
           headers: mcp_headers(@token)

      assert_equal "user_disabled", JSON.parse(JSON.parse(response.body)["result"]["content"][0]["text"])["reason"]
    end
  end

  test "tools/list includes preview tools for an opted-in user" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))

    with_mcp_env do
      post "/mcp", params: jsonrpc_request("tools/list").to_json,
           headers: mcp_headers(@token)

      assert_response :ok
      tool_names = JSON.parse(response.body)["result"]["tools"].map { |t| t["name"] }

      Assistant::PREVIEW_FUNCTION_CLASSES.each do |fn_class|
        assert_includes tool_names, fn_class.name
      end
    end
  end

  test "tools/list omits rule write tools for a guest" do
    with_guest_mcp_env do
      post "/mcp", params: jsonrpc_request("tools/list").to_json,
           headers: mcp_headers(@token)

      assert_response :ok
      tool_names = JSON.parse(response.body)["result"]["tools"].map { |t| t["name"] }

      assert_includes tool_names, "get_rules"
      %w[create_rule update_rule apply_rule preview_rule].each do |name|
        assert_not_includes tool_names, name
      end
    end
  end

  # -- tools/call --

  test "tools/call runs an available AI tool through Ai::ToolJob" do
    use_ai_routes
    SidekiqHealth.stubs(:current).returns(stub(reason: nil))
    arguments = { query: "tax return" }
    Assistant::Function::SearchFamilyFiles.any_instance.expects(:call).with(arguments.stringify_keys)
                                           .returns(success: true, results: [])

    with_mcp_env do
      perform_enqueued_jobs(only: Ai::ToolJob) do
        post "/mcp", params: jsonrpc_request("tools/call", { name: "search_family_files", arguments: }).to_json,
             headers: mcp_headers(@token)
      end
    end

    assert_response :ok
    result = JSON.parse(response.body)["result"]
    assert_not result["isError"]
    assert_equal({ "success" => true, "results" => [] }, JSON.parse(result["content"][0]["text"]))
  end

  test "tools/call hands AI work to the worker without calling a transport on the web thread" do
    use_ai_routes
    SidekiqHealth.stubs(:current).returns(stub(reason: nil))
    Ai::ToolJob.expects(:run)
               .with(Assistant::Function::SearchFamilyFiles, anything, anything)
               .returns({ "success" => true, "results" => [] })
    Ai::Transport.expects(:for).never

    with_mcp_env do
      post "/mcp", params: jsonrpc_request("tools/call", { name: "search_family_files", arguments: { query: "tax" } }).to_json,
           headers: mcp_headers(@token)
    end

    assert_response :ok
    assert_equal({ "success" => true, "results" => [] }, JSON.parse(JSON.parse(response.body)["result"]["content"][0]["text"]))
  end

  test "tools/call returns a busy tool error in the MCP envelope" do
    use_ai_routes
    SidekiqHealth.stubs(:current).returns(stub(reason: :ai_queues_not_polled))

    with_mcp_env do
      post "/mcp", params: jsonrpc_request("tools/call", { name: "search_family_files", arguments: { query: "tax" } }).to_json,
           headers: mcp_headers(@token)
    end

    assert_response :ok
    result = JSON.parse(response.body)["result"]
    assert result["isError"]
    answer = JSON.parse(result["content"][0]["text"])
    assert_equal "busy", answer["error"]
    assert_match(/try again/i, answer["message"])
  end

  test "tools/call rejects a preview tool for a user without preview features" do
    Usage.expects(:capture).with("mcp_call_served_daily").never
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => false))

    with_mcp_env do
      post "/mcp", params: jsonrpc_request("tools/call", { name: "list_account_statements", arguments: {} }, id: 42).to_json,
           headers: mcp_headers(@token)

      assert_response :ok
      body = JSON.parse(response.body)
      assert_equal(-32602, body["error"]["code"])
      assert_includes body["error"]["message"], "list_account_statements"
    end
  end

  test "tools/call creates a rule for an admin" do
    with_mcp_env do
      assert_difference "Rule.count", 1 do
        post "/mcp", params: jsonrpc_request("tools/call", { name: "create_rule", arguments: rule_arguments }, id: 7).to_json,
             headers: mcp_headers(@token)
      end

      assert_response :ok
      assert_nil JSON.parse(response.body)["error"]
    end
  end

  test "tools/call rejects create_rule for a guest" do
    with_guest_mcp_env do
      assert_no_difference "Rule.count" do
        post "/mcp", params: jsonrpc_request("tools/call", { name: "create_rule", arguments: rule_arguments }, id: 7).to_json,
             headers: mcp_headers(@token)
      end

      assert_response :ok
      assert_equal(-32602, JSON.parse(response.body)["error"]["code"])
    end
  end

  test "tools/call rejects apply_rule for a guest" do
    # The rule matches a transaction the guest can see, so the preview lists
    # it and issues a token, and one in an account the guest cannot reach,
    # whose category would change if the apply ran.
    shared = accounts(:credit_card)
    shared.account_shares.create!(user: family_guest, permission: "read_only")
    hidden = accounts(:depository)
    assert_not Account.accessible_by(family_guest).exists?(hidden.id)
    create_transaction(account: shared, name: "Guest reach coffee")
    hidden_entry = create_transaction(account: hidden, name: "Guest reach coffee", category: categories(:food_and_drink))
    target = @user.family.categories.create!(name: "Guest rule target")

    rule = @user.family.rules.create!(
      resource_type: "transaction",
      conditions_attributes: [ { condition_type: "transaction_name", operator: "like", value: "Guest reach coffee" } ],
      actions_attributes: [ { action_type: "set_transaction_category", value: target.id } ]
    )
    # Preview tokens are bound to the user who previewed, so the guest needs its
    # own. It is issued directly because MCP does not offer preview_rule to a
    # guest.
    token = Assistant::Function::PreviewRule.new(family_guest).call("rule_id" => rule.id)[:preview][:preview_token]
    assert token, "a preview of a saved rule should issue a token"

    with_guest_mcp_env do
      perform_enqueued_jobs(only: RuleJob) do
        post "/mcp", params: jsonrpc_request("tools/call", { name: "apply_rule", arguments: { rule_id: rule.id, preview_token: token } }, id: 8).to_json,
             headers: mcp_headers(@token)
      end

      assert_response :ok
      assert_equal categories(:food_and_drink).id, hidden_entry.transaction.reload.category_id, "apply_rule recategorised a transaction the guest cannot reach"
      assert_not rule.reload.active, "apply_rule activated the rule for a guest"
      assert_equal(-32602, JSON.parse(response.body).dig("error", "code"))
    end
  end

  test "tools/call returns error for unknown tool with request id preserved" do
    Usage.expects(:capture).with("mcp_call_served_daily").never
    with_mcp_env do
      post "/mcp", params: jsonrpc_request("tools/call", { name: "nonexistent_tool", arguments: {} }, id: 99).to_json,
           headers: mcp_headers(@token)

      assert_response :ok
      body = JSON.parse(response.body)
      assert_equal(-32602, body["error"]["code"])
      assert_includes body["error"]["message"], "nonexistent_tool"
      assert_equal 99, body["id"], "Error response must echo the request id"
    end
  end

  test "tools/call executes get_balance_sheet" do
    Usage.expects(:capture).with("mcp_call_served_daily").once
    with_mcp_env do
      post "/mcp", params: jsonrpc_request("tools/call", {
        name: "get_balance_sheet",
        arguments: {}
      }).to_json, headers: mcp_headers(@token)

      assert_response :ok
      body = JSON.parse(response.body)
      result = body["result"]

      assert_kind_of Array, result["content"]
      assert_equal "text", result["content"][0]["type"]

      # The text field should be valid JSON
      inner = JSON.parse(result["content"][0]["text"])
      assert inner.key?("net_worth") || inner.key?("error"),
             "Expected balance sheet data or error, got: #{inner.keys}"
    end
  end

  # A vault payload is richer than the other tools' output — nested account hashes,
  # BigDecimal balances, dates, a `.compact`ed hash — so these exercise a real
  # record all the way out through tools/call's JSON envelope, rather than
  # trusting that the unit-tested return value serializes cleanly.
  test "tools/call round-trips a real vault payload through list_account_statements" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    statement = AccountStatement.create_from_upload!(
      family: @user.family,
      account: accounts(:depository),
      file: uploaded_file(filename: "statement.csv", content_type: "text/csv", content: "date,amount\n2024-01-01,1\n")
    )

    with_mcp_env do
      post "/mcp", params: jsonrpc_request("tools/call", {
        name: "list_account_statements",
        arguments: {}
      }).to_json, headers: mcp_headers(@token)

      assert_response :ok
      result = JSON.parse(response.body)["result"]
      assert_not result["isError"], "vault payload should not surface as a tool error"

      inner = JSON.parse(result["content"][0]["text"])
      assert inner["success"]

      payload = inner["statements"].find { |s| s["id"] == statement.id }
      assert_not_nil payload, "expected the created statement in the response"
      assert_equal statement.content_sha256, payload["content_sha256"]
      assert_equal accounts(:depository).id, payload.dig("account", "id")
    end
  end

  test "tools/call round-trips an upload through upload_account_statement" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    content = "date,amount\n2024-02-01,7\n"

    with_mcp_env do
      assert_difference "AccountStatement.count", 1 do
        post "/mcp", params: jsonrpc_request("tools/call", {
          name: "upload_account_statement",
          arguments: { filename: "uploaded.csv", content_base64: Base64.strict_encode64(content) }
        }).to_json, headers: mcp_headers(@token)
      end

      assert_response :ok
      result = JSON.parse(response.body)["result"]
      assert_not result["isError"]

      inner = JSON.parse(result["content"][0]["text"])
      assert inner["success"]
      assert_not inner["duplicate"]
      assert_equal Digest::SHA256.hexdigest(content), inner.dig("statement", "content_sha256")
    end
  end

  test "tools/call executes update_transaction" do
    with_mcp_env do
      transaction = transactions(:one)
      category = categories(:subcategory)

      post "/mcp", params: jsonrpc_request("tools/call", {
        name: "update_transaction",
        arguments: {
          id: transaction.id,
          category_id: category.id,
          notes: "Updated through MCP"
        }
      }).to_json, headers: mcp_headers(@token)

      assert_response :ok
      body = JSON.parse(response.body)
      result = body["result"]
      inner = JSON.parse(result["content"][0]["text"])

      assert_equal true, inner["success"]
      assert_equal category.id, transaction.reload.category_id
      assert_equal "Updated through MCP", transaction.entry.notes
    end
  end

  test "tools/call executes update_budget" do
    with_mcp_env do
      budget = budgets(:one)

      post "/mcp", params: jsonrpc_request("tools/call", {
        name: "update_budget",
        arguments: {
          budgeted_spending: 6200,
          expected_income: 8800
        }
      }).to_json, headers: mcp_headers(@token)

      assert_response :ok
      body = JSON.parse(response.body)
      result = body["result"]
      inner = JSON.parse(result["content"][0]["text"])

      assert_equal true, inner["success"]
      budget.reload
      assert_equal 6200, budget.budgeted_spending
      assert_equal 8800, budget.expected_income
    end
  end

  test "tools/call runs in the family's time zone" do
    @user.family.update!(timezone: "America/Los_Angeles")

    # 03:00 UTC on December 1st is still November 30th in Los Angeles.
    travel_to Time.utc(2026, 12, 1, 3) do
      with_mcp_env do
        post "/mcp", params: jsonrpc_request("tools/call", {
          name: "get_budget",
          arguments: {}
        }).to_json, headers: mcp_headers(@token)

        assert_response :ok
        inner = JSON.parse(JSON.parse(response.body).dig("result", "content", 0, "text"))
        assert_equal "2026-11-01", inner["months"].last.dig("period", "start_date")
      end
    end
  end

  test "tools/call answers in the user's saved locale" do
    @user.update!(locale: "es")

    with_mcp_env do
      post "/mcp", params: jsonrpc_request("tools/call", {
        name: "create_tag",
        arguments: { name: tags(:one).name }
      }).to_json, headers: mcp_headers(@token)

      assert_response :ok
      inner = JSON.parse(JSON.parse(response.body).dig("result", "content", 0, "text"))
      assert_equal "validation_failed", inner["error"]
      assert_includes inner["message"], I18n.t("errors.messages.taken", locale: :es)
    end
  end

  test "tools/call applies Accept-Language to the response without saving it to the user" do
    assert_nil @user.locale

    with_mcp_env do
      post "/mcp", params: jsonrpc_request("tools/call", {
        name: "create_tag",
        arguments: { name: tags(:one).name }
      }).to_json, headers: mcp_headers(@token).merge("Accept-Language" => "es-ES,es;q=0.9")

      assert_response :ok
      inner = JSON.parse(JSON.parse(response.body).dig("result", "content", 0, "text"))
      assert_includes inner["message"], I18n.t("errors.messages.taken", locale: :es)
      assert_nil @user.reload.locale
    end
  end

  test "tools/call wraps function errors as isError response" do
    Usage.expects(:capture).with("mcp_call_served_daily").once
    with_mcp_env do
      # Force a function error by stubbing
      Assistant::Function::GetBalanceSheet.any_instance.stubs(:call).raises(StandardError, "test error")

      post "/mcp", params: jsonrpc_request("tools/call", {
        name: "get_balance_sheet",
        arguments: {}
      }).to_json, headers: mcp_headers(@token)

      assert_response :ok
      body = JSON.parse(response.body)
      result = body["result"]

      assert result["isError"], "Expected isError to be true"
      inner = JSON.parse(result["content"][0]["text"])

      # The raised text is written for a log, not for an external client: a
      # RecordNotFound carries the access-control SQL and a range error carries
      # the column definition. The client learns which tool failed; the detail
      # stays server-side.
      assert_equal "The tool failed to run", inner["error"]
      assert_equal "get_balance_sheet", inner["tool"]
      assert_no_match(/test error/, response.body)
    end
  end

  # -- Daily usage --

  test "OAuth-authenticated tools/call records daily usage without tool metadata" do
    app = Doorkeeper::Application.create!(
      name: "Test MCP Usage Client",
      redirect_uri: "https://claude.ai/callback",
      confidential: false
    )
    token = Doorkeeper::AccessToken.create!( # pipelock:ignore
      application: app,
      resource_owner_id: @user.id,
      scopes: "mcp:read_write",
      expires_in: 1.year
    )
    Usage.expects(:capture).with("mcp_call_served_daily").once
    Assistant::Function::GetBalanceSheet.any_instance.expects(:call).with({}).returns({ success: true })

    post "/mcp", params: jsonrpc_request("tools/call", { name: "get_balance_sheet", arguments: {} }).to_json,
         headers: mcp_headers(token.token)

    assert_response :ok
    result = JSON.parse(response.body)["result"]
    assert_equal true, JSON.parse(result["content"][0]["text"])["success"]
  end

  test "protocol messages and rejected calls do not record daily MCP usage" do
    Usage.expects(:capture).with("mcp_call_served_daily").never
    call = jsonrpc_request("tools/call", { name: "get_balance_sheet", arguments: {} }).to_json

    with_mcp_env do
      [ "initialize", "ping", "tools/list" ].each do |method|
        post "/mcp", params: jsonrpc_request(method).to_json, headers: mcp_headers(@token)
        assert_response :ok
      end

      post "/mcp", params: call, headers: mcp_headers("wrong-token")
      assert_response :unauthorized

      post "/mcp", params: call, headers: mcp_headers(@token).merge("Mcp-Protocol-Version" => "2099-01-01")
      assert_response :bad_request

      post "/mcp", params: call, headers: mcp_headers(@token).merge("Mcp-Session-Id" => SecureRandom.uuid)
      assert_response :not_found
    end
  end

  # -- Session isolation --

  test "does not persist sessions or inherit impersonation state" do
    with_mcp_env do
      assert_no_difference "Session.count" do
        post "/mcp", params: jsonrpc_request("initialize").to_json,
             headers: mcp_headers(@token)
      end

      assert_response :ok
    end
  end

  test "tools/call create_goal does not link another member's private account" do
    @user = users(:family_member)
    hidden = accounts(:connected)

    with_mcp_env do
      assert_no_difference "GoalAccount.count" do
        post "/mcp", params: jsonrpc_request("tools/call", {
          name: "create_goal",
          arguments: { name: "X", target_amount: 100, linked_account_names: [ hidden.name ], earmarks: { hidden.name => 50 } }
        }).to_json, headers: mcp_headers(@token)
      end

      assert_response :ok
      result = JSON.parse(JSON.parse(response.body).dig("result", "content", 0, "text"))
      assert_equal "unknown_accounts", result["error"]
      assert_not_includes result["available_accounts"].map { |a| a["name"] }, hidden.name
    end
  end

  test "tools/call import_bank_statement offers and accepts only accounts the user can write to" do
    use_ai_routes
    SidekiqHealth.stubs(:current).returns(stub(reason: nil))
    @user = users(:family_member)
    pdf_import = PdfImport.create!(family: @user.family, document_type: "bank_statement")
    Provider::Registry.expects(:preferred_llm_provider).never

    with_mcp_env do
      perform_enqueued_jobs(only: Ai::ToolJob) do
        post "/mcp", params: jsonrpc_request("tools/call", { name: "import_bank_statement", arguments: { pdf_import_id: pdf_import.id } }).to_json,
             headers: mcp_headers(@token)
      end
      listed = JSON.parse(JSON.parse(response.body).dig("result", "content", 0, "text"))
      assert_equal "account_required", listed["error"]
      assert_not_includes listed["available_accounts"].map { |a| a["id"] }, accounts(:connected).id

      assert_no_difference "Import.count" do
        perform_enqueued_jobs(only: Ai::ToolJob) do
          post "/mcp", params: jsonrpc_request("tools/call", { name: "import_bank_statement", arguments: { pdf_import_id: pdf_import.id, account_id: accounts(:connected).id } }).to_json,
               headers: mcp_headers(@token)
        end
      end
      refused = JSON.parse(JSON.parse(response.body).dig("result", "content", 0, "text"))
      assert_equal "account_not_found", refused["error"]
    end
  end

  # -- JSON-RPC id preservation --

  test "preserves request id in successful response" do
    with_mcp_env do
      post "/mcp", params: jsonrpc_request("initialize", {}, id: 42).to_json,
           headers: mcp_headers(@token)

      assert_response :ok
      body = JSON.parse(response.body)
      assert_equal 42, body["id"]
    end
  end

  test "preserves string request id" do
    with_mcp_env do
      post "/mcp", params: jsonrpc_request("initialize", {}, id: "req-abc-123").to_json,
           headers: mcp_headers(@token)

      assert_response :ok
      body = JSON.parse(response.body)
      assert_equal "req-abc-123", body["id"]
    end
  end

  test "refuses a dynamically registered MCP client's code exchanged with the wrong PKCE verifier" do
    app = register_mcp_client
    code = authorize_mcp_code(app, SecureRandom.urlsafe_base64(64))

    assert_no_difference -> { Doorkeeper::AccessToken.count } do
      post_authorization_code(app, code, code_verifier: SecureRandom.urlsafe_base64(64))
    end

    assert_response :bad_request
    assert_equal "invalid_grant", JSON.parse(response.body)["error"]
  end

  test "refuses a dynamically registered MCP client's code exchanged without a PKCE verifier" do
    app = register_mcp_client
    code = authorize_mcp_code(app, SecureRandom.urlsafe_base64(64))

    assert_no_difference -> { Doorkeeper::AccessToken.count } do
      post_authorization_code(app, code)
    end

    assert_response :bad_request
    assert_equal "invalid_request", JSON.parse(response.body)["error"]
  end

  test "rejects expired Doorkeeper token" do
    app = Doorkeeper::Application.create!(
      name: "Test MCP Client #{SecureRandom.hex(4)}",
      redirect_uri: "https://claude.ai/callback",
      confidential: false
    )
    token = Doorkeeper::AccessToken.create!( # pipelock:ignore
      application: app,
      resource_owner_id: @user.id,
      scopes: "read_write",
      expires_in: -1.second # already expired at creation time
    )

    post "/mcp", params: jsonrpc_request("initialize").to_json,
         headers: mcp_headers(token.token)

    assert_response :unauthorized
  end

  test "rejects a token issued to the mobile app" do
    token = issue_mobile_token(@user)

    post "/mcp", params: jsonrpc_request("initialize").to_json,
         headers: mcp_headers(token[:access_token])

    assert_response :unauthorized
  end

  test "rejects a mobile app token refreshed through the OAuth token endpoint" do
    token = issue_mobile_token(@user)

    post "/oauth/token", params: {
      grant_type: "refresh_token",
      client_id: MobileDevice.shared_oauth_application.uid,
      refresh_token: token[:refresh_token]
    }

    assert_response :success
    refreshed = JSON.parse(response.body)["access_token"]
    assert_nil Doorkeeper::AccessToken.by_token(refreshed).mobile_device_id,
      "Doorkeeper's refresh grant does not carry mobile_device_id over"

    post "/mcp", params: jsonrpc_request("initialize").to_json,
         headers: mcp_headers(refreshed)

    assert_response :unauthorized
  end

  test "rejects a mobile app token from a per-device client once the installation upgrades" do
    legacy_client = Doorkeeper::Application.create!(
      name: "Mobile App - test-device-#{SecureRandom.hex(4)}",
      redirect_uri: MobileDevice::CALLBACK_URL,
      scopes: "read_write",
      confidential: false
    )
    token = Doorkeeper::AccessToken.create!( # pipelock:ignore
      application: legacy_client,
      resource_owner_id: @user.id,
      scopes: "read_write",
      expires_in: 30.days.to_i,
      use_refresh_token: true
    )

    ActiveRecord::Migration.suppress_messages { RemoveLegacyMobileOauthApplications.new.up }

    post "/mcp", params: jsonrpc_request("initialize").to_json,
         headers: mcp_headers(token.plaintext_token)

    assert_response :unauthorized
  end

  test "rejects a Doorkeeper token revoked after its session started" do
    app = Doorkeeper::Application.create!(
      name: "Test MCP Client #{SecureRandom.hex(4)}",
      redirect_uri: "https://claude.ai/callback",
      confidential: false
    )
    token = Doorkeeper::AccessToken.create!( # pipelock:ignore
      application: app,
      resource_owner_id: @user.id,
      scopes: "mcp:read_write",
      expires_in: 1.year
    )

    with_mcp_cache do
      post "/mcp", params: jsonrpc_request("initialize").to_json, headers: mcp_headers(token.token)
      assert_response :ok
      session_id = response.headers["Mcp-Session-Id"]

      token.revoke

      post "/mcp", params: jsonrpc_request("tools/list").to_json,
           headers: mcp_headers(token.token).merge("Mcp-Protocol-Version" => MCP_PROTOCOL_VERSION, "Mcp-Session-Id" => session_id)
      assert_response :unauthorized
    end
  end

  private

    def register_mcp_client(scope: nil)
      post "/register",
        params: {
          client_name: "Claude",
          redirect_uris: [ "https://claude.ai/callback" ],
          grant_types: [ "authorization_code" ],
          response_types: [ "code" ],
          token_endpoint_auth_method: "none",
          scope: scope
        }.compact.to_json,
        headers: { "Content-Type" => "application/json" }

      assert_response :created
      Doorkeeper::Application.find_by!(uid: response.parsed_body.fetch("client_id"))
    end

    def authorize_mcp_client(app, expected_scope:, scope: nil)
      verifier = SecureRandom.urlsafe_base64(64)
      code = authorize_mcp_code(app, verifier, scope: scope)
      post_authorization_code(app, code, code_verifier: verifier)

      assert_response :success
      token_response = JSON.parse(response.body)
      assert_equal expected_scope, token_response["scope"]
      token_response.fetch("access_token")
    end

    def with_mcp_env(&block)
      with_env_overrides("MCP_API_TOKEN" => @token, "MCP_USER_EMAIL" => @user.email, &block) # pipelock:ignore
    end

    def create_oauth_token(scope:, user: @user) # pipelock:ignore
      app = Doorkeeper::Application.create!(
        name: "Test MCP Client #{SecureRandom.hex(4)}",
        redirect_uri: "https://claude.ai/callback",
        confidential: false
      )
      Doorkeeper::AccessToken.create!( # pipelock:ignore
        application: app,
        resource_owner_id: user.id,
        scopes: scope,
        expires_in: 1.year
      )
    end

    def with_guest_mcp_env(&block)
      with_env_overrides("MCP_API_TOKEN" => @token, "MCP_USER_EMAIL" => family_guest.email, &block) # pipelock:ignore
    end

    def rule_arguments
      {
        conditions: [ { condition_type: "transaction_name", operator: "like", value: "zxq" } ],
        actions: [ { action_type: "set_transaction_category", value: categories(:food_and_drink).id } ]
      }
    end

    def with_mcp_cache
      original_cache = Rails.cache
      Rails.cache = ActiveSupport::Cache::MemoryStore.new
      yield
    ensure
      Rails.cache = original_cache
    end



    def post_authorization_code(app, code, code_verifier: nil)
      post "/oauth/token", params: {
        grant_type: "authorization_code",
        client_id: app.uid,
        redirect_uri: app.redirect_uri,
        code: code,
        code_verifier: code_verifier
      }.compact
    end

    def mcp_headers(token)
      {
        "Content-Type" => "application/json",
        "Authorization" => "Bearer #{token}"
      }
    end

    def initialize_mcp_session
      post "/mcp", params: jsonrpc_request("initialize").to_json, headers: mcp_headers(@token)
      assert_response :ok
      response.headers["Mcp-Session-Id"]
    end

    def jsonrpc_request(method, params = {}, id: 1)
      { jsonrpc: "2.0", id: id, method: method, params: params }
    end

    def jsonrpc_notification(method, params = {})
      { jsonrpc: "2.0", method: method, params: params }
    end

    def assert_mcp_initialize_response(result)
      assert_equal MCP_PROTOCOL_VERSION, result["protocolVersion"]
      assert_match(/\A[0-9a-f-]{36}\z/, result["sessionId"])
      assert_equal MCP_PROTOCOL_VERSION, response.headers["Mcp-Protocol-Version"]
      assert_equal result["sessionId"], response.headers["Mcp-Session-Id"]
    end

    def issue_mobile_token(user)
      device = MobileDevice.create!(
        user: user,
        device_id: "test-device-#{SecureRandom.hex(4)}",
        device_name: "Test Phone",
        device_type: "ios"
      )
      device.issue_token!
    end

    def authorize_mcp_code(app, verifier, scope: nil)
      sign_in(@user)
      post "/oauth/authorize", params: {
        client_id: app.uid,
        redirect_uri: app.redirect_uri,
        response_type: "code",
        code_challenge: Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false),
        code_challenge_method: "S256",
        scope: scope
      }.compact

      assert_response :redirect
      code = Rack::Utils.parse_query(URI.parse(response.location).query)["code"]
      assert code.present?, "Authorization response should contain a code"
      code
    end
end
