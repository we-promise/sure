require "test_helper"

class Oauth::ClientIdMetadataResolverTest < ActiveSupport::TestCase
  setup do
    @client_id = "https://claude.ai/oauth/client.json"
    @valid_doc = {
      "client_id" => @client_id,
      "client_name" => "Claude",
      "redirect_uris" => [ "https://claude.ai/api/mcp/auth_callback" ],
      "token_endpoint_auth_method" => "none"
    }
  end

  test "cimd_client_id? identifies https URLs only" do
    assert Oauth::ClientIdMetadataResolver.cimd_client_id?("https://claude.ai/oauth/client.json")
    assert_not Oauth::ClientIdMetadataResolver.cimd_client_id?("http://claude.ai/oauth/client.json")
    assert_not Oauth::ClientIdMetadataResolver.cimd_client_id?("dcr-client-uid-123")
    assert_not Oauth::ClientIdMetadataResolver.cimd_client_id?(nil)
  end

  test "valid_client_id_url? accepts valid https URLs with a non-root path" do
    assert Oauth::ClientIdMetadataResolver.valid_client_id_url?("https://claude.ai/oauth/client.json")
    assert Oauth::ClientIdMetadataResolver.valid_client_id_url?("https://client.example.com/metadata?v=1")
    assert Oauth::ClientIdMetadataResolver.valid_client_id_url?("https://client.example.com/@org/client.json")
  end

  test "valid_client_id_url? rejects invalid, root, fragment, userinfo, and dot-segment URLs" do
    invalid_urls = [
      nil,
      "",
      "http://claude.ai/oauth/client.json",
      "HTTPS://claude.ai/oauth/client.json",
      "https://claude.ai",
      "https://claude.ai/",
      "https://claude.ai/oauth/client.json#frag",
      "https://user:pass@claude.ai/oauth/client.json",
      "https://@claude.ai/oauth/client.json",
      "https://claude.ai/oauth/../client.json",
      "https://claude.ai/oauth/./client.json",
      "https://claude.ai/oauth/%2e%2e/client.json",
      " https://claude.ai/oauth/client.json ",
      "https://claude.ai/oauth/client\n.json",
      "https://claude.ai/\xFF/client.json".b.force_encoding(Encoding::UTF_8),
      "https://claude.ai/#{'a' * 2050}"
    ]

    invalid_urls.each do |url|
      assert_not Oauth::ClientIdMetadataResolver.valid_client_id_url?(url), "#{url.inspect} should be rejected"
    end
  end

  test "resolve fetches, validates, and formats metadata" do
    fetcher = stub_fetcher(@valid_doc)

    metadata = Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: ActiveSupport::Cache::NullStore.new, fetcher: fetcher)

    assert_equal @client_id, metadata.client_id
    assert_equal "Claude", metadata.client_name
    assert_equal "Claude (claude.ai)", metadata.display_name
    assert_equal [ "https://claude.ai/api/mcp/auth_callback" ], metadata.redirect_uris
    assert_equal "claude.ai", metadata.host
  end

  test "resolve passes strict public-network policy, timeout, and body cap to fetcher" do
    fetcher = mock("fetcher")
    fetcher.expects(:get).with(
      @client_id,
      has_entries(
        schemes: %w[https],
        allow_address: NetworkAddress.method(:public?),
        timeout: Oauth::ClientIdMetadataResolver::FETCH_TIMEOUT,
        max_bytes: Oauth::ClientIdMetadataResolver::MAX_RESPONSE_BYTES,
        headers: { "Accept" => "application/json" }
      )
    ).returns(json_response(@valid_doc))

    Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: ActiveSupport::Cache::NullStore.new, fetcher: fetcher)
  end

  test "resolve does not duplicate host suffix in display_name" do
    doc = @valid_doc.merge("client_name" => "Claude (claude.ai)")
    metadata = Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: ActiveSupport::Cache::NullStore.new, fetcher: stub_fetcher(doc))

    assert_equal "Claude (claude.ai)", metadata.display_name
  end

  test "resolve falls back to host when client_name is omitted" do
    doc = @valid_doc.except("client_name")
    metadata = Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: ActiveSupport::Cache::NullStore.new, fetcher: stub_fetcher(doc))

    assert_equal "claude.ai", metadata.client_name
    assert_equal "claude.ai", metadata.display_name
  end

  test "resolve ignores logo_uri without fetching it" do
    doc = @valid_doc.merge("logo_uri" => "https://evil.example.com/logo.png")
    fetcher = mock("fetcher")
    fetcher.expects(:get).once.with(@client_id, anything).returns(json_response(doc))

    metadata = Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: ActiveSupport::Cache::NullStore.new, fetcher: fetcher)

    assert_equal "Claude (claude.ai)", metadata.display_name
  end

  test "resolve rejects disallowed network addresses" do
    fetcher = mock("fetcher")
    fetcher.expects(:get).raises(PinnedHttp::DisallowedAddressError, "disallowed")

    error = assert_raises(Oauth::ClientIdMetadataResolver::Error) do
      Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: ActiveSupport::Cache::NullStore.new, fetcher: fetcher)
    end

    assert_equal :disallowed_address, error.code
  end

  test "resolve rejects oversized responses" do
    fetcher = mock("fetcher")
    fetcher.expects(:get).raises(PinnedHttp::ResponseTooLargeError, "too large")

    error = assert_raises(Oauth::ClientIdMetadataResolver::Error) do
      Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: ActiveSupport::Cache::NullStore.new, fetcher: fetcher)
    end

    assert_equal :response_too_large, error.code
  end

  test "resolve translates malformed HTTP and decompression errors into cached fetch_failed errors" do
    [ Net::HTTPBadResponse.new("wrong status line"), Zlib::DataError.new("invalid gzip") ].each do |exception|
      cache = ActiveSupport::Cache::MemoryStore.new
      fetcher = mock("fetcher")
      fetcher.expects(:get).once.raises(exception)

      2.times do
        error = assert_raises(Oauth::ClientIdMetadataResolver::Error) do
          Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: cache, fetcher: fetcher)
        end

        assert_equal :fetch_failed, error.code
      end
    end
  end

  test "resolve rejects non-200 HTTP responses including redirects" do
    [ 302, 404, 500 ].each do |status|
      fetcher = stub_raw_fetcher(PinnedHttp::Response.new(code: status, headers: { "content-type" => "application/json" }, body: "{}"))

      error = assert_raises(Oauth::ClientIdMetadataResolver::Error) do
        Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: ActiveSupport::Cache::NullStore.new, fetcher: fetcher)
      end

      assert_equal :fetch_failed, error.code
    end
  end

  test "resolve rejects non-JSON content types and accepts application/json with charset" do
    html_fetcher = stub_raw_fetcher(PinnedHttp::Response.new(code: 200, headers: { "content-type" => "text/html" }, body: @valid_doc.to_json))

    error = assert_raises(Oauth::ClientIdMetadataResolver::Error) do
      Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: ActiveSupport::Cache::NullStore.new, fetcher: html_fetcher)
    end
    assert_equal :invalid_content_type, error.code

    charset_fetcher = stub_raw_fetcher(
      PinnedHttp::Response.new(code: 200, headers: { "Content-Type" => "application/json; charset=utf-8" }, body: @valid_doc.to_json)
    )
    metadata = Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: ActiveSupport::Cache::NullStore.new, fetcher: charset_fetcher)
    assert_equal @client_id, metadata.client_id
  end

  test "resolve rejects invalid JSON and non-object JSON" do
    [ "not json", "[]" ].each do |body|
      fetcher = stub_raw_fetcher(PinnedHttp::Response.new(code: 200, headers: { "content-type" => "application/json" }, body: body))

      error = assert_raises(Oauth::ClientIdMetadataResolver::Error) do
        Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: ActiveSupport::Cache::NullStore.new, fetcher: fetcher)
      end

      assert_equal :invalid_json, error.code
    end
  end

  test "resolve rejects client_id mismatch" do
    doc = @valid_doc.merge("client_id" => "https://other.example.com/client.json")

    error = assert_raises(Oauth::ClientIdMetadataResolver::Error) do
      Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: ActiveSupport::Cache::NullStore.new, fetcher: stub_fetcher(doc))
    end

    assert_equal :client_id_mismatch, error.code
  end

  test "resolve rejects documents declaring client_secret" do
    [ "super-secret", "", nil ].each do |secret|
      doc = @valid_doc.merge("client_secret" => secret)

      error = assert_raises(Oauth::ClientIdMetadataResolver::Error) do
        Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: ActiveSupport::Cache::NullStore.new, fetcher: stub_fetcher(doc))
      end

      assert_equal :client_secret_forbidden, error.code
    end
  end

  test "resolve rejects confidential token_endpoint_auth_method values" do
    %w[client_secret_basic client_secret_post client_secret_jwt private_key_jwt].each do |method|
      doc = @valid_doc.merge("token_endpoint_auth_method" => method)

      error = assert_raises(Oauth::ClientIdMetadataResolver::Error) do
        Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: ActiveSupport::Cache::NullStore.new, fetcher: stub_fetcher(doc))
      end

      assert_equal :invalid_token_endpoint_auth_method, error.code
    end
  end

  test "resolve accepts omitted token_endpoint_auth_method" do
    doc = @valid_doc.except("token_endpoint_auth_method")

    metadata = Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: ActiveSupport::Cache::NullStore.new, fetcher: stub_fetcher(doc))

    assert_equal @client_id, metadata.client_id
  end

  test "resolve requires redirect_uris to be a JSON array of strings" do
    [ "https://claude.ai/callback", [ 123 ], { "uri" => "https://claude.ai/callback" }, nil ].each do |bad_uris|
      doc = @valid_doc.merge("redirect_uris" => bad_uris)

      error = assert_raises(Oauth::ClientIdMetadataResolver::Error, "#{bad_uris.inspect} should be rejected") do
        Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: ActiveSupport::Cache::NullStore.new, fetcher: stub_fetcher(doc))
      end

      assert_equal :invalid_redirect_uris, error.code
    end
  end

  test "resolve enforces shared metadata validator rules" do
    empty_uris_error = assert_raises(Oauth::ClientIdMetadataResolver::Error) do
      Oauth::ClientIdMetadataResolver.resolve(
        @client_id,
        cache: ActiveSupport::Cache::NullStore.new,
        fetcher: stub_fetcher(@valid_doc.merge("redirect_uris" => []))
      )
    end
    assert_equal :redirect_uris_required, empty_uris_error.code

    bad_uri_error = assert_raises(Oauth::ClientIdMetadataResolver::Error) do
      Oauth::ClientIdMetadataResolver.resolve(
        @client_id,
        cache: ActiveSupport::Cache::NullStore.new,
        fetcher: stub_fetcher(@valid_doc.merge("redirect_uris" => [ "http://evil.example.com/cb" ]))
      )
    end
    assert_equal :invalid_redirect_uris, bad_uri_error.code

    bidi_error = assert_raises(Oauth::ClientIdMetadataResolver::Error) do
      Oauth::ClientIdMetadataResolver.resolve(
        @client_id,
        cache: ActiveSupport::Cache::NullStore.new,
        fetcher: stub_fetcher(@valid_doc.merge("client_name" => "Client\u202E"))
      )
    end
    assert_equal :invalid_client_name, bidi_error.code

    reserved_error = assert_raises(Oauth::ClientIdMetadataResolver::Error) do
      Oauth::ClientIdMetadataResolver.resolve(
        @client_id,
        cache: ActiveSupport::Cache::NullStore.new,
        fetcher: stub_fetcher(@valid_doc.merge("client_name" => "Sure"))
      )
    end
    assert_equal :reserved_client_name, reserved_error.code
  end

  test "resolve caches valid documents for 1 hour by default" do
    cache = ActiveSupport::Cache::MemoryStore.new
    fetcher = mock("fetcher")
    fetcher.expects(:get).twice.returns(json_response(@valid_doc))

    Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: cache, fetcher: fetcher)
    travel 30.minutes do
      Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: cache, fetcher: fetcher)
    end
    travel 61.minutes do
      Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: cache, fetcher: fetcher)
    end
  end

  test "resolve clamps Cache-Control max-age between 5 minutes and 24 hours" do
    # Short max-age (60s) is clamped up to 5 minutes.
    short_cache = ActiveSupport::Cache::MemoryStore.new
    short_fetcher = mock("short_fetcher")
    short_fetcher.expects(:get).twice.returns(json_response(@valid_doc, cache_control: "public, max-age=60"))

    Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: short_cache, fetcher: short_fetcher)
    travel 4.minutes do
      Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: short_cache, fetcher: short_fetcher)
    end
    travel 6.minutes do
      Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: short_cache, fetcher: short_fetcher)
    end

    # Long max-age (48h) is clamped down to 24 hours.
    long_cache = ActiveSupport::Cache::MemoryStore.new
    long_fetcher = mock("long_fetcher")
    long_fetcher.expects(:get).twice.returns(json_response(@valid_doc, cache_control: "max-age=172800"))

    Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: long_cache, fetcher: long_fetcher)
    travel 23.hours do
      Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: long_cache, fetcher: long_fetcher)
    end
    travel 25.hours do
      Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: long_cache, fetcher: long_fetcher)
    end

    # Extension directives like x-max-age do not shadow max-age.
    ext_cache = ActiveSupport::Cache::MemoryStore.new
    ext_fetcher = mock("ext_fetcher")
    ext_fetcher.expects(:get).twice.returns(json_response(@valid_doc, cache_control: "x-max-age=86400, max-age=600"))

    Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: ext_cache, fetcher: ext_fetcher)
    travel 9.minutes do
      Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: ext_cache, fetcher: ext_fetcher)
    end
    travel 11.minutes do
      Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: ext_cache, fetcher: ext_fetcher)
    end
  end

  test "resolve skips caching when origin responds with Cache-Control no-store" do
    cache = ActiveSupport::Cache::MemoryStore.new
    fetcher = mock("fetcher")
    fetcher.expects(:get).twice.returns(json_response(@valid_doc, cache_control: "no-store"))

    Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: cache, fetcher: fetcher)
    Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: cache, fetcher: fetcher)
  end

  test "resolve briefly caches failed fetches for 1 minute without extending TTL on hit" do
    cache = ActiveSupport::Cache::MemoryStore.new
    fetcher = mock("fetcher")
    fetcher.expects(:get).twice.raises(Net::ReadTimeout, "timed out").then.returns(json_response(@valid_doc))

    error = assert_raises(Oauth::ClientIdMetadataResolver::Error) do
      Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: cache, fetcher: fetcher)
    end
    assert_equal :fetch_failed, error.code

    travel 30.seconds do
      cached_error = assert_raises(Oauth::ClientIdMetadataResolver::Error) do
        Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: cache, fetcher: fetcher)
      end
      assert_equal :fetch_failed, cached_error.code
    end

    # Total elapsed is 65s (> 1 minute from initial failure), so the negative
    # cache entry has expired even though it was hit at 30s.
    travel 65.seconds do
      metadata = Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: cache, fetcher: fetcher)
      assert_equal "Claude (claude.ai)", metadata.display_name
    end
  end

  test "resolve rejects a previously accepted document whose client_name changes to a reserved name after cache expiry" do
    cache = ActiveSupport::Cache::MemoryStore.new
    fetcher = mock("fetcher")
    fetcher.expects(:get)
      .twice
      .returns(json_response(@valid_doc))
      .then.returns(json_response(@valid_doc.merge("client_name" => "Sure")))

    metadata = Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: cache, fetcher: fetcher)
    assert_equal "Claude (claude.ai)", metadata.display_name

    travel 61.minutes do
      error = assert_raises(Oauth::ClientIdMetadataResolver::Error) do
        Oauth::ClientIdMetadataResolver.resolve(@client_id, cache: cache, fetcher: fetcher)
      end
      assert_equal :reserved_client_name, error.code
    end
  end

  private

    def json_response(doc, cache_control: nil)
      headers = { "content-type" => "application/json" }
      headers["cache-control"] = cache_control if cache_control
      PinnedHttp::Response.new(code: 200, headers: headers, body: doc.to_json)
    end

    def stub_fetcher(doc)
      stub_raw_fetcher(json_response(doc))
    end

    def stub_raw_fetcher(response)
      fetcher = Object.new
      fetcher.define_singleton_method(:get) { |_url, **_opts| response }
      fetcher
    end
end
