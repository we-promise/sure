require "application_system_test_case"

class Admin::SystemHealthTest < ApplicationSystemTestCase
  include ActiveJob::TestHelper

  setup do
    sign_in users(:sure_support_staff)
    stub_healthy_sidekiq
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
    Ai::Health.expects(:new).never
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
