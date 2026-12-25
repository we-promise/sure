require "test_helper"

class Eval::ProviderFactoryTest < ActiveSupport::TestCase
  test "a run on the install's own server measures it as production calls it" do
    endpoint = ai_endpoint(name: "openai_compatible", base_url: "https://gateway.example.test/v1",
                           extra_headers: { "X-Gateway-Key" => "tenant-1" }, responses_api: true)
    installed = ai_model(endpoint:, name: "qwen3", max_output_tokens: 700, batch_size: 7, context_window: 9000)

    client = Ai::Config.with(AiTestHelper.build_ai_config([ installed ], {})) { Eval::ProviderFactory.build(provider: "openai", model: "qwen3") }
    model = client.ai_config(:categorize).models.sole

    assert_equal({ "X-Gateway-Key" => "tenant-1" }, model.endpoint.extra_headers)
    assert model.endpoint.responses_api
    assert_equal [ 700, 7, 9000 ], [ model.max_output_tokens, model.batch_size, model.context_window ]
  end

  test "a run uses the installed endpoint that lists its model, whatever the endpoint's name" do
    kilo = ai_model(endpoint: ai_endpoint(name: "kilo", base_url: "https://kilo.example.test/v1", api_key: "kilo-key"), name: "haiku")
    other = ai_model(endpoint: ai_endpoint(name: "openai", base_url: "https://api.openai.com/v1", api_key: "openai-key"), name: "gpt-4.1")

    client = Ai::Config.with(AiTestHelper.build_ai_config([ other, kilo ], {})) { Eval::ProviderFactory.build(provider: "openai", model: "haiku") }

    assert_equal "kilo", client.ai_config(:categorize).endpoints.sole.name
  end

  test "a run that names an installed server uses that server's key, whoever else lists its model" do
    gateway = ai_model(endpoint: ai_endpoint(name: "gateway", base_url: "https://gateway.example.test/v1", api_key: "gateway-key"), name: "gpt-4.1")
    openai = ai_model(endpoint: ai_endpoint(name: "openai", base_url: "https://api.openai.com/v1", api_key: "openai-key"), name: "other")

    client = Ai::Config.with(AiTestHelper.build_ai_config([ gateway, openai ], {})) do
      Eval::ProviderFactory.build(provider: "openai", model: "gpt-4.1", config: { uri_base: "https://api.openai.com/v1" })
    end

    assert_equal "openai-key", client.ai_config(:categorize).endpoints.sole.api_key
  end

  test "a run that names one tenant of a gateway never gets another tenant's key" do
    a, b = %w[a b].map { |tenant| ai_model(endpoint: ai_endpoint(name: tenant, base_url: "https://gateway.example.test/v1?tenant=#{tenant}", api_key: "key-#{tenant}"), name: "m") }

    client = Ai::Config.with(AiTestHelper.build_ai_config([ a, b ], {})) do
      Eval::ProviderFactory.build(provider: "openai", model: "m", config: { uri_base: "https://gateway.example.test/v1?tenant=b" })
    end

    assert_equal "key-b", client.ai_config(:categorize).endpoints.sole.api_key
  end

  test "a run on a model no endpoint lists uses the install's only compatible endpoint" do
    gateway = ai_model(endpoint: ai_endpoint(name: "vercel", base_url: "https://gateway.example.test/v1", api_key: "gateway-key"), name: "listed")

    client = Ai::Config.with(AiTestHelper.build_ai_config([ gateway ], {})) { Eval::ProviderFactory.build(provider: "openai", model: "openai/gpt-4.1-mini") }

    assert_equal "https://gateway.example.test/v1", client.ai_config(:categorize).endpoints.sole.base_url
  end

  test "a run on another server without its own token is refused, so the install's key never reaches it" do
    endpoint = ai_endpoint(name: "openai_compatible", base_url: "https://gateway.example.test/v1", api_key: "installed-key")

    error = assert_raises(Eval::ProviderFactory::Error) do
      Ai::Config.with(AiTestHelper.build_ai_config([ ai_model(endpoint:, name: "qwen3") ], {})) do
        Eval::ProviderFactory.build(provider: "openai", model: "qwen3", config: { uri_base: "https://other.example.test/v1" })
      end
    end
    assert_equal "OpenAI access token not configured", error.message
  end

  test "a run with its own token on the configured gateway keeps the gateway's static headers" do
    with_env_overrides("OPENAI_URI_BASE" => "http://gateway.lan:4000/v1", "OPENAI_ACCESS_TOKEN" => nil,
                       "OPENAI_EXTRA_HEADERS" => { "X-Tenant" => "home", "X-Session" => "{session_id}" }.to_json) do
      client = Ai::Config.with(Ai::Config.new) do
        Eval::ProviderFactory.build(provider: "openai", model: "m", config: { access_token: "run-token" })
      end

      assert_equal({ "X-Tenant" => "home" }, client.ai_config(:categorize).endpoints.sole.extra_headers)
    end
  end

  test "runners slice samples by the measured model's batch size, not the installed route's" do
    installed = ai_model(endpoint: ai_endpoint(name: "openai_compatible"), name: "small", batch_size: 5)
    config = AiTestHelper.build_ai_config([ installed ], { categorize: %w[openai_compatible/small] })

    Ai::Config.with(config) do
      client = Eval::ProviderFactory.build(provider: "openai", model: "other", config: { uri_base: "http://127.0.0.1:8080/v1", access_token: "t" })

      assert_equal Ai::Config::Model::DEFAULT_BATCH_SIZE, Eval::GenerationClient.batch_size_for(client, :categorize)
      assert_equal 5, Eval::GenerationClient.batch_size_for(Object.new, :categorize)
    end
  end

  test "a native OpenAI host gets no local-model context window" do
    client = Eval::ProviderFactory.build(provider: "openai", model: "gpt-4.1", config: { uri_base: "https://us.api.openai.com/v1", access_token: "t" })

    assert_nil client.ai_config(:categorize).models.sole.context_window
  end

  # Static headers only: the session header is per chat, and an eval chat has none.
  test "an eval endpoint gets OPENAI_EXTRA_HEADERS on the configured gateway only" do
    use_no_ai
    headers = '{"X-Gateway-Key":"tenant-1","X-Session":"{session_id}"}'

    with_env_overrides("OPENAI_EXTRA_HEADERS" => headers, "OPENAI_URI_BASE" => "https://gateway.example.test/v1") do
      gateway = Eval::ProviderFactory.build(provider: "openai", model: "qwen3", config: { access_token: "t" })
      other = Eval::ProviderFactory.build(provider: "openai", model: "qwen3",
                                          config: { uri_base: "https://other.example.test/v1", access_token: "t" })

      assert_equal({ "X-Gateway-Key" => "tenant-1" }, endpoint_headers(gateway))
      assert_empty endpoint_headers(other)
    end
  end

  test "the gateway written with its default port still gets OPENAI_EXTRA_HEADERS" do
    use_no_ai
    with_env_overrides("OPENAI_EXTRA_HEADERS" => '{"X-Gateway-Key":"tenant-1"}', "OPENAI_URI_BASE" => "https://gateway.example.test/v1") do
      client = Eval::ProviderFactory.build(provider: "openai", model: "qwen3",
                                           config: { uri_base: "https://gateway.example.test:443/v1", access_token: "t" })

      assert_equal({ "X-Gateway-Key" => "tenant-1" }, endpoint_headers(client))
    end
  end

  private
    def endpoint_headers(client) = client.ai_config(:chat).endpoints.sole.extra_headers
end
