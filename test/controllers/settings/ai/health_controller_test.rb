require "test_helper"

class Settings::Ai::HealthControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    sign_in users(:sure_support_staff)
    @model = Ai::Config.current.model("openai", "gpt-4.1-mini")
    @health = "##{ActionView::RecordIdentifier.dom_id(ai_endpoints(:openai), :health)}"
  end

  test "Server AI says what's wrong on the provider's own row, without calling a model" do
    get settings_ai_server_url
    assert_not_requested :any, /.*/
    assert_select @health, text: /Not checked yet/
    assert_select "#ai_attention", text: ""

    mark_down
    get settings_ai_server_url
    assert_select @health, text: /taking no more requests for now/
    assert_select "#ai_attention", text: /1 thing needs attention/
  end

  test "a provider works once its models' last checks passed, and says which check failed" do
    AiRoute.joins(ai_model: :ai_endpoint).where(ai_endpoints: { name: "openai" }).where.not(ai_models: { name: "gpt-4.1-mini" }).delete_all
    Ai::Config.expire
    report(chat: result(:passing))
    get settings_ai_endpoint_url(ai_endpoints(:openai))
    assert_select @health, text: /Working · Checked less than a minute ago/

    report(chat: result(:passing), tools: result(:failing, failure_code: :no_tool_call))
    get settings_ai_endpoint_url(ai_endpoints(:openai))
    assert_select @health, text: /Tools: The model answered without calling the tool/
    assert_select @health, text: /Working/, count: 0
  end

  test "a context window wider than the server's is a problem" do
    use_ai_model_settings("openai/gpt-4.1-mini", context_window: 32_768)
    @model = Ai::Config.current.model("openai", "gpt-4.1-mini")
    report({ chat: result(:passing) }, context_window: 8192)

    get settings_ai_server_url
    assert_select @health, text: /32,768 tokens, but the server runs it with 8,192/
  end

  test "a down provider shows on each household feature that depends on it" do
    use_ai_routes(chat: %w[openai/gpt-4.1-mini])
    @model = Ai::Config.current.model("openai", "gpt-4.1-mini")
    sign_in users(:family_admin)
    report(chat: result(:passing))
    get settings_ai_features_url
    assert_select "#chat", text: /Working · Sent to openai/

    mark_down
    get settings_ai_features_url
    assert_select "#chat", text: /Chat is unavailable: openai is taking no more requests/
    assert_select "#ai_overview", text: /needs? attention/
  end

  test "Run checks queues them, whatever manages the configuration" do
    Setting.ai_config_source = "config_file"

    assert_enqueued_jobs(5, only: Ai::ProbeJob) { post settings_ai_health_url }
    assert_redirected_to settings_ai_server_url
  end

  test "Check on Documents asks only about the store and its embedding model" do
    assert_enqueued_jobs(2, only: Ai::ProbeJob) { post settings_ai_health_url(return_to: "documents") }
    assert_enqueued_with(job: Ai::ProbeJob, args: [ { store: true } ])
    assert_redirected_to settings_ai_documents_url
  end

  test "Documents says once that its provider is down, beside the address that fixes it" do
    ai_endpoints(:openai).update!(vector_store: true)
    Setting.vector_store_backend = "pgvector"
    @model = Ai::Config.current.model("embed", "nomic-embed-text")
    mark_down

    get settings_ai_documents_url

    assert_select "#document_provider", text: /taking no more requests for now/
    assert_select "#document_provider input[name='ai_endpoint[base_url]']"
    assert_select "#health_store", text: /taking no more requests/, count: 0
  ensure
    Setting.vector_store_backend = nil
  end

  test "saving a provider checks the models features use from it" do
    assert_enqueued_with(job: Ai::ProbeJob, args: [ "openai", "gpt-4.1-mini" ]) do
      patch settings_ai_endpoint_url(ai_endpoints(:openai)), params: { ai_endpoint: { timeout_seconds: 45 } }
    end
  end

  test "an open page loads new results in the reader's language" do
    mark_down
    get settings_ai_health_url(locale: "de"), headers: { "Turbo-Frame" => "ai_results" }

    assert_select "turbo-frame#ai_results turbo-stream[target='#{@health.delete("#")}']"
    assert_select "turbo-stream[target='health_store']"
    assert_select "form, input", count: 0
  end

  test "if the workers are down, each page says so once, with who can fix it" do
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    BackgroundJobHealth.stubs(:healthy?).returns(false)
    [ settings_ai_server_url, settings_ai_features_url, settings_ai_documents_url ].each do |url|
      get url
      assert_select "a[href=?]", admin_system_health_path(tab: "ai"), { count: 1 }, url
    end

    sign_in users(:family_admin)
    get settings_ai_features_url
    assert_select "a[href^=?]", admin_system_health_path, count: 0
    assert_includes response.body, I18n.t("settings.ai.health.work_stopped.ask_manager")
  end

  test "only someone who manages the server can check or read the results" do
    sign_in users(:family_admin)

    get settings_ai_health_url
    assert_response :redirect
    assert_no_enqueued_jobs(only: Ai::ProbeJob) { post settings_ai_health_url }
  end

  private
    def result(status, **) = Ai::Health::Result.new(status:, latency_ms: 20, **)

    def report(results = nil, context_window: nil, **checks) = Ai::Health::Report.store(@model, results: results || checks, context_window:)

    def mark_down = Ai::DownMarks.mark(Ai::Route.new(feature: :probe, model: @model), Ai::Error::RateLimited.new("429"))
end
