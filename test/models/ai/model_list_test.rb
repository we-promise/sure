require "test_helper"

class Ai::ModelListTest < ActiveSupport::TestCase
  test "a custom address lists the server's own models, and none is one Sure knows" do
    list_at("http://gpu.local:8080/v1/models", %w[qwen3-8b gpt-4.1-mini])

    list = Ai::ModelList.new(ai_endpoints(:gpu).to_config)

    assert_nil list.problem
    assert_equal %w[gpt-4.1-mini qwen3-8b], list.entries.map(&:name)
    assert list.entries.none?(&:known?), "the same name may be another model there"
  end

  test "a model on a Jev server starts as a judge, with nothing to check" do
    jev = ai_endpoints(:gpu).to_config.with(protocol: :jev, preset: nil, base_url: "https://jev.example/zen")

    assert_equal [ { "capabilities" => %w[judge], "name" => "jev-free" }, :known ], Ai::ModelList.new(jev).described_start("jev-free")
  end

  test "a provider in the registry fills in what its models can do, and leaves out those no feature uses" do
    list_at("https://api.openai.com/v1/models", %w[gpt-4.1-mini whisper-1 gpt-brand-new])

    list = Ai::ModelList.new(ai_endpoints(:openai).to_config)

    assert_equal %w[gpt-4.1-mini gpt-brand-new], list.entries.map(&:name)
    assert_includes find(list, "gpt-4.1-mini").attributes["capabilities"], "tools"
    assert_equal Ai::Routes::PAGE_FEATURES, find(list, "gpt-4.1-mini").features
    assert_not find(list, "gpt-brand-new").known?
  end

  test "OpenRouter lists what the key's account may use, and everything without a key" do
    openrouter = ai_endpoints(:openai).to_config.with(preset: :openrouter, base_url: nil)
    own = list_at("https://openrouter.ai/api/v1/models/user", %w[openai/gpt-4.1-mini])
    all = list_at("https://openrouter.ai/api/v1/models", %w[openai/gpt-4.1-mini])

    Ai::ModelList.new(openrouter).entries
    assert_requested own
    Ai::ModelList.new(openrouter.with(api_key: nil)).entries
    assert_requested all.with { |request| request.headers.exclude?("Authorization") }
  end

  test "Gemini's names lose the prefix its list has" do
    gemini = ai_endpoints(:openai).to_config.with(preset: :gemini, base_url: "https://generativelanguage.googleapis.com/v1beta/openai")
    list_at("https://generativelanguage.googleapis.com/v1beta/openai/models", %w[models/gemini-2.5-flash])

    entry = find(Ai::ModelList.new(gemini), "gemini-2.5-flash")
    assert entry&.known?
  end

  test "Anthropic's list is read page by page" do
    anthropic = Ai::Config::Endpoint.new(name: "claude", protocol: :anthropic, preset: :anthropic, api_key: "sk-ant")
    stub_request(:get, "https://api.anthropic.com/v1/models?limit=1000")
      .to_return_json(body: { data: [ { id: "claude-sonnet-5-5" } ], has_more: true, last_id: "claude-sonnet-5-5" })
    stub_request(:get, "https://api.anthropic.com/v1/models?after_id=claude-sonnet-5-5&limit=1000")
      .to_return_json(body: { data: [ { id: "claude-haiku-5-5" } ], has_more: false, last_id: "claude-haiku-5-5" })

    list = Ai::ModelList.new(anthropic)

    assert_equal %w[claude-haiku-5-5 claude-sonnet-5-5], list.entries.map(&:name)
    assert_requested :get, "https://api.anthropic.com/v1/models?limit=1000", headers: { "X-Api-Key" => "sk-ant" }
  end

  test "an agent lists its own models, through its chat address" do
    list_at("https://agent.example.test/v1/models", %w[openclaw/main openclaw/other])

    list = Ai::ModelList.new(ai_endpoints(:agent).to_config)

    assert_equal %w[openclaw/main openclaw/other], list.entries.map(&:name)
  end

  test "Jev, which has no list, offers its preset's models" do
    assert_equal %w[jev-latest], Ai::ModelList.new(ai_endpoints(:jev).to_config).entries.map(&:name)
  end

  test "when the server can't list, the problem is named and the registry's names stand in" do
    openai = ai_endpoints(:openai).to_config
    url = "https://api.openai.com/v1/models"

    stub_request(:get, url).to_return(status: 401, body: { error: { message: "Incorrect API key provided: test-key" } }.to_json)
    list = nil
    logged = capture_log { list = Ai::ModelList.new(openai).tap(&:entries) }
    assert_equal :unauthorized, list.problem
    assert find(list, "gpt-4.1-mini").known?
    assert_not_includes logged, "test-key"

    stub_request(:get, url).to_timeout
    assert_equal :unreachable, Ai::ModelList.new(openai).problem
    stub_request(:get, url).to_return(status: 200, body: "<html>")
    assert_equal :unreachable, Ai::ModelList.new(openai).problem

    stub_request(:get, "http://gpu.local:8080/v1/models").to_return(status: 404)
    list = Ai::ModelList.new(ai_endpoints(:gpu).to_config)
    assert_equal [ :unreachable, [] ], [ list.problem, list.entries ]
  end

  test "listing may run in a web request, and records no usage" do
    list_at("http://gpu.local:8080/v1/models", %w[qwen3-8b])

    assert_no_difference -> { LlmUsage.count } do
      Fiber.new(storage: {}) { assert_equal %w[qwen3-8b], Ai::Transport.for(ai_endpoints(:gpu).to_config).list_models }.resume
    end
  end

  test "a model is started from what Sure knows of it, else the preset's defaults, without asking the server" do
    list = Ai::ModelList.new(ai_endpoints(:openai).to_config)

    assert_equal 1536, list.starting_point("text-embedding-3-small")["embedding_dimensions"]
    assert_equal({ "name" => "gpt-brand-new" }, list.starting_point("gpt-brand-new"))
  end

  private
    def find(list, name) = list.entries.find { _1.name == name }

    def list_at(url, names) = stub_request(:get, url).to_return_json(body: { object: "list", data: names.map { { id: _1, object: "model" } } })

    def capture_log
      io = StringIO.new
      Rails.stubs(:logger).returns(ActiveSupport::Logger.new(io))
      yield
      io.string
    ensure
      Rails.unstub(:logger)
    end
end
