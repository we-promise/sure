require "test_helper"

class Settings::Ai::HealthControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup { sign_in users(:sure_support_staff) }

  test "only someone who manages the instance sees it" do
    sign_in users(:family_admin)

    get settings_ai_health_url
    assert_response :redirect
    assert_no_enqueued_jobs(only: Ai::ProbeJob) { post settings_ai_health_url }
  end

  test "opening it calls no model, and shows what can't run and why" do
    use_ai_routes(categorize: [])

    get settings_ai_health_url

    assert_response :ok
    assert_not_requested :any, /.*/
    assert_includes response.body, ERB::Util.h(Ai::FeatureStatus.for_instance[:categorize].message_for(users(:sure_support_staff)))
    assert_select "[data-testid='ai-health-model']", text: /nomic-embed-text/
    assert_select "turbo-cable-stream-source"
  end

  test "a model shows its last checks, its mark and a window wider than the server's" do
    use_ai_model_settings("openai/gpt-4.1-mini", context_window: 32_768)
    model = Ai::Config.current.model("openai", "gpt-4.1-mini")
    Ai::Health::Report.store(model, results: { chat: result(:passing), tools: result(:failing, failure_code: :no_tool_call) }, context_window: 8192)
    travel 10.minutes do
      get settings_ai_health_url
      assert_match(/may be out of date/, response.body)
    end

    Ai::DownMarks.mark(Ai::Route.new(feature: :probe, model:), Ai::Error::RateLimited.new("429"))
    get settings_ai_health_url

    assert_select "[data-testid='ai-health-model']", text: /gpt-4\.1-mini/ do |(row)|
      text = row.text.squish
      assert_includes text, "passed in 20 ms"
      assert_includes text, "without calling the tool"
      assert_includes text, "taking no more requests"
      assert_includes text, "32,768 tokens, but its server runs it with 8,192"
      assert_match(/Declared, not checked: Vision, Documents/, text)
    end
  end

  test "workers with different configurations are named" do
    Sidekiq::ProcessSet.stubs(:new).returns(%w[one two].map do |name|
      stub(identity: "#{name}:1:x", labels: Ai::Health::Worker.labels(loaded: { source: :config_file, digest: name * 20 }, threads: 3, tracing: :off))
    end)

    get settings_ai_health_url

    assert_match(/AI workers have different AI configurations/, response.body)
    assert_select "li", text: /one:1: The AI config file/
    assert_select "li", text: /two:1: The AI config file/
  end

  test "Run checks queues them, whatever manages the configuration" do
    Setting.ai_config_source = "config_file"

    assert_enqueued_jobs(5, only: Ai::ProbeJob) { post settings_ai_health_url }
    assert_redirected_to settings_ai_health_url
  end

  test "the page renders with rates, comparisons and nothing configured" do
    LlmUsage.create!(family: families(:dylan_family), provider: "gpu", model: "qwen3-8b", operation: "auto_categorize", call_id: SecureRandom.uuid)
    Ai::Comparison.create!(family: families(:dylan_family), feature: "categorize", agreed: true, shadow_confidence: 0.95,
                           primary_route: { endpoint: "gpu", model: "qwen3-8b" }, shadow_route: { endpoint: "jev", model: "jev-latest" })
    get settings_ai_health_url
    assert_select "td", text: "gpu / qwen3-8b"
    assert_select "td", text: "0.9 or more"

    use_no_ai
    get settings_ai_health_url
    assert_response :ok
    assert_match(/No AI feature has a model yet/, response.body)
  end

  private
    def result(status, **) = Ai::Health::Result.new(status:, latency_ms: 20, **)
end
