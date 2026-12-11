require "test_helper"

class Ai::Transport::HttpTest < ActiveSupport::TestCase
  Http = Ai::Transport::Http
  PROXY = "http://proxy.internal:8888"

  test "HTTPS_PROXY is used, then HTTP_PROXY, whatever the target's scheme" do
    assert_equal PROXY, Http.proxy_for("https://api.anthropic.com", env: { "HTTPS_PROXY" => PROXY })
    assert_equal PROXY, Http.proxy_for("http://llm.lan:8080", env: { "HTTPS_PROXY" => PROXY })
    assert_equal PROXY, Http.proxy_for("https://api.openai.com", env: { "HTTP_PROXY" => PROXY })
    assert_equal "http://a:1", Http.proxy_for("https://x.test", env: { "HTTPS_PROXY" => "http://a:1", "HTTP_PROXY" => "http://b:2" })
    assert_nil Http.proxy_for("https://api.openai.com", env: {})
  end

  test "loopback is never proxied, as Ruby's own lookup doesn't" do
    env = { "HTTPS_PROXY" => PROXY }

    %w[http://127.0.0.1:8080 http://127.1.2.3:11434 http://localhost:1234 http://[::1]:8080].each do |url|
      assert_nil Http.proxy_for(url, env:), url
    end
  end

  test "NO_PROXY=* sends every host direct" do
    assert_nil Http.proxy_for("https://api.openai.com", env: { "HTTPS_PROXY" => PROXY, "NO_PROXY" => "*" })
    assert_nil Http.proxy_for("http://llm.lan:8080", env: { "HTTP_PROXY" => PROXY, "no_proxy" => " * " })
  end

  test "the models list goes to the same server as the chat calls it checks" do
    full = Ai::Config::Endpoint.new(name: "gw", protocol: :compatible, base_url: "https://gw.example.test/v1/chat/completions", api_key: "k")
    openrouter = Ai::Config::Endpoint.new(name: "or", protocol: :compatible, preset: :openrouter, api_key: "or-key")
    stub_request(:get, "https://gw.example.test/v1/models").to_return(status: 200, body: { data: [] }.to_json, headers: { "Content-Type" => "application/json" })
    stub_request(:get, "https://openrouter.ai/api/v1/models").to_return(status: 200, body: { data: [] }.to_json, headers: { "Content-Type" => "application/json" })

    Http.openai_client(full).models.list
    Http.openai_client(openrouter).models.list

    assert_requested :get, "https://gw.example.test/v1/models"
    assert_requested :get, "https://openrouter.ai/api/v1/models", headers: { "Authorization" => "Bearer or-key" }
    assert_not_requested :get, %r{api\.openai\.com}
  end

  test "the models list of an endpoint without a key sends no Authorization" do
    keyless = Ai::Config::Endpoint.new(name: "llama", protocol: :compatible, base_url: "http://llama.lan:8080/v1")
    stub_request(:get, "http://llama.lan:8080/v1/models").to_return(status: 200, body: { data: [] }.to_json, headers: { "Content-Type" => "application/json" })

    Http.openai_client(keyless).models.list

    assert_requested(:get, "http://llama.lan:8080/v1/models") { |request| !request.headers.key?("Authorization") }
  end

  test "net_http_proxy returns a URI for Net::HTTP" do
    uri = Http.net_http_proxy("https://agent.example.test", env: { "HTTPS_PROXY" => "http://user:pw@proxy.internal:8888" })

    assert_equal [ "proxy.internal", 8888, "user", "pw" ], [ uri.host, uri.port, uri.user, uri.password ]
  end

  test "a malformed proxy is warned about and ignored, not crashed on" do
    Rails.logger.expects(:warn).with(regexp_matches(/Invalid proxy URL/))

    assert_nil Http.proxy_or_warn("https://api.openai.com", env: { "HTTPS_PROXY" => "://bogus" })
  end

  test "headers leave out per-chat {session_id} values" do
    endpoint = ai_endpoint(extra_headers: { "X-Team" => "home", "X-Session" => "sure-{session_id}" })

    assert_equal({ "X-Team" => "home" }, Http.headers(endpoint))
  end

  test "the ruby-openai client gets the endpoint's settings and the resolved proxy" do
    endpoint = ai_endpoint(base_url: "https://llm.example.test/v1", extra_headers: { "X-Team" => "home" }, timeout_seconds: 7)

    with_env_overrides("HTTPS_PROXY" => PROXY, "NO_PROXY" => nil, "no_proxy" => nil) do
      client = Http.openai_client(endpoint)
      connection = Faraday.new.tap { client.faraday_middleware.call(_1) }

      assert_equal 7, client.request_timeout
      assert_equal({ "X-Team" => "home" }, client.extra_headers)
      assert_equal URI(PROXY), connection.proxy.uri
    end
  end

  test "a direct client stops Faraday's own proxy lookup" do
    endpoint = ai_endpoint(base_url: "http://127.0.0.1:8080/v1")

    with_env_overrides("HTTP_PROXY" => PROXY) do
      connection = Faraday.new.tap { Http.openai_client(endpoint).faraday_middleware.call(_1) }

      assert_nil connection.proxy
    end
  end

  test "a chat turn's connection shut during a TLS read is the turn's cancel, not an unreachable host" do
    cutoff = Ai::Transport::Cutoff.new
    cutoff.stubs(:cut?).returns(true)
    Faraday::Adapter::NetHttp.any_instance.stubs(:call).raises(Faraday::SSLError, "SSL_read: unexpected eof while reading")
    env = Faraday::Env.new.tap { _1.request_headers = {} }

    assert_raises(RubyLLM::CancelledError) do
      Ai::Transport::Cutoff.during(cutoff) { Ai::Transport::Http::ProxyNetHttp.new(->(_) { }).call(env) }
    end
  end
end
