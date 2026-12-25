require "application_system_test_case"
require "turbo/broadcastable/test_helper"

class Settings::AiHealthTest < ApplicationSystemTestCase
  include ActiveJob::TestHelper
  include Turbo::Broadcastable::TestHelper

  # The fixture is named after its job, which reads oddly in screenshots.
  setup { ai_endpoints(:embed).update!(name: "ollama") }

  # The test adapter doesn't deliver broadcasts, so the test hands the job's stream to Turbo the way
  # Action Cable would.
  test "running the checks queues them, and results show without clearing what's being typed" do
    Ai::Health::Probe.any_instance.stubs(:call).returns({ chat: Ai::Health::Result.new(status: :failing, failure_code: :unauthorized, latency_ms: 42) })
    sign_in users(:sure_support_staff)
    visit_ready settings_ai_server_path
    assert_text "Not checked yet", minimum: 1

    assert_enqueued_jobs(5, only: Ai::ProbeJob) do
      click_button "Run checks"
      assert_text "Checks started"
    end
    fill_in I18n.t("settings.ai.server.show.response_timeout"), with: "77"

    streams = capture_turbo_stream_broadcasts(Ai::ProbeJob::STREAM) { Ai::ProbeJob.perform_now("openai", "gpt-4.1-mini") }
    page.execute_script("Turbo.renderStreamMessage(arguments[0])", streams.sole.to_html)
    assert_text "The server rejected the key"
    assert_field I18n.t("settings.ai.server.show.response_timeout"), with: "77"
    capture "server-health"
  end

  test "the details for a bug report are copied with one click" do
    sign_in users(:sure_support_staff)
    visit_ready admin_system_health_path(tab: "ai")
    # The test server is plain HTTP, where the browser has no clipboard.
    page.execute_script("Object.defineProperty(navigator, 'clipboard', { value: { writeText: (text) => { window.copied = text; return Promise.resolve() } } })")

    click_button "Copy details"

    assert_button "Copied"
    assert_includes page.evaluate_script("window.copied"), "openai-1/gpt-4.1-mini"
    capture "system-health-ai"
  end

  test "the banner is dismissed and stays away" do
    sign_in users(:family_admin)
    use_ai_routes(chat: %w[gpu/qwen3-8b])
    Ai::DownMarks.mark(Ai::Config.current.routes_for(:chat).first, Ai::Error::Unreachable.new("refused"))
    visit_ready root_path
    within("[data-testid='ai-stopped-banner']") do
      assert_text "Chat is unavailable: gpu can't be reached."
      click_button "Dismiss"
    end

    assert_no_selector "[data-testid='ai-stopped-banner']"
    visit_ready transactions_path
    assert_no_selector "[data-testid='ai-stopped-banner']"
  end
end
