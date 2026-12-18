require "application_system_test_case"
require "turbo/broadcastable/test_helper"

class Settings::AiHealthTest < ApplicationSystemTestCase
  include ActiveJob::TestHelper
  include Turbo::Broadcastable::TestHelper

  # The test adapter doesn't deliver broadcasts, so the test hands the job's stream to Turbo the way
  # Action Cable would.
  test "running the checks queues them, and their results show once a worker has run them" do
    Ai::Health::Probe.any_instance.stubs(:call).returns({ chat: Ai::Health::Result.new(status: :passing, latency_ms: 42) })
    sign_in users(:sure_support_staff)
    visit settings_ai_health_path
    assert_text "Never checked", minimum: 1

    assert_enqueued_jobs(5, only: Ai::ProbeJob) do
      click_button "Run checks"
      assert_text "AI checks queued"
    end

    streams = capture_turbo_stream_broadcasts(Ai::ProbeJob::STREAM) { Ai::ProbeJob.perform_now("openai", "gpt-4.1-mini") }
    page.execute_script("Turbo.renderStreamMessage(arguments[0])", streams.sole.to_html)
    within("[data-testid='ai-health-model']", text: "gpt-4.1-mini") { assert_text "passed in 42 ms" }
  end

  test "the diagnostics are copied with one click" do
    sign_in users(:sure_support_staff)
    visit settings_ai_health_path
    # The test server is plain HTTP, where the browser has no clipboard.
    page.execute_script("Object.defineProperty(navigator, 'clipboard', { value: { writeText: (text) => { window.copied = text; return Promise.resolve() } } })")

    click_button "Copy diagnostics"

    assert_button "Copied"
    assert_includes page.evaluate_script("window.copied"), "openai-1/gpt-4.1-mini"
  end

  test "the banner is dismissed and stays away" do
    sign_in users(:family_admin)
    use_ai_routes(chat: %w[gpu/qwen3-8b])
    Ai::DownMarks.mark(Ai::Config.current.routes_for(:chat).first, Ai::Error::Unreachable.new("refused"))
    visit root_path
    within("[data-testid='ai-stopped-banner']") do
      assert_text "Chat is unavailable: gpu can't be reached."
      click_button "Dismiss"
    end

    assert_no_selector "[data-testid='ai-stopped-banner']"
    visit transactions_path
    assert_no_selector "[data-testid='ai-stopped-banner']"
  end
end
