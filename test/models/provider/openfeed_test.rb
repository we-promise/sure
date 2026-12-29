require "test_helper"

class Provider::OpenfeedTest < ActiveSupport::TestCase
  API_URL = "https://api.openfeed.au"
  ACCOUNTS_URL = "#{API_URL}/v1/banking/accounts"

  setup do
    @dpop_key = OpenfeedTestHelper.dpop_key
    @rejected_tokens = []
    Provider::Openfeed::Connection.stubs(:sleep)
    @provider = Provider::Openfeed.new(
      connection: OpenfeedTestHelper.connection,
      token_source: ->(rejected: nil) do
        @rejected_tokens << rejected if rejected
        @rejected_tokens.empty? ? "old" : "new"
      end
    )
  end

  test "lists every page of accounts" do
    second_page = "#{ACCOUNTS_URL}?offset=1"
    stub_json(ACCOUNTS_URL, { data: [ { accountId: "a" } ], links: { next: second_page } })
    stub_json(second_page, { data: [ { accountId: "b" } ], links: {} })

    assert_equal [ { "accountId" => "a" }, { "accountId" => "b" } ], @provider.list_accounts
  end

  test "stops when the server says there are no more records" do
    second_page = "#{ACCOUNTS_URL}?offset=1"
    stub_json(ACCOUNTS_URL, { data: [ { accountId: "a" } ], links: { next: second_page } })
    stub_json(second_page, { code: "no_records_found_at_offset_limit" }, status: 400)

    assert_equal [ { "accountId" => "a" } ], @provider.list_accounts
  end

  test "refuses a next link that leaves the API" do
    [
      "https://evil.example/v1/banking/accounts",
      "http://api.openfeed.au/v1/banking/accounts",
      "https://api.openfeed.au:8443/v1/banking/accounts"
    ].each do |link|
      elsewhere = stub_json(link, { data: [] })
      stub_json(ACCOUNTS_URL, { data: [ { accountId: "a" } ], links: { next: link } })

      error = assert_raises(Provider::Openfeed::Error) { @provider.list_accounts }

      assert_equal :bad_link, error.error_type
      assert_not_requested elsewhere
    end
  end

  test "gives up on paging that never ends" do
    pages = [ ACCOUNTS_URL, *(2..51).map { |page| "#{ACCOUNTS_URL}?page=#{page}" } ]
    requests = pages.each_with_index.map do |url, index|
      stub_json(url, { data: [ { accountId: index.to_s } ], links: { next: pages[index + 1] }.compact })
    end

    error = assert_raises(Provider::Openfeed::Error) { @provider.list_accounts }

    assert_equal :too_many_pages, error.error_type
    assert_requested requests[49], times: 1
    assert_not_requested requests[50]
  end

  test "reads transactions from the oldest date" do
    request = stub_request(:get, "#{ACCOUNTS_URL}/abc/transactions")
      .with(query: { "oldestDate" => "2026-09-01" })
      .to_return(status: 200, body: { data: [ { transactionId: "t1" } ] }.to_json)

    transactions = @provider.get_transactions(account_id: "abc", oldest_date: Date.new(2026, 9, 1))

    assert_equal [ { "transactionId" => "t1" } ], transactions
    assert_requested request, times: 1
  end

  test "requests an account whose id ends in an equals sign" do
    path = "/v1/banking/accounts/abc=/balance"
    stub_json("#{API_URL}#{path}", { data: { accountId: "abc=", currency: "AUD" } })
    request = Net::HTTP::Get.new(path)
    sent_path = nil
    sent_headers = nil
    # WebMock decodes the URLs it reports, which would hide an escaped equals sign
    Net::HTTP::Get.stubs(:new).with { |*args| sent_path, sent_headers = args }.returns(request)

    assert_equal({ "accountId" => "abc=", "currency" => "AUD" }, @provider.get_balance("abc="))
    assert_equal path, sent_path
    assert_equal "#{API_URL}#{path}", proof_claims(sent_headers["DPoP"])["htu"]
  end

  test "refreshes once when the token is refused" do
    stub_request(:get, "#{ACCOUNTS_URL}/abc")
      .with(headers: { "Authorization" => "DPoP old" })
      .to_return(status: 401, body: { code: "unauthorized" }.to_json)
    stub_request(:get, "#{ACCOUNTS_URL}/abc")
      .with(headers: { "Authorization" => "DPoP new" })
      .to_return(status: 200, body: { data: { accountId: "abc" } }.to_json)

    assert_equal({ "accountId" => "abc" }, @provider.get_account_detail("abc"))
    assert_equal [ "old" ], @rejected_tokens
  end

  test "a 401 that a new token does not cure does not end the sign-in" do
    {
      ACCOUNTS_URL => -> { @provider.list_accounts },
      "#{ACCOUNTS_URL}/a" => -> { @provider.get_account_detail("a") },
      "#{ACCOUNTS_URL}/a/balance" => -> { @provider.get_balance("a") },
      "#{ACCOUNTS_URL}/a/transactions?oldestDate=2026-09-01" => -> { @provider.get_transactions(account_id: "a", oldest_date: Date.new(2026, 9, 1)) }
    }.each do |url, call|
      @rejected_tokens.clear
      request = stub_json(url, { code: "unauthorized" }, status: 401)

      error = assert_raises(Provider::Openfeed::Error, url, &call)

      assert_not_kind_of Provider::Openfeed::AuthenticationError, error, url
      assert_equal :token_refused, error.error_type, url
      assert_equal [ "old" ], @rejected_tokens, url
      assert_requested request, times: 2
    end
  end

  test "exhausted credits are their own error" do
    stub_json(ACCOUNTS_URL, { code: "credit_exhausted" }, status: 402)

    assert_raises(Provider::Openfeed::CreditsExhaustedError) { @provider.list_accounts }
  end

  test "a revoked grant is its own error" do
    stub_json(ACCOUNTS_URL, { code: "disclosure_grant_required" }, status: 403)

    error = assert_raises(Provider::Openfeed::GrantRequiredError) { @provider.list_accounts }

    assert_kind_of Provider::Openfeed::AuthenticationError, error
  end

  test "a bank without live balances is not a sign-in failure" do
    stub_json("#{ACCOUNTS_URL}/abc/balance", { code: "balance_unavailable" }, status: 403)

    error = assert_raises(Provider::Openfeed::BalanceUnavailableError) { @provider.get_balance("abc") }

    assert_not_kind_of Provider::Openfeed::AuthenticationError, error
  end

  test "a reply in the wrong shape is its own error" do
    stub_json("#{ACCOUNTS_URL}/abc/balance", { data: [] })
    error = assert_raises(Provider::Openfeed::Error) { @provider.get_balance("abc") }
    assert_equal :malformed, error.error_type

    [ {}, { data: [], links: "none" } ].each do |body|
      stub_json(ACCOUNTS_URL, body)
      error = assert_raises(Provider::Openfeed::Error) { @provider.list_accounts }
      assert_equal :malformed, error.error_type
    end
  end

  test "a page or list in place of a JSON object is a malformed reply" do
    [ "<html>Down for maintenance</html>", "[1]" ].each do |body|
      stub_request(:get, ACCOUNTS_URL).to_return(status: 200, body: body)

      error = assert_raises(Provider::Openfeed::Error) { @provider.list_accounts }

      assert_equal :malformed, error.error_type, body
    end
  end

  test "free text where a code belongs stays out of the error" do
    stub_json(ACCOUNTS_URL, { code: "acct 12345678 refused" }, status: 400)

    error = assert_raises(Provider::Openfeed::Error) { @provider.list_accounts }

    assert_equal "openfeed answered 400", error.message
  end

  test "an error never repeats the response body" do
    stub_json("#{ACCOUNTS_URL}/abc", { code: "x", detail: "acct 12345678" }, status: 400)

    error = assert_raises(Provider::Openfeed::Error) { @provider.get_account_detail("abc") }

    assert_equal "openfeed answered 400: x", error.message
    assert_no_match(/12345678/, error.message)

    stub_json("#{ACCOUNTS_URL}/abc", { code: "not_found", detail: "acct 12345678" }, status: 404)

    error = assert_raises(Provider::Openfeed::Error) { @provider.get_account_detail("abc") }

    assert_equal :not_found, error.error_type
    assert_no_match(/12345678/, error.message)

    stub_json(ACCOUNTS_URL, { data: [], links: { next: "https://api.openfeed.au/acct 12345678" } })

    error = assert_raises(Provider::Openfeed::Error) { @provider.list_accounts }

    assert_equal :bad_link, error.error_type
    assert_nil error.cause
  end

  private
    def stub_json(url, body, status: 200)
      stub_request(:get, url).to_return(status: status, body: body.to_json)
    end

    def proof_claims(proof)
      JWT.decode(proof, OpenSSL::PKey::RSA.new(@dpop_key).public_key, true, algorithm: "PS256").first
    end
end
