require "test_helper"

# The Docker Compose examples, read as a container would: each AI setting they (and the Helm
# chart) pass is one Sure reads, and Sure builds from them the setup their comments describe, with
# Pipelock in the paths they say it is.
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

    EXAMPLES.each do |file|
      web_env(file).each_key.grep(AI_SETTING).each do |name|
        assert sources.include?(name), "#{file} sets #{name}, which nothing reads"
      end
    end

    chart = File.read(Rails.root.join("charts/sure/templates/_env.tpl")).scan(/^- name: ([A-Z0-9_]+)$/).flatten
    (chart.grep(AI_SETTING) + YAML.load_file(Rails.root.join("charts/sure/values.yaml")).dig("rails", "settings").keys.grep(AI_SETTING)).each do |name|
      assert sources.include?(name), "the Helm chart sets #{name}, which nothing reads"
    end
  end

  test "the AI example as shipped chats on its Ollama model, directly, and sends cloud calls through Pipelock" do
    as_example("compose.example.ai.yml") do
      plan = Ai.plan(:chat, family: @user.family, user: @user)
      assert_equal "llama3.1:8b", plan.model.name
      assert_nil Ai::Transport::Http.proxy_for(plan.route.endpoint.base_url), "Ollama is on NO_PROXY"
      assert_equal PIPELOCK, Ai::Transport::Http.proxy_for("https://api.openai.com/v1")
      assert_equal :pgvector, Ai::Config.current.vector_store_backend
    end
  end

  test "the AI example's OpenClaw profile answers chat directly, in a session per chat" do
    as_example("compose.example.ai.yml", "EXTERNAL_ASSISTANT_TOKEN" => "gateway-token") do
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
    # The web service's environment, with each ${NAME:-default} taken from `given`, else its default.
    def web_env(file, given = {})
      compose = YAML.safe_load_file(Rails.root.join(file), aliases: true)
      compose.dig("services", "web", "environment").to_h.transform_values { interpolate(_1.to_s, given) }
    end

    def interpolate(value, given)
      value.gsub(/\$\{([A-Z0-9_]+)(?::?-([^}]*))?\}/) { given.fetch($1, $2.to_s) }
    end

    # Runs the block with only the example's settings, and `given` standing in for the operator's
    # .env, as Compose would interpolate them.
    def as_example(file, given = {})
      env = given.merge(web_env(file, given))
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
