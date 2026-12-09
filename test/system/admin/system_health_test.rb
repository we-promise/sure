require "application_system_test_case"
require "turbo/broadcastable/test_helper"

class Admin::SystemHealthTest < ApplicationSystemTestCase
  include ActiveJob::TestHelper
  include Turbo::Broadcastable::TestHelper

  setup do
    sign_in users(:sure_support_staff)
    Setting.stubs(:llm_provider).returns("openai")
    Setting.stubs(:openai_access_token).returns(nil)
    Setting.stubs(:openai_uri_base).returns(nil)
    Setting.stubs(:openai_model).returns(nil)
    stub_healthy_sidekiq
    AiHealth::Probe.any_instance.stubs(:llm).returns(probe_result(:passing))
    AiHealth::Probe.any_instance.stubs(:function_calling).returns(probe_result(:passing))
    AiHealth::Probe.any_instance.stubs(:pdf_text_extraction).returns(probe_result(:passing))
    AiHealth::Probe.any_instance.stubs(:pdf_vision_processing).returns(probe_result(:passing))
    AiHealth::Probe.any_instance.stubs(:openai_vector_store).returns(probe_result(:passing))
  end

  test "selecting AI status shows the stored results" do
    with_openai_access_token do
      visit admin_system_health_path

      click_button "AI"

      assert_current_path admin_system_health_path(tab: "ai")
      assert_selector "button[role='tab'][aria-selected='true']", text: "AI"
      assert_text "Live check passed"
      assert_text "Live tool call succeeded"
      assert_text "PDF text-extraction path"
      assert_text "PDF vision/native path"
      assert_text "Synthetic PDF check passed", count: 2
      assert_text "Live checks passed"
    end
  end

  test "going back after switching tabs returns to system health" do
    with_openai_access_token do
      visit admin_system_health_path
      click_button "AI"
      assert_text "Live check passed"

      click_link "Preferences", match: :first
      assert_no_selector "[data-testid='system-health-tabs']"
      page.go_back

      assert_current_path admin_system_health_path(tab: "ai")
      assert_selector "button[role='tab'][aria-selected='true']", text: "AI"
    end
  end

  # The redirect comes back to this page, which the button's `replace` action
  # turns into a morphing refresh even after a tab switch: the flash shows and
  # the status stays. The worker's results arrive as a frame that reloads
  # itself; the test adapter doesn't deliver broadcasts, so the test hands the
  # job's stream to Turbo the way Action Cable would.
  test "running the checks queues them in a worker, whose results replace the tab" do
    AiHealth::Probe.any_instance.unstub(:llm, :function_calling, :pdf_text_extraction, :pdf_vision_processing, :openai_vector_store)
    AiHealth::Probe.any_instance.stubs(:perform).returns(probe_result(:passing))

    with_openai_access_token do
      visit admin_system_health_path
      click_button "AI"
      assert_selector "[data-testid='function-calling-status']", text: "Not checked"
      page.execute_script(<<~JS)
        document.addEventListener("turbo:morph", () => {
          window.aiStatusAfterMorph = document.getElementById("ai_status").textContent
        }, { once: true })
      JS

      assert_enqueued_jobs 1, only: Ai::ProbeJob do
        click_button "Run checks again"
        assert_text "AI checks queued"
      end
      assert_match "Not checked", page.evaluate_script("window.aiStatusAfterMorph")

      streams = capture_turbo_stream_broadcasts(Ai::ProbeJob::STREAM) { perform_enqueued_jobs(only: Ai::ProbeJob) }
      page.execute_script("Turbo.renderStreamMessage(arguments[0])", streams.sole.to_html)

      assert_selector "[data-testid='function-calling-status']", text: "Live tool call succeeded"
      assert_text "A worker last ran the checks less than a minute ago."
      assert_selector "[data-testid='worker-process-identity']", text: WorkerAiHealth.current_process_identity
      assert_current_path admin_system_health_path(tab: "ai")
    end
  end

  # The broadcast is a refresh, so a tab opened with a locale override reloads in that locale.
  test "the worker's results keep the tab's locale override" do
    AiHealth::Probe.any_instance.unstub(:llm, :function_calling, :pdf_text_extraction, :pdf_vision_processing, :openai_vector_store)
    AiHealth::Probe.any_instance.stubs(:perform).returns(probe_result(:passing))

    with_openai_access_token do
      visit admin_system_health_path(tab: "ai", locale: "de")
      assert_selector "turbo-frame#ai_status[src*='locale=de']"
      assert_selector "[data-testid='function-calling-status']"

      streams = capture_turbo_stream_broadcasts(Ai::ProbeJob::STREAM) { Ai::ProbeJob.perform_now }
      page.execute_script("Turbo.renderStreamMessage(arguments[0])", streams.sole.to_html)

      assert_text "Ein Worker hat die Prüfungen zuletzt"
      assert_selector "turbo-frame#ai_status[src*='locale=de']"
      assert_current_path admin_system_health_path(tab: "ai", locale: "de")
    end
  end

  test "hosted super admin enables the test button by registering an iOS device" do
    Rails.application.config.stubs(:app_mode).returns("managed".inquiry)
    Apns::Client.stubs(:configured?).returns(true)
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    visit admin_system_health_path
    assert_selector "button[role='tab']", count: 3
    assert_selector "button[role='tab'][aria-selected='true']", text: "Jobs"
    assert_selector "h2", text: "Push notifications"
    assert_button "Send test push notification", disabled: true
    assert_text "Enable push notifications in the Sure iOS app"

    user = users(:sure_support_staff)
    user.push_subscriptions.create!(
      token: "ab" * 32, environment: "sandbox", platform: "ios", last_registered_at: Time.current
    )
    visit admin_system_health_path(tab: "background_jobs")
    assert_button "Send test push notification", disabled: false
    Apns::Client.expects(:new).never
    assert_enqueued_jobs 1, only: DeliverTestPushNotificationJob do
      click_button "Send test push notification"
      # The flash is transient: a refresh can replace it before Capybara reads
      # the page. The request time and the queued device row persist.
      assert_text "Latest test requested at"
      assert_text "Queued"
    end
    assert_button "Send test push notification", disabled: true
    Apns::Client.unstub(:new)
    Apns::Client.any_instance.stubs(:deliver_test).returns(stub(ok?: true))
    perform_enqueued_jobs only: DeliverTestPushNotificationJob
    travel 31.seconds do
      visit admin_system_health_path(tab: "background_jobs")
      assert_text "Latest test requested at"
      assert_text "Accepted by APNs"
      assert_button "Send test push notification", disabled: false
      page.save_screenshot(Rails.root.join("tmp", "system-health-background-push-notifications.png"))
    end
  end

  test "configuration tab supports repeated selection and navigation without running AI probes" do
    ApplicationMailer.stubs(:perform_deliveries).returns(true)
    ApplicationMailer.stubs(:delivery_method).returns(:smtp)
    ApplicationMailer.stubs(:smtp_settings).returns({ address: nil, port: 465 })
    ApplicationMailer.stubs(:default).returns({ from: "Sure <sender@sure.local>" })
    Rails.application.config.active_storage.stubs(:service).returns(:local)
    Rails.application.config.active_storage.stubs(:service_configurations).returns({
      local: { service: "Disk", root: Rails.root.join("storage") }
    })
    AiHealth.expects(:new).never
    visit admin_system_health_path

    2.times do
      click_button "Config"
      assert_current_path admin_system_health_path(tab: "configuration")
      assert_selector "button[role='tab'][aria-selected='true']", text: "Config"
      assert_selector "h2", text: "Email (SMTP)"
      assert_selector "h2", text: "Market prices"
      assert_selector "h2", text: "Foreign exchange rates"
      assert_selector "h2", text: "File uploads and storage"
      assert_no_selector "[data-testid='configuration-health'] input"
      click_button "Jobs"
      assert_no_selector "[data-testid='configuration-health']"
    end

    click_button "Config"
    click_link "Preferences", match: :first
    assert_no_selector "[data-testid='system-health-tabs']"
    page.go_back
    assert_current_path admin_system_health_path(tab: "configuration")
    assert_selector "h2", text: "File uploads and storage"
    page.go_forward
    assert_no_selector "[data-testid='system-health-tabs']"

    visit admin_system_health_path(tab: "configuration")
    assert_selector "button[role='tab'][aria-selected='true']", text: "Config"
    assert_selector "h2", text: "Email (SMTP)"
    within "[data-testid='optional-services']" do
      assert_selector "h2", text: "Optional services"
      assert_selector "details:not([open])", count: 6
      find("summary", text: "Langfuse").click
      assert_text "LANGFUSE_PUBLIC_KEY and LANGFUSE_SECRET_KEY"
      find("summary", text: "Langfuse").click
      assert_selector "details:not([open])", count: 6
    end
    page.current_window.resize_to(390, 844)
    %w[exchange_rates storage].each do |key|
      header = find("[data-testid='configuration-#{key}'] h2").find(:xpath, "..")
      bounds = header.evaluate_script(<<~JS)
        (() => {
          const title = this.querySelector("h2").getBoundingClientRect();
          const pill = this.querySelector(".shrink-0").getBoundingClientRect();
          const card = this.getBoundingClientRect();
          return { titleRight: title.right, titleTop: title.top,
            pillLeft: pill.left, pillTop: pill.top, pillRight: pill.right, cardRight: card.right };
        })()
      JS
      assert_operator bounds["titleRight"], :<=, bounds["pillLeft"]
      assert_in_delta bounds["titleTop"], bounds["pillTop"], 1
      assert_operator bounds["pillRight"], :<=, bounds["cardRight"] + 1
    end
    page.save_screenshot("/tmp/pr3929-configuration-mobile.png")
    page.current_window.resize_to(1400, 2000)
    page.save_screenshot(Rails.root.join("tmp", "system-health-configuration.png"))
  end

  private
    def with_openai_access_token(&block)
      ClimateControl.modify(
        "OPENAI_ACCESS_TOKEN" => "test-token",
        "OPENAI_URI_BASE" => nil,
        "OPENAI_MODEL" => nil,
        "VECTOR_STORE_PROVIDER" => nil,
        &block
      )
    end

    def probe_result(status)
      AiHealth::Probe::Result.new(
        status: status,
        checked_at: Time.current,
        failure_code: nil,
        http_status: nil
      )
    end

    def stub_healthy_sidekiq
      SidekiqHealth.any_instance.stubs(:healthy?).returns(true)
      SidekiqHealth.any_instance.stubs(:processes_count).returns(1)
      SidekiqHealth.any_instance.stubs(:last_heartbeat_at).returns(Time.current)
      SidekiqHealth.any_instance.stubs(:max_queue_latency).returns(0.0)
      SidekiqHealth.any_instance.stubs(:enqueued_count).returns(0)
      SidekiqHealth.any_instance.stubs(:retry_count).returns(0)
      SidekiqHealth.any_instance.stubs(:failed_count).returns(0)
      SidekiqHealth.any_instance.stubs(:processed_count).returns(42)
      SidekiqHealth.any_instance.stubs(:queue_breakdown).returns([ [ "default", 0, 0.0 ] ])
    end
end
