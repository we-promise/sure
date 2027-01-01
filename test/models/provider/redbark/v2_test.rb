require "test_helper"

# Stubbed responses follow the Redbark v2 OpenAPI spec, https://api.redbark.com/v2/openapi.json,
# info.version 2026-10-01.wattle, fetched 2026-12-07 (sha256 4695a108a099cd9c...) and again
# 2026-12-21 (sha256 295903331249aea3..., republished under the same version; every field
# read here is unchanged): list
# envelopes { object, data, next_page_url, previous_page_url }, the Error envelope
# { error: { type, code, message, param, doc_url, request_id } } and /me's key.scopes and
# key.legacy. Every id, name and amount here is synthetic.
class Provider::Redbark::V2Test < ActiveSupport::TestCase
  BASE = "https://api.redbark.com/v2"
  UUID_A = "123e4567-e89b-42d3-a456-426614174000"
  ACCT_A = "acct_YQJpYwUy3rd7jMxOt7hQG"
  UUID_B = "00000000-0000-4000-8000-000000000001"
  ACCT_B = "acct_1VgEh72lXvTXkH"
  CONN_B = "conn_1VgEh72lXvTXkH"

  setup do
    @provider = Provider::Redbark::V2.new(api_key: "rbk_live_test")
    @provider.stubs(:sleep)
  end

  test "connects through the v1 client's connection adapter" do
    assert_equal Provider::Redbark.default_options.slice(:connection_adapter), Provider::Redbark::V2.default_options.slice(:connection_adapter)
  end

  test "every endpoint sends the pinned Redbark-Version header" do
    headers = { "Redbark-Version" => "2026-10-01.wattle", "Authorization" => "Bearer rbk_live_test" }
    stub_request(:get, "#{BASE}/me").with(headers: headers).to_return(json(me_body(%w[data:read connections:read])))
    stub_request(:get, "#{BASE}/accounts?limit=100").with(headers: headers).to_return(json(list([])))
    stub_request(:get, "#{BASE}/connections?limit=100").with(headers: headers).to_return(json(list([])))
    stub_request(:get, "#{BASE}/balances?limit=100&account=#{ACCT_A}").with(headers: headers).to_return(json(list([])))
    stub_request(:get, "#{BASE}/transactions?limit=100&account=#{ACCT_A}").with(headers: headers).to_return(json(list([])))

    @provider.verify_scopes!
    @provider.list_accounts
    @provider.list_connections
    @provider.get_balances(account_ids: [ UUID_A ])
    @provider.get_transactions(connection_id: UUID_B, account_id: UUID_A)

    assert_requested :get, /api\.redbark\.com\/v2/, times: 5
  end

  test "account details come back as v1 returned them, one request an account" do
    stub_request(:get, "#{BASE}/accounts/#{ACCT_A}/details").with(headers: { "Redbark-Version" => "2026-10-01.wattle" }).to_return(json({
      object: "account_details", account: ACCT_A, product_name: "Home Loan", deposit_rate: nil, deposit_rates: [], lending_rate: nil,
      lending_rates: [ { rate_type: "VARIABLE", rate: "0.0675", tiers: [ { unit_of_measure: "DOLLAR", minimum_value: 0, maximum_value: 500_000.5 } ] } ],
      fees: [], features: [], loan_details: { original_start_date: "2020-01-31", loan_end_date: "2050-01-31", original_loan_amount: "400000.00" }, livemode: true
    }))
    stub_request(:get, "#{BASE}/accounts/#{ACCT_B}/details").to_return(json({ object: "account_details", account: ACCT_B, product_name: "Card" }))

    loan, card = @provider.get_account_details(account_ids: [ UUID_A, UUID_B, UUID_A, nil ])

    assert_equal UUID_A, loan[:accountId]
    assert_equal [ { rateType: "VARIABLE", rate: "0.0675", tiers: [ { unitOfMeasure: "DOLLAR", minimumValue: 0, maximumValue: 500_000.5 } ] } ], loan[:lendingRates]
    assert_equal({ originalStartDate: "2020-01-31", loanEndDate: "2050-01-31", originalLoanAmount: "400000.00" }, loan[:loanDetails])
    assert_equal({ accountId: UUID_B, productName: "Card" }, card)
    assert_requested :get, "#{BASE}/accounts/#{ACCT_A}/details", times: 1
  end

  # The limit on transaction requests is a minute long, more than the retries wait.
  test "a transaction page waits as long as Redbark asks" do
    [ [ 429, "rate_limit_exceeded", 42 ], [ 503, "provider_wait", 60 ] ].each do |status, code, wait|
      WebMock.reset!
      stub_request(:get, %r{#{BASE}/transactions}).to_return(json(error_body(code), status: status, headers: { "Retry-After" => wait.to_s }), json(list([])))
      @provider.expects(:sleep).with(wait)

      assert_empty @provider.get_transactions(connection_id: UUID_B, account_id: UUID_A)
    end
  end

  test "account details wait as long as Redbark asks" do
    stub_request(:get, %r{#{BASE}/accounts/.+/details}).to_return(
      json(error_body("rate_limit_exceeded"), status: 429, headers: { "Retry-After" => "42" }), json(error_body("not_supported"), status: 400))
    @provider.expects(:sleep).with(42)

    assert_empty @provider.get_account_details(account_ids: [ UUID_A ])
  end

  test "balances wait as long as Redbark asks" do
    stub_request(:get, %r{#{BASE}/balances}).to_return(json(error_body("rate_limit_exceeded"), status: 429, headers: { "Retry-After" => "42" }), json(list([])))
    @provider.expects(:sleep).with(42)

    assert_empty @provider.get_balances(account_ids: [ UUID_A ])
  end

  test "a wait of more than a minute is left to the next sync" do
    stub_request(:get, %r{#{BASE}/transactions}).to_return(json(error_body("upstream_rate_limited"), status: 429, headers: { "Retry-After" => "61" }))
    @provider.expects(:sleep).never

    assert_raises(Provider::Redbark::RateLimitError) { @provider.get_transactions(connection_id: UUID_B, account_id: UUID_A) }
    assert_requested :get, %r{#{BASE}/transactions}, times: 1
  end

  # Setup lists accounts while someone waits for the page.
  test "listing accounts keeps its short retries whatever Redbark asks" do
    stub_request(:get, %r{#{BASE}/accounts}).to_return(json(error_body("rate_limit_exceeded"), status: 429, headers: { "Retry-After" => "42" }), json(list([])))
    @provider.expects(:sleep).with { |delay| delay < 3 }

    assert_empty @provider.list_accounts
  end

  test "a window Redbark can't finish searching is split like a truncated one" do
    stub_request(:get, %r{#{BASE}/transactions}).with(query: hash_including("from" => "2026-01-01", "to" => "2026-01-04")).to_return(json(error_body("transaction_search_incomplete"), status: 400))
    first = stub_request(:get, %r{#{BASE}/transactions}).with(query: hash_including("from" => "2026-01-01", "to" => "2026-01-02")).to_return(json(list([])))
    second = stub_request(:get, %r{#{BASE}/transactions}).with(query: hash_including("from" => "2026-01-03", "to" => "2026-01-04")).to_return(json(list([])))

    @provider.get_transactions(connection_id: UUID_B, account_id: UUID_A, start_date: Date.new(2026, 1, 1), end_date: Date.new(2026, 1, 4), include_pending: true)

    assert_requested first
    assert_requested second
  end

  test "a write scope counts as the read scope it includes" do
    stub_request(:get, "#{BASE}/me").to_return(json(me_body(%w[data:read connections:write])))

    assert_nothing_raised { @provider.verify_scopes! }
  end

  # v1 left an account the bank reports no details for out of its answer.
  test "an account whose provider has no details is left out, another refusal is raised" do
    stub_request(:get, "#{BASE}/accounts/#{ACCT_A}/details").to_return(json(error_body("not_supported"), status: 400))
    stub_request(:get, "#{BASE}/accounts/#{ACCT_B}/details").to_return(json({ object: "account_details", account: ACCT_B }))
    assert_equal [ UUID_B ], @provider.get_account_details(account_ids: [ UUID_A, UUID_B ]).pluck(:accountId)

    stub_request(:get, "#{BASE}/accounts/#{ACCT_B}/details").to_return(json(error_body("wrong_endpoint_for_category"), status: 400))
    refused = assert_raises(Provider::Redbark::Error) { @provider.get_account_details(account_ids: [ UUID_A, UUID_B ]) }
    assert_equal :bad_request, refused.error_type
  end

  test "lists follow next_page_url, sending only the page token after the first call" do
    stub_request(:get, "#{BASE}/accounts?limit=100")
      .to_return(json(list([ account(ACCT_A, CONN_B) ], next_page: "tok2")))
    stub_request(:get, "#{BASE}/accounts?page=tok2")
      .to_return(json(list([], next_page: "tok3")))
    stub_request(:get, "#{BASE}/accounts?page=tok3")
      .to_return(json(list([ account(ACCT_B, CONN_B) ])))

    assert_equal [ UUID_A, UUID_B ], @provider.list_accounts.map { |a| a[:id] }
    assert_requested :get, "#{BASE}/accounts?page=tok3", times: 1
  end

  test "connections paginate and decode their ids" do
    stub_request(:get, "#{BASE}/connections?limit=100")
      .to_return(json(list([ { id: CONN_B, provider: "fiskil", category: "banking", institution: { id: "inst_fk_test", name: "Test Bank", logo: nil }, status: "active" } ], next_page: "tok2")))
    stub_request(:get, "#{BASE}/connections?page=tok2")
      .to_return(json(list([ { id: "conn_YQJpYwUy3rd7jMxOt7hQG", provider: "fiskil", category: "brokerage", institution: { id: "inst_fk_test", name: "Test Bank", logo: nil }, status: "active" } ])))

    assert_equal [ UUID_B, UUID_A ], @provider.list_connections.map { |c| c[:id] }
  end

  test "a connection whose id does not decode is dropped with a warning naming it" do
    stub_request(:get, "#{BASE}/connections?limit=100")
      .to_return(json(list([
        { id: CONN_B, provider: "fiskil", category: "banking", institution: { id: "inst_fk_test", name: "Test Bank", logo: nil }, status: "active" },
        { id: "conn_not-base62", provider: "fiskil", category: "banking", institution: { id: "inst_fk_test", name: "Test Bank", logo: nil }, status: "active" }
      ])))
    Rails.logger.expects(:warn).with(regexp_matches(/connection id did not decode: "conn_not-base62"/)).once

    assert_equal [ UUID_B ], @provider.list_connections.map { |c| c[:id] }
  end

  test "a repeated page token raises instead of looping" do
    stub_request(:get, "#{BASE}/accounts?limit=100").to_return(json(list([], next_page: "tok2")))
    stub_request(:get, "#{BASE}/accounts?page=tok2").to_return(json(list([], next_page: "tok2")))

    error = assert_raises(Provider::Redbark::Error) { @provider.list_accounts }
    assert_equal :pagination_loop, error.error_type
  end

  test "pagination stops at the page cap" do
    stub_request(:get, "#{BASE}/accounts?limit=100").to_return(json(list([], next_page: "tok0")))
    stub_request(:get, %r{\A#{BASE}/accounts\?page=tok\d+\z}).to_return do |request|
      json(list([], next_page: "tok#{request.uri.query[/\d+/].to_i + 1}"))
    end

    error = assert_raises(Provider::Redbark::Error) { @provider.list_accounts }
    assert_equal :too_many_pages, error.error_type
    assert_requested :get, %r{api\.redbark\.com/v2/accounts}, times: Provider::Redbark::V2::MAX_PAGES
  end

  # A dropped row would leave a partial list for the importer to prune against.
  test "list_accounts raises when an account id does not round-trip" do
    stub_request(:get, "#{BASE}/accounts?limit=100")
      .to_return(json(list([ account("acct_0YQJpYwUy3rd7jMxOt7hQG", CONN_B), account(ACCT_B, CONN_B) ])))

    error = assert_raises(Provider::Redbark::Error) { @provider.list_accounts }
    assert_equal :invalid_response, error.error_type
    assert_includes error.message, "acct_0YQJpYwUy3rd7jMxOt7hQG"
  end

  test "list_accounts raises when a connection id does not round-trip" do
    stub_request(:get, "#{BASE}/accounts?limit=100")
      .to_return(json(list([ account(ACCT_B, "conn_0YQJpYwUy3rd7jMxOt7hQG"), account(ACCT_A, CONN_B) ])))

    error = assert_raises(Provider::Redbark::Error) { @provider.list_accounts }
    assert_equal :invalid_response, error.error_type
  end

  test "transactions send the encoded account and the window, and come back normalised" do
    stub_request(:get, "#{BASE}/transactions?limit=100&account=#{ACCT_A}&from=2026-01-01&to=2026-01-31&include_pending=true")
      .to_return(json(list([ { id: "txn_fk_bank_tx_0001", account: ACCT_A, status: "posted", date: "2026-01-02", description: "COFFEE", amount: { amount: -450, currency: "aud" }, direction: "debit" } ])))

    rows = @provider.get_transactions(
      connection_id: UUID_B, account_id: UUID_A,
      start_date: Date.new(2026, 1, 1), end_date: Date.new(2026, 1, 31), include_pending: true
    )

    assert_equal [ [ "bank_tx_0001", UUID_A, "-4.50" ] ], rows.map { |t| t.values_at(:id, :accountId, :amount) }
  end

  test "a truncated transaction window is halved and the halves merged" do
    stub_request(:get, "#{BASE}/transactions?limit=100&account=#{ACCT_A}&from=2026-01-01&to=2026-01-31")
      .to_return(json(list([ transaction("txn_fk_t1") ], next_page: "tok2"), headers: { "X-Redbark-Truncated" => "true" }))
    stub_request(:get, "#{BASE}/transactions?limit=100&account=#{ACCT_A}&from=2026-01-01&to=2026-01-16")
      .to_return(json(list([ transaction("txn_fk_t1"), transaction("txn_fk_t2") ])))
    stub_request(:get, "#{BASE}/transactions?limit=100&account=#{ACCT_A}&from=2026-01-17&to=2026-01-31")
      .to_return(json(list([ transaction("txn_fk_t2"), transaction("txn_fk_t3") ])))

    rows = @provider.get_transactions(connection_id: UUID_B, account_id: UUID_A, start_date: Date.new(2026, 1, 1), end_date: Date.new(2026, 1, 31))

    assert_equal %w[t1 t2 t3], rows.map { |t| t[:id] }
  end

  test "a truncated transaction window raises once it cannot be narrowed" do
    stub_request(:get, "#{BASE}/transactions?limit=100&account=#{ACCT_A}")
      .to_return(json(list([], next_page: "tok2"), headers: { "X-Redbark-Truncated" => "true" }))
    stub_request(:get, %r{\A#{BASE}/transactions\?account=#{ACCT_A}&from=2026-01-0[1-2]&limit=100&to=2026-01-0[1-2]\z})
      .to_return(json(list([], next_page: "tok2"), headers: { "X-Redbark-Truncated" => "true" }))

    [ [ nil, nil ], [ Date.new(2026, 1, 1), Date.new(2026, 1, 2) ] ].each do |from, to|
      error = assert_raises(Provider::Redbark::Error) { @provider.get_transactions(connection_id: UUID_B, account_id: UUID_A, start_date: from, end_date: to) }
      assert_equal :truncated, error.error_type
    end
    assert_requested :get, %r{from=2026-01-01&limit=100&to=2026-01-01\z}, times: 1
  end

  test "a truncated connection list raises like the account list" do
    stub_request(:get, "#{BASE}/connections?limit=100")
      .to_return(json(list([], next_page: "tok2"), headers: { "X-Redbark-Truncated" => "true" }))

    error = assert_raises(Provider::Redbark::Error) { @provider.list_connections }
    assert_equal :truncated, error.error_type
  end

  test "a stored account id that is not a UUID raises a bad request the importer can fall back from" do
    [
      -> { @provider.get_transactions(connection_id: UUID_B, account_id: "acc_legacy") },
      -> { @provider.get_balances(account_ids: [ UUID_A, "acc_legacy" ]) }
    ].each do |call|
      error = assert_raises(Provider::Redbark::Error) { call.call }
      assert_equal :bad_request, error.error_type
    end
    assert_not_requested :get, /api\.redbark\.com/
  end

  test "a success response that is not JSON raises an unknown error" do
    stub_request(:get, "#{BASE}/accounts?limit=100").to_return(status: 200, body: "<html>maintenance</html>")

    error = assert_raises(Provider::Redbark::Error) { @provider.list_accounts }
    assert_equal :unknown, error.error_type
  end

  test "an error body without the envelope still maps by status" do
    { 503 => [ "[]", Provider::Redbark::ServerError ], 400 => [ { error: "oops" }.to_json, Provider::Redbark::Error ], 404 => [ "\"gone\"", Provider::Redbark::Error ] }.each do |status, (body, klass)|
      WebMock.reset!
      stub_request(:get, "#{BASE}/accounts?limit=100").to_return(status: status, body: body)

      error = assert_raises(Provider::Redbark::Error) { @provider.list_accounts }
      assert_equal klass, error.class, status
      assert_includes error.message, status.to_s
    end
  end

  test "balances repeat the account parameter and decode the account back" do
    stub_request(:get, "#{BASE}/balances?limit=100&account=#{ACCT_A}&account=#{ACCT_B}")
      .to_return(json(list([
        { account: ACCT_A, current: { amount: -125_000, currency: "aud" }, available: nil, currency: "aud" },
        { account: ACCT_B, current: { amount: 500, currency: "aud" }, available: nil, currency: "aud" }
      ])))

    balances = @provider.get_balances(account_ids: [ UUID_A, UUID_B ])

    assert_equal [ [ UUID_A, "-1250.00" ], [ UUID_B, "5.00" ] ], balances.map { |b| b.values_at(:accountId, :currentBalance) }
  end

  test "error envelopes map onto the existing exception classes" do
    {
      [ 401, "api_key_invalid" ] => [ Provider::Redbark::AuthenticationError, :unauthorized ],
      [ 403, "insufficient_scope" ] => [ Provider::Redbark::AuthenticationError, :access_forbidden ],
      [ 400, "version_unknown" ] => [ Provider::Redbark::ConfigurationError, :version_unknown ],
      [ 400, "from_too_old" ] => [ Provider::Redbark::Error, :bad_request ],
      [ 404, "account_unavailable" ] => [ Provider::Redbark::Error, :not_found ],
      [ 424, "upstream_auth_failed" ] => [ Provider::Redbark::Error, :upstream_error ],
      [ 429, "rate_limit_exceeded" ] => [ Provider::Redbark::RateLimitError, :rate_limited ],
      [ 503, "service_unavailable" ] => [ Provider::Redbark::ServerError, :server_error ]
    }.each do |(status, code), (klass, error_type)|
      WebMock.reset!
      stub_request(:get, "#{BASE}/accounts?limit=100").to_return(json(error_body(code), status: status))

      error = assert_raises(Provider::Redbark::Error, code) { @provider.list_accounts }
      assert_equal klass, error.class, code
      assert_equal error_type, error.error_type, code
      assert_includes error.message, code
      assert_includes error.message, "req_test_1", code
    end
  end

  test "verify_scopes! accepts a key with the required scopes or a legacy key" do
    stub_request(:get, "#{BASE}/me").to_return(json(me_body(%w[data:read connections:read])))
    assert_nothing_raised { @provider.verify_scopes! }

    stub_request(:get, "#{BASE}/me").to_return(json(me_body([], legacy: true)))
    assert_nothing_raised { @provider.verify_scopes! }
  end

  test "verify_scopes! names the scopes a key is missing" do
    stub_request(:get, "#{BASE}/me").to_return(json(me_body(%w[connections:read])))

    error = assert_raises(Provider::Redbark::AuthenticationError) { @provider.verify_scopes! }
    assert_equal :insufficient_scope, error.error_type
    assert_includes error.message, "data:read"
    assert_not_includes error.message, "connections:read"
  end

  private

    def json(body, status: 200, headers: {})
      { status: status, headers: { "Content-Type" => "application/json" }.merge(headers), body: body.to_json }
    end

    def list(data, next_page: nil)
      {
        object: "list", data: data, previous_page_url: nil,
        next_page_url: next_page && "#{BASE}/accounts?page=#{next_page}"
      }
    end

    def account(id, connection)
      {
        id: id, object: "account_item", connection: connection, provider: "fiskil", category: "banking",
        name: "Everyday", type: "transaction", institution: { id: "inst_fk_test", name: "Test Bank", logo: nil },
        account_number: "1234", currency: "aud", status: "available"
      }
    end

    def transaction(id)
      { id: id, account: ACCT_A, status: "posted", date: "2026-01-02", description: "COFFEE", amount: { amount: -450, currency: "aud" }, direction: "debit" }
    end

    def me_body(scopes, legacy: false)
      { object: "account", api_version: "2026-10-01.wattle", key: { id: "key_test", name: "Sure", scopes: scopes, legacy: legacy } }
    end

    def error_body(code)
      { error: { type: "invalid_request_error", code: code, message: "Synthetic #{code}", param: nil, doc_url: "https://redbark.com/docs", request_id: "req_test_1" } }
    end
end
