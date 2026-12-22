require "test_helper"

# The Docker Compose examples, read as a container would: each AI setting they (and the Helm
# chart) pass is one Sure reads, and Sure builds from them the setup their comments describe, with
# Pipelock in the paths they say it is. The AI example mounts config/ai.example.yml on the worker
# with AI_CONFIG left off; its tests uncomment the file and AI_CONFIG, as an operator would.
class ComposeExamplesTest < ActiveSupport::TestCase
  include AiLegacySetups

  EXAMPLES = %w[compose.example.yml compose.example.ai.yml].freeze
  AI_SETTING = /\A(OPENAI_|ANTHROPIC_|LLM_|AI_|ASSISTANT_|EXTERNAL_ASSISTANT_|EMBEDDING_|VECTOR_STORE_|MCP_|JEV_)/
  PIPELOCK = "http://pipelock:8888".freeze
  OPENCLAW_URL = "http://openclaw:18789/v1/chat/completions".freeze

  setup do
    @user = users(:family_admin)
    @user.update!(ai_enabled: true)
  end

  test "every AI setting the examples and the Helm chart pass is one Sure reads" do
    sources = Dir[Rails.root.join("{app,config,lib}/**/*.rb")].reject { _1.include?("/lib/rubocop/") }.map { File.read(_1) }.join("\n")

    EXAMPLES.product(%w[web worker]).each do |file, service|
      service_env(file, service).each_key.grep(AI_SETTING).each do |name|
        assert sources.include?(name), "#{file} sets #{name} on #{service}, which nothing reads"
      end
    end

    chart = File.read(Rails.root.join("charts/sure/templates/_env.tpl")).scan(/^- name: ([A-Z0-9_]+)$/).flatten
    (chart.grep(AI_SETTING) + YAML.load_file(Rails.root.join("charts/sure/values.yaml")).dig("rails", "settings").keys.grep(AI_SETTING)).each do |name|
      assert sources.include?(name), "the Helm chart sets #{name}, which nothing reads"
    end
  end

  test "the AI example as shipped leaves AI to the settings pages" do
    worker = service_env("compose.example.ai.yml", "worker")
    mount = YAML.safe_load_file(Rails.root.join("compose.example.ai.yml"), aliases: true).dig("services", "worker", "volumes")

    assert_includes mount, "./ai.example.yml:/rails/config/ai.yml:ro"
    assert_nil worker["AI_CONFIG"], "AI_CONFIG stays commented out, so the mounted file isn't read"
    assert_not Ai::LegacyEnvConfig.configured_by_env?(worker), "no deprecated AI variable makes the pages read-only"
    as_example("compose.example.ai.yml") do
      assert_equal :not_configured, Ai.availability(:chat, family: @user.family, user: @user).reason
    end
  end

  test "the AI example's config file doesn't load with the gateway token unset, rather than send the gateway's fallback" do
    error = assert_raises(Ai::Config::Structure::Invalid) { with_ai_config_file("compose.example.ai.yml", "OPENCLAW_GATEWAY_TOKEN" => nil) { } }
    assert_match "OPENCLAW_GATEWAY_TOKEN", error.message
  end

  test "the AI example with its config file uncommented chats on its Ollama model, directly, and sends cloud calls through Pipelock" do
    with_ai_config_file("compose.example.ai.yml") do
      plan = Ai.plan(:chat, family: @user.family, user: @user)
      assert_equal "llama3.1:8b", plan.model.name
      assert_nil Ai::Transport::Http.proxy_for(plan.route.endpoint.base_url), "Ollama is on NO_PROXY"
      assert_equal PIPELOCK, Ai::Transport::Http.proxy_for("https://api.openai.com/v1")
      assert_equal :pgvector, Ai::Config.current.vector_store_backend
    end
  end

  test "the AI example's OpenClaw profile answers chat directly, in a session per chat" do
    with_ai_config_file("compose.example.ai.yml", "OPENCLAW_GATEWAY_TOKEN" => "gateway-token") do
      @user.family.update!(assistant_type: "external")
      endpoint = Ai.plan(:chat, family: @user.family, user: @user).route.endpoint
      assert endpoint.agent?
      assert_nil Ai::Transport::Http.proxy_for(endpoint.base_url), "openclaw is on NO_PROXY, so Pipelock's tunnel limit doesn't cut a slow first turn"

      chat = @user.chats.create!(title: "Compose")
      chat.messages.create!(role: "user", content: "What's my balance?")
      sent = stub_request(:post, OPENCLAW_URL)
        .with(headers: { "Authorization" => "Bearer gateway-token", "X-Openclaw-Agent-Id" => "main", "X-Openclaw-Session-Key" => "sure-chat-#{chat.id}" })
        .to_return(status: 200, headers: { "Content-Type" => "text/event-stream" }, body: sse("You have $300."))

      ChatResponseJob.perform_now(chat)

      assert_requested sent
      assert_equal "You have $300.", chat.messages.where(role: "assistant").sole.content
    end
  end

  test "the base example, given an OpenAI key, chats on OpenAI directly" do
    as_example("compose.example.yml", "OPENAI_ACCESS_TOKEN" => "sk-test") do
      plan = Ai.plan(:chat, family: @user.family, user: @user)
      assert_equal "openai", plan.route.endpoint.name.to_s
      assert_nil Ai::Transport::Http.proxy_for("https://api.openai.com/v1")
    end
  end

  test "the base example without a key has no chat" do
    as_example("compose.example.yml") do
      assert_equal :not_configured, Ai.availability(:chat, family: @user.family, user: @user).reason
    end
  end

  private
    # A service's environment, with each ${NAME:-default} taken from `given`, else its default.
    def service_env(file, service, given = {})
      compose = YAML.safe_load_file(Rails.root.join(file), aliases: true)
      compose.dig("services", service, "environment").to_h.transform_values { interpolate(_1.to_s, given) }
    end

    # Innermost first, so a default that is itself a ${NAME:-default} resolves too.
    def interpolate(value, given)
      loop do
        resolved = value.gsub(/\$\{([A-Z0-9_]+)(?::?-([^${}]*))?\}/) { given.fetch($1, $2.to_s) }
        return resolved if resolved == value

        value = resolved
      end
    end

    # Runs the block with the example's worker environment, AI_CONFIG set and its mounted
    # config/ai.example.yml uncommented, as an operator turning the file on would. The file's
    # keys and the gateway token get stand-ins: an unset ${VAR} stops the load.
    def with_ai_config_file(file, given = {})
      env = { "AI_KEY_OPENAI" => "sk-openai", "AI_KEY_JEV" => "jev-key", "OPENCLAW_GATEWAY_TOKEN" => "gateway-token" }.merge(given)
      env = env.merge(service_env(file, "worker", env))
      @user.family.update!(assistant_type: "builtin")
      proxies = %w[HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy].index_with { nil }
      Tempfile.create([ "ai", ".yml" ]) do |config|
        config.write(Rails.root.join("config/ai.example.yml").read.gsub(/^# /, ""))
        config.close
        with_env_overrides(CONTROLLED.index_with { nil }.merge(proxies).merge(env.transform_values(&:presence))) do
          Ai::ConfigLoader.load!(Ai::ConfigFile.parse(config.path), source: :config_file)
          yield
        end
      end
    end

    # Runs the block with only the example's settings, and `given` standing in for the operator's
    # .env, as Compose would interpolate them.
    def as_example(file, given = {})
      env = given.merge(service_env(file, "web", given))
      @user.family.update!(assistant_type: "builtin")
      Ai::LegacyEnvConfig::SETTING_FIELDS.map { _1 == :llm_provider ? :raw_llm_provider : _1 }.each { Setting.stubs(_1).returns(nil) }
      proxies = %w[HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy].index_with { nil }
      # The worker shares the web service's environment and loads its AI variables at boot.
      with_legacy_ai_env(CONTROLLED.index_with { nil }.merge(proxies).merge(env.transform_values(&:presence))) { yield }
    end

    def sse(text)
      [ { choices: [ { index: 0, delta: { content: text } } ] }, { choices: [ { index: 0, delta: {}, finish_reason: "stop" } ] } ]
        .map { "data: #{_1.to_json}\n\n" }.join + "data: [DONE]\n\n"
    end
end
