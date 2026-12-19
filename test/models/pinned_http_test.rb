require "test_helper"

class PinnedHttpTest < ActiveSupport::TestCase
  test "checked_addresses prefers IPv4 and normalizes IPv4-mapped IPv6 addresses" do
    resolver = ->(_host) { [ "2606:2800:220:1::1", "::ffff:93.184.216.34" ] }

    addresses = PinnedHttp.checked_addresses("https://example.com/client.json", resolver: resolver)

    assert_equal [ "93.184.216.34", "2606:2800:220:1::1" ], addresses
  end

  test "checked_addresses rejects non-public addresses under the default policy" do
    [
      "127.0.0.1",
      "10.0.0.1",
      "192.168.1.10",
      "169.254.169.254",
      "100.64.0.1",
      "::1",
      "fd00:ec2::254",
      "::ffff:169.254.169.254",
      "64:ff9b::a9fe:a9fe"
    ].each do |address|
      resolver = ->(_host) { [ address ] }

      assert_raises(PinnedHttp::DisallowedAddressError, "#{address} should be rejected") do
        PinnedHttp.checked_addresses("https://example.com/client.json", resolver: resolver)
      end
    end
  end

  test "checked_addresses supports a caller-supplied address policy" do
    resolver = ->(_host) { [ "192.168.1.20" ] }

    addresses = PinnedHttp.checked_addresses(
      "http://bridge.lan/simplefin",
      schemes: %w[http https],
      resolver: resolver,
      allow_address: ->(_address) { true }
    )

    assert_equal [ "192.168.1.20" ], addresses
  end

  test "checked_addresses rejects disallowed schemes and invalid URLs" do
    assert_raises(PinnedHttp::InvalidUrlError) do
      PinnedHttp.checked_addresses("http://example.com/client.json")
    end

    assert_raises(PinnedHttp::InvalidUrlError) do
      PinnedHttp.checked_addresses("file:///etc/passwd")
    end

    assert_raises(PinnedHttp::InvalidUrlError) do
      PinnedHttp.checked_addresses("not a url")
    end
  end

  test "checked_addresses raises UnresolvableHostError on empty or failing DNS lookup" do
    assert_raises(PinnedHttp::UnresolvableHostError) do
      PinnedHttp.checked_addresses("https://example.com/client.json", resolver: ->(_host) { [] })
    end

    assert_raises(PinnedHttp::UnresolvableHostError) do
      PinnedHttp.checked_addresses(
        "https://example.com/client.json",
        resolver: ->(_host) { raise SocketError, "getaddrinfo failed" }
      )
    end
  end

  test "checked_addresses with resolve: false checks IP literals without DNS resolution" do
    resolver = ->(_host) { flunk("resolver should not be called") }

    assert_raises(PinnedHttp::DisallowedAddressError) do
      PinnedHttp.checked_addresses("https://169.254.169.254/latest", resolve: false, resolver: resolver)
    end

    assert_equal [], PinnedHttp.checked_addresses("https://example.com/client.json", resolve: false, resolver: resolver)
  end

  test "request_options pins address, disables redirects, and keeps proxy for https" do
    with_proxy_env do
      options = PinnedHttp.request_options("https://example.com/client.json", address: "93.184.216.34", timeout: 5)

      assert_equal false, options[:follow_redirects]
      assert_equal PinnedHttp::ConnectionAdapter, options[:connection_adapter]
      assert_equal({ ipaddr: "93.184.216.34" }, options[:connection_adapter_options])
      assert_equal 5, options[:timeout]
      assert_not options.key?(:http_proxyaddr)
    end
  end

  test "request_options bypasses proxy for plain http" do
    options = PinnedHttp.request_options("http://bridge.lan/info", address: "192.168.1.20")

    assert options.key?(:http_proxyaddr)
    assert_nil options[:http_proxyaddr]
  end

  test "request_options applies HTTPS_PROXY and respects NO_PROXY for https" do
    with_proxy_env("HTTPS_PROXY" => "http://user+1:p%40ss+word@pipelock:8888", "NO_PROXY" => "internal.example.com") do
      proxied = PinnedHttp.request_options("https://example.com/client.json", address: "93.184.216.34")
      assert_equal "pipelock", proxied[:http_proxyaddr]
      assert_equal 8888, proxied[:http_proxyport]
      assert_equal "user+1", proxied[:http_proxyuser]
      assert_equal "p@ss+word", proxied[:http_proxypass]

      bypassed = PinnedHttp.request_options("https://internal.example.com/client.json", address: "93.184.216.34")
      assert_not bypassed.key?(:http_proxyaddr)
    end
  end

  test "ConnectionAdapter pins Net::HTTP#ipaddr while preserving hostname" do
    http = PinnedHttp::ConnectionAdapter.new(
      URI("https://example.com/client.json"),
      connection_adapter_options: { ipaddr: "93.184.216.34" }
    ).connection

    assert_equal "93.184.216.34", http.ipaddr
    assert_equal "example.com", http.address
  end

  test "get falls back to the next checked address on connection error" do
    resolver = ->(_host) { [ "93.184.216.34", "93.184.216.35" ] }
    client = mock("http_client")
    sequence = sequence("addresses")

    client.expects(:get)
      .with("https://example.com/client.json", has_entry(connection_adapter_options: { ipaddr: "93.184.216.34" }))
      .in_sequence(sequence)
      .raises(Errno::ECONNREFUSED)
    client.expects(:get)
      .with("https://example.com/client.json", has_entry(connection_adapter_options: { ipaddr: "93.184.216.35" }))
      .in_sequence(sequence)
      .returns(OpenStruct.new(code: 200, headers: { "content-type" => "application/json" }, body: "{}"))

    response = PinnedHttp.get("https://example.com/client.json", resolver: resolver, client: client)

    assert_equal 200, response.code
    assert_equal "{}", response.body
  end

  test "get raises ResponseTooLargeError when streamed body exceeds max_bytes" do
    resolver = ->(_host) { [ "93.184.216.34" ] }
    client = Object.new
    client.define_singleton_method(:get) do |_url, **_opts, &block|
      block.call("a" * 60)
      block.call("b" * 60)
      OpenStruct.new(code: 200, headers: {}, body: "")
    end

    assert_raises(PinnedHttp::ResponseTooLargeError) do
      PinnedHttp.get("https://example.com/client.json", resolver: resolver, client: client, max_bytes: 100)
    end
  end

  test "get raises ResponseTooLargeError when unstreamed response body exceeds max_bytes" do
    resolver = ->(_host) { [ "93.184.216.34" ] }
    client = mock("http_client")
    client.expects(:get).returns(OpenStruct.new(code: 200, headers: {}, body: "x" * 101))

    assert_raises(PinnedHttp::ResponseTooLargeError) do
      PinnedHttp.get("https://example.com/client.json", resolver: resolver, client: client, max_bytes: 100)
    end
  end

  test "get enforces an overall monotonic deadline across streamed chunks" do
    resolver = ->(_host) { [ "93.184.216.34" ] }
    PinnedHttp.stubs(:monotonic_time).returns(100.0, 100.1, 106.0)
    client = Object.new
    client.define_singleton_method(:get) do |_url, **_opts, &block|
      block.call("chunk")
      OpenStruct.new(code: 200, headers: {}, body: "")
    end

    assert_raises(Net::ReadTimeout) do
      PinnedHttp.get("https://example.com/client.json", resolver: resolver, client: client, timeout: 5)
    end
  end

  private

    def with_proxy_env(overrides = {})
      keys = %w[HTTPS_PROXY https_proxy NO_PROXY no_proxy]
      originals = keys.index_with { |key| ENV[key] }
      keys.each { |key| ENV.delete(key) }
      overrides.each { |key, value| ENV[key] = value }
      yield
    ensure
      originals.each { |key, value| ENV[key] = value }
    end
end
