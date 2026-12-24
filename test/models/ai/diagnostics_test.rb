require "test_helper"

class Ai::DiagnosticsTest < ActiveSupport::TestCase
  MARKER = "LEAKMARKER".freeze

  setup do
    Setting.ai_config_digest = "0123456789abcdef"
    local = ai_endpoint(name: "#{MARKER}-box", base_url: "http://#{MARKER}-user:#{MARKER}@#{MARKER}.lan:8080/v1?k=#{MARKER}", api_key: MARKER,
                        location: :local, extra_headers: { MARKER => MARKER })
    agent = ai_endpoint(name: "#{MARKER}-agent", base_url: "https://#{MARKER}.example/v1", api_key: MARKER, agent: true,
                        agent_settings: { "agent_id" => MARKER, "allowed_emails" => [ "#{MARKER}@example.com" ] })
    @local = ai_model(name: "/home/#{MARKER}/models/qwen3.gguf", endpoint: local, capabilities: %i[tools], context_window: 32_768)
    routes = { categorize: [ @local ], chat: [ ai_model(name: MARKER, endpoint: agent) ] }
    Ai::Config.override = Ai::Config.new(
      endpoints: [ local, agent ], models: routes.values.flatten,
      routes: routes.to_h { |feature, models| [ feature, models.map { Ai::Route.new(feature:, model: _1) } ] }
    )
    families(:dylan_family).update!(name: MARKER)
  end

  test "nothing that names the operator, a household or a secret is in it" do
    Ai::Health::Report.store(@local, results: { chat: failed, tools: passed }, context_window: 4096)
    Ai::DownMarks.mark(Ai::Route.new(feature: :probe, model: @local), Ai::Error::Unreachable.new(MARKER))
    LlmUsage.create!(family: families(:dylan_family), provider: "#{MARKER}-box", model: MARKER, operation: "categorize", status: "failed",
                     metadata: { error_class: "Ai::Error::Timeout", error: MARKER, message: MARKER })
    Sidekiq::ProcessSet.stubs(:new).returns([ stub(identity: "#{MARKER}:1:x", labels: [ "ai_source=config_file", "ai_digest=#{"a" * 64}", "ai_threads=3", "ai_tracing=off" ]) ])
    Ai::Health.any_instance.stubs(:tracing).returns({ mode: :content, host: "langfuse.#{MARKER}.lan", both_set: false })

    text = Ai::Diagnostics.new.to_s

    assert_no_match(/#{MARKER}/i, text)
    assert_includes text, "local-1/qwen3.gguf: down"
    assert_includes text, "passed tools (12 ms)"
    assert_includes text, "failed chat (timeout 504)"
    assert_includes text, "window 32768; server's window 4096"
    assert_includes text, "marked down: server Unreachable"
    assert_includes text, "chat: agent-1/agent"
    assert_includes text, "worker-1: 3 AI threads, source config_file, digest aaaaaaaaaaaa, tracing off"
    assert_includes text, "categorize: Timeout at "
    assert_includes text, "content to another host"
  end

  test "Langfuse's own hosts are named" do
    Ai::Health.any_instance.stubs(:tracing).returns({ mode: :content, host: "us.cloud.langfuse.com", both_set: false })

    assert_includes Ai::Diagnostics.new.to_s, "content to us.cloud.langfuse.com"
  end

  test "a Langfuse host with credentials before it shows only the host" do
    Ai::Health.any_instance.stubs(:tracing).returns({ mode: :content, host: "#{MARKER}:#{MARKER}@x.langfuse.com", both_set: false })

    text = Ai::Diagnostics.new.to_s
    assert_no_match(/#{MARKER}/i, text)
    assert_includes text, "content to x.langfuse.com"
  end

  test "a model named by a URL or under a server's host keeps only its last part" do
    endpoint = Ai::Config.current.endpoints.first
    named = [ "https://#{MARKER}.internal/v1/qwen3", "registry.#{MARKER}.lan/team/qwen3", "#{MARKER}:5000/team/qwen3", "https://#{MARKER}.internal" ].map { ai_model(name: _1, endpoint:) }
    Ai::Config.override = Ai::Config.new(endpoints: [ endpoint ], models: named,
                                         routes: { categorize: named.map { Ai::Route.new(feature: :categorize, model: _1) } })

    text = Ai::Diagnostics.new.to_s
    assert_no_match(/#{MARKER}/i, text)
    assert_includes text, "categorize: local-1/qwen3 > local-1/qwen3 > local-1/qwen3 > local-1/model"
  end

  test "it's in English whatever the page's language" do
    assert_equal Ai::Diagnostics.new.to_s, I18n.with_locale(:de) { Ai::Diagnostics.new.to_s }
  end

  private
    def failed = Ai::Health::Result.new(status: :failing, failure_code: :timeout, http_status: 504, latency_ms: 12)
    def passed = Ai::Health::Result.new(status: :passing, latency_ms: 12)
end
