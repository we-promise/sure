# frozen_string_literal: true

require "test_helper"
require "support/pluggy_helpers"

# Tests for the Pluggy SDK foundation: cached API key (2h, mutex-guarded),
# X-API-KEY auth headers, typed errors, and the 401 -> force-refresh -> retry seam.
#
# NOTE: this repo's test env uses `:null_store` (config/environments/test.rb:32),
# so caching tests swap Rails.cache to MemoryStore in setup and restore it in
# teardown (same pattern as api/v1/auth_controller_test.rb). The mocha sequencing
# below uses the idiom from test/models/assistant_test.rb
# (sequence("name") + .expects(:m).in_sequence(seq).returns(...)).
class Provider::PluggyTest < ActiveSupport::TestCase
  include PluggyHelpers

  def setup
    @original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
  end

  def teardown
    Rails.cache = @original_cache
  end

  test "a base URL that is not HTTPS is refused unless it is on this machine" do
    configured = Rails.configuration.x.pluggy.base_url
    Rails.configuration.x.pluggy.base_url = "http://pluggy.example.com"
    assert_raises(Provider::Pluggy::ConfigurationError) { Provider::Pluggy.base_url }

    Rails.configuration.x.pluggy.base_url = "http://localhost:4010"
    assert_equal "http://localhost:4010", Provider::Pluggy.base_url
  ensure
    Rails.configuration.x.pluggy.base_url = configured
  end

  test "auth_headers uses X-API-KEY not Bearer" do
    h = Provider::Pluggy.auth_headers(api_key: "abc")
    assert_equal "abc", h["X-API-KEY"]
    assert_nil h["Authorization"]
    assert_equal "application/json", h["Content-Type"]
  end

  test "api_key is cached by credential fingerprint for 2h" do
    Rails.cache.clear
    Provider::Pluggy.expects(:post).with { |path, _opts| path.end_with?("/auth") }.returns(stub_pluggy_response(code: 200, body: { apiKey: "key1" })).once
    first = Provider::Pluggy.api_key(client_id: "c", client_secret: "s")
    second = Provider::Pluggy.api_key(client_id: "c", client_secret: "s")
    assert_equal "key1", first
    assert_equal "key1", second
  end

  test "api_key force: true re-auths" do
    Rails.cache.clear
    Provider::Pluggy.stubs(:post).returns(stub_pluggy_response(code: 200, body: { apiKey: "k1" }), stub_pluggy_response(code: 200, body: { apiKey: "k2" }))
    assert_equal "k1", Provider::Pluggy.api_key(client_id: "c", client_secret: "s")
    assert_equal "k2", Provider::Pluggy.api_key(client_id: "c", client_secret: "s", force: true)
  end

  test "missing apiKey raises AuthenticationError" do
    Rails.cache.clear
    Provider::Pluggy.stubs(:post).returns(stub_pluggy_response(code: 200, body: {}))
    assert_raises(Provider::Pluggy::AuthenticationError) do
      Provider::Pluggy.api_key(client_id: "c", client_secret: "s")
    end
  end

  test "a 400 from /auth means Pluggy rejected the client id and secret" do
    Provider::Pluggy.expects(:post).with { |path, _opts| path.end_with?("/auth") }.returns(stub_pluggy_response(code: 400, body: { message: "Invalid credentials" })).once

    error = assert_raises(Provider::Pluggy::AuthenticationError) do
      Provider::Pluggy.api_key(client_id: "wrong", client_secret: "wrong")
    end
    assert_equal :invalid_credentials, error.error_type
  end

  test "an expired client secret is told apart from a wrong one" do
    Rails.cache.clear
    body = { message: "client secret expired", code: 401, codeDescription: "CLIENT_SECRET_EXPIRED", errorId: "e1" }
    Provider::Pluggy.expects(:post).with { |path, _opts| path.end_with?("/auth") }.returns(stub_pluggy_response(code: 401, body: body)).once

    error = assert_raises(Provider::Pluggy::AuthenticationError) do
      Provider::Pluggy.api_key(client_id: "c", client_secret: "old")
    end
    assert_equal :client_secret_expired, error.error_type
    assert_equal I18n.t("pluggy_items.api_errors.client_secret_expired"), error.message
  end

  test "a 401 for wrong client keys stays invalid credentials" do
    Rails.cache.clear
    body = { message: "client keys are invalid", code: 401, codeDescription: "CLIENT_KEYS_UNAUTHORIZED", errorId: "e2" }
    Provider::Pluggy.expects(:post).returns(stub_pluggy_response(code: 401, body: body)).once

    error = assert_raises(Provider::Pluggy::AuthenticationError) do
      Provider::Pluggy.api_key(client_id: "wrong", client_secret: "wrong")
    end
    assert_equal :invalid_credentials, error.error_type
  end

  test "send_with_auth retries once after a stale-key 401, force-refreshing the key" do
    Rails.cache.clear
    seq = sequence("stale-key 401 refresh retry")
    # Atom A: the initial request reuses the cached key WITHOUT a forced re-auth.
    Provider::Pluggy.expects(:api_key).in_sequence(seq).with(client_id: "c", client_secret: "s", force: false).returns("stale").once
    # First attempt 401s on the stale key.
    Provider::Pluggy.expects(:get).in_sequence(seq).returns(stub_pluggy_response(code: 401, body: {}))
    # Atom B: the retry MUST force a re-auth (refresh), never reuse the stale key.
    Provider::Pluggy.expects(:api_key).in_sequence(seq).with(client_id: "c", client_secret: "s", force: true).returns("fresh").once
    # Second attempt succeeds with the fresh key.
    Provider::Pluggy.expects(:get).in_sequence(seq).returns(stub_pluggy_response(code: 200, body: { ok: true }))
    result = Provider::Pluggy.send_with_auth(:get, "/accounts", client_id: "c", client_secret: "s", query: { itemId: "x" })
    assert_equal true, result[:ok]
  end

  test "an error's message is a translated sentence; Pluggy's response body goes to the log" do
    body = { code: 400, message: "accountId must be a UUID", details: [ { field: "accountId" } ] }
    Rails.logger.expects(:warn).with(regexp_matches(/accountId must be a UUID/))

    error = assert_raises(Provider::Pluggy::Error) do
      Provider::Pluggy.handle_response(stub_pluggy_response(code: 400, body: body))
    end

    assert_equal :bad_request, error.error_type
    assert_equal I18n.t("pluggy_items.api_errors.bad_request"), error.message
    assert_not_includes error.message, "UUID"
  end

  test "send_with_auth waits out a 429 for Retry-After seconds and sends the request again" do
    Provider::Pluggy.stubs(:api_key).returns("key")
    Provider::Pluggy.expects(:get).twice.returns(
      stub_pluggy_response(code: 429, body: { code: 429 }, headers: { "retry-after" => "7" }),
      stub_pluggy_response(code: 200, body: { ok: true })
    )
    Provider::Pluggy.expects(:wait_for_rate_limit).with(7).once

    result = Provider::Pluggy.send_with_auth(:get, "/accounts", client_id: "c", client_secret: "s")

    assert_equal true, result[:ok]
  end

  test "send_with_auth gives up on a 429 after its retries, waiting at most a minute" do
    Provider::Pluggy.stubs(:api_key).returns("key")
    Provider::Pluggy.expects(:get).times(Provider::Pluggy::RATE_LIMIT_RETRIES + 1)
      .returns(stub_pluggy_response(code: 429, body: { code: 429 }, headers: { "retry-after" => "3600" }))
    Provider::Pluggy.expects(:wait_for_rate_limit).with(60).times(Provider::Pluggy::RATE_LIMIT_RETRIES)

    error = assert_raises(Provider::Pluggy::Error) do
      Provider::Pluggy.send_with_auth(:get, "/accounts", client_id: "c", client_secret: "s")
    end
    assert_equal :rate_limited, error.error_type
  end

  test "send_with_auth does not repeat a rate-limited write" do
    Provider::Pluggy.stubs(:api_key).returns("key")
    Provider::Pluggy.expects(:post).once.returns(stub_pluggy_response(code: 429, body: { code: 429 }))
    Provider::Pluggy.expects(:wait_for_rate_limit).never

    assert_raises(Provider::Pluggy::Error) do
      Provider::Pluggy.send_with_auth(:post, "/connect_token", client_id: "c", client_secret: "s", body: "{}")
    end
  end

  # Task 3: connect_token + item lifecycle. Stubs return indifferent-access
  # hashes to mirror the real `parsed` contract (see pre-flight note in
  # .superpowers/sdd/progress.md); the get_item test asserts a symbol key.
  test "connect_token posts options and returns accessToken" do
    Provider::Pluggy.stubs(:send_with_auth).with(
      :post, "/connect_token",
      client_id: "c", client_secret: "s",
      body: (kind_of String)
    ).returns({ "accessToken" => "tok-123" }.with_indifferent_access)
    token = Provider::Pluggy.connect_token( # pipelock:ignore Credential in URL
      client_id: "c", client_secret: "s", client_user_id: "u1",
      redirect_url: "https://r"
    )
    assert_equal "tok-123", token
  end

  test "connect_token raises if accessToken blank" do
    Provider::Pluggy.stubs(:send_with_auth).returns({}.with_indifferent_access)
    assert_raises(Provider::Pluggy::Error) do
      Provider::Pluggy.connect_token(client_id: "c", client_secret: "s", client_user_id: "u", redirect_url: "r")
    end
  end

  # Pluggy's avoidDuplicates=false permits creating a new Item even when the
  # same credentials already have one (Pluggy does NOT re-bind orphaned items).
  # CREATE mode (item_id nil) uses false to enable this; UPDATE mode (item_id
  # present) uses true to prevent duplicate connections for the same institution.
  # Uses mocha's `regexp_matches` (not a bare /regex/) for the `body:` kwarg
  # so the matcher machinery — not bare-Regexp detection — handles kwargs
  # (same path as the `kind_of(String)` /connect_token stub above at l75).
  test "connect_token sends avoidDuplicates:false by default in CREATE mode" do
    Provider::Pluggy.expects(:send_with_auth).with(
      :post, "/connect_token",
      client_id: "c", client_secret: "s",
      body: regexp_matches(/"avoidDuplicates"\s*:\s*false/)
    ).returns({ "accessToken" => "tok-create" }.with_indifferent_access)
    token = Provider::Pluggy.connect_token( # pipelock:ignore Credential in URL
      client_id: "c", client_secret: "s", client_user_id: "u1",
      redirect_url: "https://r"
    )
    assert_equal "tok-create", token
  end

  test "connect_token sends avoidDuplicates:true in UPDATE mode (item_id present) to preserve the re-auth dedup safety net" do
    Provider::Pluggy.expects(:send_with_auth).with(
      :post, "/connect_token",
      client_id: "c", client_secret: "s",
      body: regexp_matches(/"avoidDuplicates"\s*:\s*true/)
    ).returns({ "accessToken" => "tok-update" }.with_indifferent_access)
    token = Provider::Pluggy.connect_token( # pipelock:ignore Credential in URL
      client_id: "c", client_secret: "s", client_user_id: "u1",
      redirect_url: "https://r", item_id: "item-7"
    )
    assert_equal "tok-update", token
  end

  test "connect_token honors an explicit avoid_duplicates override even when item_id is blank" do
    Provider::Pluggy.expects(:send_with_auth).with(
      :post, "/connect_token",
      client_id: "c", client_secret: "s",
      body: regexp_matches(/"avoidDuplicates"\s*:\s*true/)
    ).returns({ "accessToken" => "tok-override" }.with_indifferent_access)
    token = Provider::Pluggy.connect_token( # pipelock:ignore Credential in URL
      client_id: "c", client_secret: "s", client_user_id: "u1",
      redirect_url: "https://r", avoid_duplicates: true
    )
    assert_equal "tok-override", token
  end

  test "get_item returns parsed item" do
    Provider::Pluggy.stubs(:send_with_auth).with(:get, "/items/abc", client_id: "c", client_secret: "s").returns({ "id" => "abc", "status" => "ACTIVE" }.with_indifferent_access)
    item = Provider::Pluggy.get_item(item_id: "abc", client_id: "c", client_secret: "s")
    assert_equal "ACTIVE", item[:status]
  end

  test "delete_item returns true" do
    Provider::Pluggy.stubs(:send_with_auth).with(:delete, "/items/abc", client_id: "c", client_secret: "s").returns({}.with_indifferent_access)
    assert Provider::Pluggy.delete_item(item_id: "abc", client_id: "c", client_secret: "s")
  end

  test "a delete Pluggy answers with 204 and no body succeeds" do
    Provider::Pluggy.stubs(:api_key).returns("key")
    Provider::Pluggy.stubs(:delete).returns(stub(code: 204, parsed_response: nil))

    assert Provider::Pluggy.delete_item(item_id: "abc", client_id: "c", client_secret: "s")
  end

  test "a success whose body is not JSON fails instead of reading as an empty page" do
    Provider::Pluggy.stubs(:api_key).returns("key")
    Provider::Pluggy.stubs(:get).returns(stub(code: 200, parsed_response: "<html>gateway</html>"))

    error = assert_raises(Provider::Pluggy::Error) do
      Provider::Pluggy.page_transactions(account_id: "ac", after: "cursor1", client_id: "c", client_secret: "s", date_from: nil, date_to: nil)
    end
    assert_equal :fetch_failed, error.error_type
  end

  # Task 4: page-based loop. Stubs return indifferent-access pages so nested
  # account hashes mirror the real `parsed` contract (with_indifferent_access
  # recurses into arrays -> result hashes are symbol-accessible).
  test "get_accounts loops pages until totalPages" do
    page1 = { "page" => 1, "totalPages" => 2, "total" => 2, "results" => [ { "id" => "a1" } ] }.with_indifferent_access
    page2 = { "page" => 2, "totalPages" => 2, "total" => 2, "results" => [ { "id" => "a2" } ] }.with_indifferent_access
    Provider::Pluggy.stubs(:send_with_auth).with(:get, "/accounts", client_id: "c", client_secret: "s", query: { itemId: "it", page: 1, pageSize: 500 }).returns(page1)
    Provider::Pluggy.stubs(:send_with_auth).with(:get, "/accounts", client_id: "c", client_secret: "s", query: { itemId: "it", page: 2, pageSize: 500 }).returns(page2)
    accounts = Provider::Pluggy.get_accounts(item_id: "it", client_id: "c", client_secret: "s")
    assert_equal %w[a1 a2], accounts.map { |a| a[:id] }
  end

  # Task 5: cursor-based loop (follows `next` until null). page_transactions is
  # stubbed; its return hashes are indifferent-access so nested txn hashes are
  # symbol-accessible, mirroring the real `parsed` contract.
  test "get_account_transactions follows cursor next until null" do
    first = { "results" => [ { "id" => "t1" } ], "next" => "cursor1" }.with_indifferent_access
    second = { "results" => [ { "id" => "t2" } ], "next" => nil }.with_indifferent_access
    Provider::Pluggy.stubs(:page_transactions).with(account_id: "ac", after: nil, client_id: "c", client_secret: "s", date_from: nil, date_to: nil).returns(first)
    Provider::Pluggy.stubs(:page_transactions).with(account_id: "ac", after: "cursor1", client_id: "c", client_secret: "s", date_from: nil, date_to: nil).returns(second)
    txns = Provider::Pluggy.get_account_transactions(account_id: "ac", client_id: "c", client_secret: "s")
    assert_equal %w[t1 t2], txns.map { |t| t[:id] }
  end

  test "get_account_transactions fails on a page that comes without its list" do
    first = { "results" => [ { "id" => "t1" } ], "next" => "cursor1" }.with_indifferent_access
    Provider::Pluggy.stubs(:page_transactions).with(account_id: "ac", after: nil, client_id: "c", client_secret: "s", date_from: nil, date_to: nil).returns(first)
    Provider::Pluggy.stubs(:page_transactions).with(account_id: "ac", after: "cursor1", client_id: "c", client_secret: "s", date_from: nil, date_to: nil).returns({}.with_indifferent_access)

    error = assert_raises(Provider::Pluggy::Error) { Provider::Pluggy.get_account_transactions(account_id: "ac", client_id: "c", client_secret: "s") }
    assert_equal :incomplete_pagination, error.error_type
  end

  # A stale or mis-normalized cursor that keeps returning the same `next` token
  # would otherwise spin the loop. What was read so far is not the whole
  # history, so the read fails rather than passing for a complete one.
  test "get_account_transactions fails when the cursor repeats instead of advancing" do
    page = { "results" => [ { "id" => "t1" } ], "next" => "cursor1" }.with_indifferent_access
    Provider::Pluggy.stubs(:page_transactions).returns(page)
    error = assert_raises(Provider::Pluggy::Error) do
      Provider::Pluggy.get_account_transactions(account_id: "ac", client_id: "c", client_secret: "s")
    end
    assert_equal :incomplete_pagination, error.error_type
  end

  test "page_transactions reads from a date as Pluggy's yyyy-mm-dd dateFrom" do
    Provider::Pluggy.expects(:send_with_auth)
      .with(:get, "/v2/transactions", client_id: "c", client_secret: "s", query: { accountId: "ac", dateFrom: "2026-10-01" })
      .returns({})

    Provider::Pluggy.page_transactions(account_id: "ac", after: nil, client_id: "c", client_secret: "s", date_from: Date.new(2026, 10, 1), date_to: nil)
  end

  # Defensive cap: even if cursors never repeat and never go blank, the loop
  # must bound memory. MAX_TRANSACTION_PAGES is temporarily lowered to 3 (manual
  # const swap — this project's mocha/minitest load does not expose stub_const)
  # and exactly 3 page reads are expected: a 4th (cap regression) is an
  # unexpected invocation, so the repeated-cursor guard cannot pass it instead.
  test "get_account_transactions fails at MAX_TRANSACTION_PAGES instead of returning part of the history" do
    original = Provider::Pluggy.const_get(:MAX_TRANSACTION_PAGES)
    begin
      Provider::Pluggy.send(:remove_const, :MAX_TRANSACTION_PAGES)
      Provider::Pluggy.const_set(:MAX_TRANSACTION_PAGES, 3)
      p1 = { "results" => [ { "id" => "t1" } ], "next" => "c1" }.with_indifferent_access
      p2 = { "results" => [ { "id" => "t2" } ], "next" => "c2" }.with_indifferent_access
      p3 = { "results" => [ { "id" => "t3" } ], "next" => "c3" }.with_indifferent_access
      Provider::Pluggy.expects(:page_transactions).times(3).returns(p1, p2, p3)
      error = assert_raises(Provider::Pluggy::Error) do
        Provider::Pluggy.get_account_transactions(account_id: "ac", client_id: "c", client_secret: "s")
      end
      assert_equal :incomplete_pagination, error.error_type
    ensure
      Provider::Pluggy.send(:remove_const, :MAX_TRANSACTION_PAGES) rescue NameError # rubocop:disable Style/RescueModifier
      Provider::Pluggy.const_set(:MAX_TRANSACTION_PAGES, original)
    end
  end

  # Pluggy `next` may be an absolute URL ("https://api.pluggy.ai/v2/transactions?after=...")
  # rather than a bare cursor token. normalize_transactions_cursor must extract the
  # `after` token so the cursor loop advances instead of echoing the full URL back as
  # `after` (which would spin forever if Pluggy keeps returning the same URL).
  test "normalize_transactions_cursor extracts after token from absolute URLs and query strings" do
    # bare token passes through unchanged
    assert_equal "cursor1", Provider::Pluggy.send(:normalize_transactions_cursor, "cursor1")
    # query-string form
    assert_equal "tok", Provider::Pluggy.send(:normalize_transactions_cursor, "?accountId=x&after=tok")
    # absolute-URL form — the regression case (previously returned the whole URL)
    assert_equal "tok", Provider::Pluggy.send(:normalize_transactions_cursor, "https://api.pluggy.ai/v2/transactions?accountId=x&after=tok")
    # cursor key as fallback
    assert_equal "c2", Provider::Pluggy.send(:normalize_transactions_cursor, "?cursor=c2")
    # blank next terminates the loop
    assert_nil Provider::Pluggy.send(:normalize_transactions_cursor, nil)
    assert_nil Provider::Pluggy.send(:normalize_transactions_cursor, "")
    # URL with no after/cursor → nil (loop terminates rather than looping on a useless cursor)
    assert_nil Provider::Pluggy.send(:normalize_transactions_cursor, "https://api.pluggy.ai/v2/transactions?accountId=x")
  end

  # Investments: a page loop through the shared `paged`.
  # Stubs indifferent-access so nested hashes are symbol-accessible (real contract).
  test "get_investments loops pages item-scoped" do
    page1 = { "page" => 1, "totalPages" => 2, "results" => [ { "id" => "inv1", "code" => "PETR4" } ] }.with_indifferent_access
    page2 = { "page" => 2, "totalPages" => 2, "results" => [ { "id" => "inv2", "code" => "VALE3" } ] }.with_indifferent_access
    Provider::Pluggy.stubs(:send_with_auth).with(:get, "/investments", client_id: "c", client_secret: "s", query: { itemId: "it", page: 1, pageSize: 500 }).returns(page1)
    Provider::Pluggy.stubs(:send_with_auth).with(:get, "/investments", client_id: "c", client_secret: "s", query: { itemId: "it", page: 2, pageSize: 500 }).returns(page2)
    inv = Provider::Pluggy.get_investments(item_id: "it", client_id: "c", client_secret: "s")
    assert_equal %w[inv1 inv2], inv.map { |i| i[:id] }
  end

  test "get_investment_transactions follows v2's cursor from a date" do
    first = { "results" => [ { "id" => "ta", "type" => "BUY" } ], "next" => "?dateFrom=2026-10-01&after=c1" }.with_indifferent_access
    second = { "results" => [ { "id" => "tb", "type" => "SELL" } ], "next" => nil }.with_indifferent_access
    path = "/v2/investments/inv1/transactions"
    Provider::Pluggy.expects(:send_with_auth).with(:get, path, client_id: "c", client_secret: "s", query: { dateFrom: "2026-10-01" }).returns(first)
    Provider::Pluggy.expects(:send_with_auth).with(:get, path, client_id: "c", client_secret: "s", query: { after: "c1", dateFrom: "2026-10-01" }).returns(second)

    txns = Provider::Pluggy.get_investment_transactions(investment_id: "inv1", client_id: "c", client_secret: "s", date_from: Date.new(2026, 10, 1))

    assert_equal %w[ta tb], txns.map { |t| t[:id] }
  end

  test "get_investment_transactions reads the whole history without a date" do
    Provider::Pluggy.expects(:send_with_auth).with(:get, "/v2/investments/inv1/transactions", client_id: "c", client_secret: "s", query: nil)
      .returns({ "results" => [], "next" => nil }.with_indifferent_access)

    assert_equal [], Provider::Pluggy.get_investment_transactions(investment_id: "inv1", client_id: "c", client_secret: "s")
  end
end
