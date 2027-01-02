require "test_helper"

class Provider::BunqTest < ActiveSupport::TestCase
  # HTTParty's response object, narrowed to what the client reads from it.
  FakeResponse = Struct.new(:code, :body, :headers, keyword_init: true) do
    def success?
      code.to_i.between?(200, 299)
    end
  end

  BASE = Provider::Bunq::SANDBOX_BASE_URL

  setup do
    @item = bunq_items(:one)
    @item.update!(
      api_base_url: BASE,
      private_key: nil,
      installation_token: nil,
      installation_id: nil,
      device_server_id: nil,
      session_token: nil,
      bunq_user_id: nil
    )
    @calls = []
  end

  test "registers an installation, a device and a signed session" do
    stub_bunq(
      "installation" => [ response(
        "Id" => { "id" => 1 },
        "Token" => { "token" => "installation-token" },
        "ServerPublicKey" => { "server_public_key" => "-----BEGIN PUBLIC KEY-----\nserver\n" }
      ) ],
      "device-server" => [ response("Id" => { "id" => 2 }) ],
      "session-server" => [ response(
        "Id" => { "id" => 3 },
        "Token" => { "token" => "session-token" },
        "UserPerson" => { "id" => 18_221_791, "display_name" => "Test User" }
      ) ]
    ) do
      assert_equal "18221791", Provider::Bunq.new(@item).user_id
    end

    installation, device, session = @calls

    # POST /installation is the only unauthenticated call bunq accepts, and it is
    # where the RSA key pair the client keeps is created.
    assert_equal "#{BASE}/installation", installation[:url]
    refute installation[:headers].key?("X-Bunq-Client-Authentication")
    public_key = JSON.parse(installation[:body]).fetch("client_public_key")
    assert_includes public_key, "BEGIN PUBLIC KEY"

    # Device registration authenticates with the installation token, not the API key.
    assert_equal "installation-token", device[:headers]["X-Bunq-Client-Authentication"]
    assert_equal "sandbox_bunq_api_key", JSON.parse(device[:body]).fetch("secret")

    # Starting a session authenticates with the installation token *and* a signature
    # over the body, made with the private key created a moment earlier.
    assert_equal "installation-token", session[:headers]["X-Bunq-Client-Authentication"]
    assert_signature_valid(session)

    @item.reload
    assert_equal "1", @item.installation_id
    assert_equal "installation-token", @item.installation_token
    assert_equal "2", @item.device_server_id
    assert_equal "session-token", @item.session_token
    assert_equal "18221791", @item.bunq_user_id
    assert_includes @item.private_key, "BEGIN RSA PRIVATE KEY"
  end

  test "reuses the stored session instead of re-running the handshake" do
    @item.update!(session_token: "session-token", bunq_user_id: "18221791")

    stub_bunq(
      "user/18221791/monetary-account" => [ response(
        "MonetaryAccountBank" => {
          "id" => 2_428_053,
          "description" => "Main account",
          "balance" => { "value" => "1500.25", "currency" => "EUR" },
          "status" => "ACTIVE"
        },
        "Pagination" => { "older_id" => nil, "newer_id" => nil }
      ) ]
    ) do
      accounts = Provider::Bunq.new(@item).list_monetary_accounts

      assert_equal 1, accounts.size
      assert_equal "MonetaryAccountBank", accounts.first["type"]
      assert_equal "Main account", accounts.first["description"]
    end

    assert_equal 1, @calls.size
    assert_equal "session-token", @calls.first[:headers]["X-Bunq-Client-Authentication"]
    assert_equal Provider::Bunq::PAGE_SIZE, @calls.first[:query][:count]
  end

  test "keeps a payment's own type when unwrapping the response" do
    @item.update!(session_token: "session-token", bunq_user_id: "18221791")

    stub_bunq(
      "user/18221791/monetary-account/2428053/payment" => [
        response(
          { "Payment" => { "id" => 1, "created" => "2026-11-20 09:16:50.000000", "type" => "FIS" } },
          "Pagination" => { "older_id" => nil }
        )
      ]
    ) do
      row = Provider::Bunq.new(@item).list_payments("2428053", since: Date.new(2026, 11, 1)).sole

      # `type` is the payment's own documented type; the wrapper name lives beside it.
      assert_equal "FIS", row["type"]
      assert_equal "Payment", row["object_type"]
    end
  end

  test "falls back to the wrapper name for an object without its own type" do
    @item.update!(session_token: "session-token", bunq_user_id: "18221791")

    stub_bunq(
      "user/18221791/monetary-account" => [ response(
        "MonetaryAccountSavings" => {
          "id" => 2_428_054,
          "description" => "Rainy day",
          "balance" => { "value" => "250.00", "currency" => "EUR" },
          "status" => "ACTIVE"
        },
        "Pagination" => { "older_id" => nil }
      ) ]
    ) do
      account = Provider::Bunq.new(@item).list_monetary_accounts.sole

      assert_equal "MonetaryAccountSavings", account["type"]
      assert_equal "MonetaryAccountSavings", account["object_type"]
    end
  end

  test "follows older_id across pages and stops at the sync window" do
    @item.update!(session_token: "session-token", bunq_user_id: "18221791")

    stub_bunq(
      "user/18221791/monetary-account/2428053/payment" => [
        response(
          payment(id: 3, created: "2026-11-28 10:00:00.000000"),
          payment(id: 2, created: "2026-11-27 10:00:00.000000"),
          "Pagination" => { "older_url" => "/v1/user/18221791/monetary-account/2428053/payment?count=200&older_id=2" }
        ),
        response(
          payment(id: 1, created: "2026-01-04 10:00:00.000000"),
          "Pagination" => { "older_id" => nil }
        )
      ]
    ) do
      payments = Provider::Bunq.new(@item).list_payments("2428053", since: Date.new(2026, 11, 1))

      # The second page is entirely older than the window; paging stops there but the
      # page itself is still returned, because a sync should not drop what it fetched.
      assert_equal [ 3, 2, 1 ], payments.map { |p| p["id"] }
    end

    assert_equal 2, @calls.size
    # The cursor comes out of older_url; a missing top-level older_id used to stop
    # paging after the first page and cap every account at 200 payments.
    assert_equal "2", @calls.last[:query][:older_id]
  end

  # A window larger than the page limit would be stored as a partial snapshot and
  # reported successful, and the next sync starts after the watermark.
  test "refuses a window larger than the page limit instead of truncating it" do
    @item.update!(session_token: "session-token", bunq_user_id: "18221791")
    page = ->(older_id) {
      paginated_response(
        { "Payment" => { "id" => 1, "created" => Date.current.iso8601, "amount" => { "value" => "-1.00", "currency" => "EUR" } } },
        { "older_url" => "/v1/user/18221791/monetary-account/1/payment?count=200&older_id=#{older_id}" }
      )
    }

    stub_bunq("user/18221791/monetary-account/1/payment" => [ page.call(9), page.call(8) ]) do
      assert_raises(Provider::Bunq::HistoryTruncatedError) do
        Provider::Bunq.new(@item).list_payments("1", max_pages: 2)
      end
    end
  end

  # The importer books a payment on its family-local date, which can be the day after
  # its UTC date. Stopping on the UTC day would leave the boundary page unread.
  test "reads the page that still holds a payment booked on the start date locally" do
    @item.update!(session_token: "session-token", bunq_user_id: "18221791")

    stub_bunq(
      "user/18221791/monetary-account/1/payment" => [
        response(
          payment(id: 2, created: "2026-11-01 20:00:00.000000"),
          "Pagination" => { "older_id" => 2 }
        ),
        response(
          payment(id: 1, created: "2026-10-01 20:00:00.000000"),
          "Pagination" => { "older_id" => nil }
        )
      ]
    ) do
      payments = Provider::Bunq.new(@item).list_payments("1", since: Date.new(2026, 11, 2))

      assert_equal [ 2, 1 ], payments.map { |p| p["id"] }
    end

    assert_equal 2, @calls.size, "a payment created on the previous UTC day can book on the start date"
  end

  test "retries a rate-limited request with the backoff bunq asked for" do
    @item.update!(session_token: "session-token", bunq_user_id: "18221791")

    stub_bunq(
      "user/18221791/monetary-account" => [
        error_response(
          "Too many requests. You can do a maximum of 3 calls per 3 seconds to this endpoint.",
          code: 429,
          headers: { "retry-after" => "0" }
        ),
        response("MonetaryAccountBank" => { "id" => 1, "description" => "Main" })
      ]
    ) do
      accounts = Provider::Bunq.new(@item).list_monetary_accounts
      assert_equal 1, accounts.size
    end

    assert_equal 2, @calls.size
  end

  test "surfaces a rate limit with the budget bunq reported when the retries also fail" do
    @item.update!(session_token: "session-token", bunq_user_id: "18221791")
    limited = error_response(
      "Too many requests. You can do a maximum of 3 calls per 3 seconds to this endpoint.",
      code: 429,
      headers: { "retry-after" => "0" }
    )
    stub_bunq("user/18221791/monetary-account" => Array.new(Provider::Bunq::MAX_RATE_LIMIT_ATTEMPTS, limited)) do
      Provider::Bunq.any_instance.stubs(:sleep)
      error = assert_raises(Provider::Bunq::RateLimitError) do
        Provider::Bunq.new(@item).list_monetary_accounts
      end

      assert_equal 0, error.retry_after
      assert_includes error.message, "3 calls per 3 seconds"
    end

    assert_equal Provider::Bunq::MAX_RATE_LIMIT_ATTEMPTS, @calls.size, "each attempt is one call"
  end

  # bunq does not always send Retry-After: the budget is in the message, and spreading
  # the allowed calls over the window is the wait that stays under it.
  test "derives the wait from the budget in the rate limit message" do
    @item.update!(session_token: "session-token", bunq_user_id: "18221791")
    limited = error_response(
      "Too many requests. You can do a maximum of 2 calls per 10 seconds to this endpoint.",
      code: 429
    )

    stub_bunq("user/18221791/monetary-account" => [
      limited,
      response("MonetaryAccountBank" => { "id" => 1, "description" => "Main" })
    ]) do
      client = Provider::Bunq.new(@item)
      sleeps = []
      # The throttle between calls sleeps too, so every wait is recorded and the
      # backoff is what the test looks for.
      client.stubs(:sleep).with { |seconds| sleeps << seconds; true }

      assert_equal 1, client.list_monetary_accounts.size
      assert_includes sleeps, 5, "2 calls per 10 seconds is a 5 second spread"
    end
  end

  # The stored sandbox URL may be saved with a trailing slash; the client joins paths
  # onto it, so //device-server would be a different endpoint.
  test "ignores a trailing slash in the configured base url" do
    @item.update!(api_base_url: "#{Provider::Bunq::SANDBOX_BASE_URL}/")

    assert_equal Provider::Bunq::SANDBOX_BASE_URL, Provider::Bunq.new(@item).base_url
  end

  # bunq answers device-server with 400, not 403, when the key is not permitted from this
  # IP. That is the failure the deployed instance hit, and as a generic http_error it hid
  # the one cause the user can fix in the bunq app.
  test "reports bunq's IP-bound credential refusal as an IP error" do
    @item.update!(session_token: "session-token", bunq_user_id: "18221791")

    stub_bunq(
      "user/18221791/monetary-account" => [ error_response(
        "User credentials are incorrect. Incorrect API key or IP address.", code: 400
      ) ]
    ) do
      error = assert_raises(Provider::Bunq::IpNotWhitelistedError) do
        Provider::Bunq.new(@item).list_monetary_accounts
      end

      assert_equal :ip_not_whitelisted, error.error_type
    end

    # A refused credential cannot fix itself, so it must not be retried (and must not
    # spend the setup-endpoint rate limit on a second handshake).
    assert_equal 1, @calls.size
  end

  test "reports an IP the installation was not created on as its own error" do
    @item.update!(session_token: "session-token", bunq_user_id: "18221791")

    stub_bunq(
      "user/18221791/monetary-account" => [ error_response(
        "The IP address used is not whitelisted for this API key.", code: 403
      ) ]
    ) do
      assert_raises(Provider::Bunq::IpNotWhitelistedError) do
        Provider::Bunq.new(@item).list_monetary_accounts
      end
    end
  end

  test "rebuilds the session once when bunq no longer accepts it" do
    @item.update!(
      session_token: "stale-token",
      bunq_user_id: "18221791",
      installation_id: "1",
      installation_token: "installation-token",
      device_server_id: "2",
      private_key: OpenSSL::PKey::RSA.new(2048).to_pem
    )

    stub_bunq(
      "user/18221791/monetary-account" => [
        error_response("Session expired", code: 401),
        response("MonetaryAccountBank" => { "id" => 1, "description" => "Main" })
      ],
      "session-server" => [ response(
        "Token" => { "token" => "fresh-token" },
        "UserPerson" => { "id" => 18_221_791 }
      ) ]
    ) do
      accounts = Provider::Bunq.new(@item).list_monetary_accounts

      assert_equal 1, accounts.size
    end

    # A session that died needs a new session, not a new installation or device:
    # those cost setup-endpoint rate limit and leave a DeviceServer behind on bunq.
    paths = @calls.map { |call| call[:url].delete_prefix("#{BASE}/") }
    assert_equal 1, paths.count("session-server")
    refute_includes paths, "installation"
    refute_includes paths, "device-server"
    assert_equal "fresh-token", @item.reload.session_token
  end

  private

    def stub_bunq(responses)
      handler = lambda do |url, options = {}|
        @calls << { url: url, headers: options[:headers] || {}, body: options[:body], query: options[:query] || {} }
        path = url.delete_prefix("#{BASE}/")
        queue = responses[path]
        raise "unexpected bunq request: #{path}" if queue.blank?

        queue.size > 1 ? queue.shift : queue.first
      end

      Provider::Bunq.stub(:get, handler) do
        Provider::Bunq.stub(:post, handler) do
          yield
        end
      end
    end

    def response(*objects)
      FakeResponse.new(code: 200, headers: {}, body: { "Response" => objects }.to_json)
    end

    # The shape bunq actually sends: Pagination beside Response, not inside it.
    def paginated_response(objects, pagination)
      items = objects.is_a?(Array) ? objects : [ objects ]
      FakeResponse.new(
        code: 200, headers: {},
        body: { "Response" => items, "Pagination" => pagination }.to_json
      )
    end

    def error_response(description, code:, headers: {})
      FakeResponse.new(
        code: code,
        headers: headers,
        body: {
          "Error" => [ {
            "error_description" => description,
            "error_description_translated" => description
          } ]
        }.to_json
      )
    end

    # bunq sends `Pagination` beside `Response`; reading only the array lost the
    # cursor, so the last monetary account of a large user never arrived.
    test "lists monetary accounts across pages" do
      @item.update!(session_token: "session-token", bunq_user_id: "18221791")
      stub_bunq(
        "user/18221791/monetary-account" => [
          paginated_response(
            { "MonetaryAccountBank" => { "id" => 1, "description" => "Main" } },
            { "older_id" => 11, "older_url" => "#{BASE}/user/18221791/monetary-account?count=200&older_id=11" }
          ),
          paginated_response({ "MonetaryAccountSavings" => { "id" => 2, "description" => "Savings" } }, { "older_id" => nil })
        ]
      ) do
        accounts = Provider::Bunq.new(@item).list_monetary_accounts

        assert_equal [ 1, 2 ], accounts.map { |account| account["id"] }
      end

      assert_equal 2, @calls.size
      assert_equal 11, @calls.last[:query][:older_id]
    end

    # Same shape for payments: the cursor arrives at the top level, and dropping it
    # capped a sync at the first 200 payments even inside its window.
    test "reads the second page of payments from the top-level Pagination" do
      @item.update!(session_token: "session-token", bunq_user_id: "18221791")
      stub_bunq(
        "user/18221791/monetary-account/2428053/payment" => [
          paginated_response(payment(id: 1, created: "2026-11-20 09:16:50.008916"), { "older_id" => 1 }),
          response(payment(id: 2, created: "2026-11-19 09:16:50.008916"))
        ]
      ) do
        payments = Provider::Bunq.new(@item).list_payments("2428053", since: Date.new(2026, 11, 1))

        assert_equal [ 1, 2 ], payments.map { |row| row["id"] }
      end
    end

    def payment(id:, created:)
      { "Payment" => { "id" => id, "created" => created, "amount" => { "value" => "-1.00", "currency" => "EUR" } } }
    end

    def assert_signature_valid(call)
      private_key = OpenSSL::PKey::RSA.new(@item.reload.private_key)
      signature = Base64.strict_decode64(call[:headers].fetch("X-Bunq-Client-Signature"))

      assert private_key.verify(OpenSSL::Digest.new("SHA256"), signature, call[:body]),
        "session-server signature does not verify against the installation private key"
    end
end
