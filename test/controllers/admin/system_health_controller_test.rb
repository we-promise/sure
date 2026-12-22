require "test_helper"

class Admin::SystemHealthControllerTest < ActionDispatch::IntegrationTest
  test "super admin can view the system health page" do
    sign_in users(:sure_support_staff)
    SidekiqHealth.any_instance.stubs(:healthy?).returns(true)
    SidekiqHealth.any_instance.stubs(:processes_count).returns(1)
    SidekiqHealth.any_instance.stubs(:last_heartbeat_at).returns(Time.current)
    SidekiqHealth.any_instance.stubs(:max_queue_latency).returns(0.0)
    SidekiqHealth.any_instance.stubs(:enqueued_count).returns(0)
    SidekiqHealth.any_instance.stubs(:retry_count).returns(0)
    SidekiqHealth.any_instance.stubs(:failed_count).returns(0)
    SidekiqHealth.any_instance.stubs(:processed_count).returns(42)
    SidekiqHealth.any_instance.stubs(:queue_breakdown).returns([ [ "default", 0, 0.0 ] ])

    get admin_system_health_url

    assert_response :success
    assert_match(/Sidekiq status/, response.body)
    assert_match(/Healthy/, response.body)
    # Nothing in the queue table takes focus, so on a narrow screen the scroll
    # area has to be a named tab stop of its own for a keyboard to scroll it.
    assert_select "[role='region'][aria-label='Queues']"
  end

  test "renders degraded state with reason when Sidekiq is unhealthy" do
    sign_in users(:sure_support_staff)
    SidekiqHealth.any_instance.stubs(:healthy?).returns(false)
    SidekiqHealth.any_instance.stubs(:reason).returns(:no_worker_processes)
    SidekiqHealth.any_instance.stubs(:processes_count).returns(0)
    SidekiqHealth.any_instance.stubs(:last_heartbeat_at).returns(nil)
    SidekiqHealth.any_instance.stubs(:max_queue_latency).returns(0.0)
    SidekiqHealth.any_instance.stubs(:enqueued_count).returns(7)
    SidekiqHealth.any_instance.stubs(:retry_count).returns(0)
    SidekiqHealth.any_instance.stubs(:failed_count).returns(0)
    SidekiqHealth.any_instance.stubs(:processed_count).returns(0)
    SidekiqHealth.any_instance.stubs(:queue_breakdown).returns([])

    get admin_system_health_url

    assert_response :success
    assert_match(/Degraded/, response.body)
    assert_match(/No Sidekiq worker process is connected/, response.body)
  end

  test "German background job translations are present without fallback" do
    keys = %w[
      title tabs.background_jobs tabs.configuration alert.title
      status_section_title status_section_description counters_section_title
      counters_section_description queues_section_title queues_section_description
      labels.status labels.processes labels.last_heartbeat labels.max_queue_latency
      labels.enqueued labels.retries labels.failed labels.processed_total
      labels.queue labels.size labels.latency values.healthy values.unhealthy
      values.never values.no_queues
    ]
    keys.each do |key|
      assert_kind_of String, I18n.t("admin.system_health.show.#{key}", locale: :de, fallback: false, raise: true)
    end
    assert_equal "vor 2 Minuten", I18n.t("admin.system_health.show.values.time_ago", locale: :de,
      fallback: false, raise: true, time_ago: "2 Minuten")
    assert_equal "1,5 s", I18n.t("admin.system_health.show.values.seconds", locale: :de,
      fallback: false, raise: true, seconds: "1,5")
  end

  test "German super admin sees localized background job statistics" do
    users(:sure_support_staff).update!(locale: "de")
    sign_in users(:sure_support_staff)
    stub_healthy_sidekiq

    travel_to Time.current do
      SidekiqHealth.any_instance.stubs(:last_heartbeat_at).returns(2.minutes.ago)
      SidekiqHealth.any_instance.stubs(:queue_breakdown).returns([ [ "default", 1234, 1.5 ] ])
      get admin_system_health_url
    end

    assert_response :success
    assert_select "h1", text: "Systemstatus"
    assert_select "button[role='tab'][aria-selected='true']", text: "Jobs"
    assert_select "h2", text: "Sidekiq-Status"
    assert_select "h2", text: "Aufgabenstatistik"
    assert_select "h2", text: "Warteschlangen"
    assert_select "dd", text: "Funktionsfähig"
    assert_select "dd", text: "vor 2 Minuten"
    {
      "Status" => "Funktionsfähig", "Worker-Prozesse" => "1",
      "Letztes Lebenszeichen" => "vor 2 Minuten", "Längste Wartezeit" => "0,0 s",
      "In der Warteschlange" => "0", "Zur Wiederholung vorgemerkt" => "0",
      "Fehlgeschlagen" => "0", "Insgesamt verarbeitet" => "42"
    }.each do |label, value|
      assert_select "dl > div" do |items|
        item = items.find { |element| element.at_css("dt")&.text == label }
        assert item, "Missing statistic: #{label}"
        assert_equal value, item.at_css("dd").text.strip
      end
    end
    assert_select "th", text: "Anzahl der Aufgaben"
    assert_select "th", text: "Wartezeit"
    assert_select "td", text: "default"
    assert_select "td", text: "1.234"
    assert_select "td", text: "1,5 s"
  end

  test "German background job statistics show degraded and empty states" do
    users(:sure_support_staff).update!(locale: "de")
    sign_in users(:sure_support_staff)
    stub_healthy_sidekiq
    SidekiqHealth.any_instance.stubs(:healthy?).returns(false)
    SidekiqHealth.any_instance.stubs(:reason).returns(:no_worker_processes)
    SidekiqHealth.any_instance.stubs(:last_heartbeat_at).returns(nil)
    SidekiqHealth.any_instance.stubs(:queue_breakdown).returns([])

    get admin_system_health_url

    assert_response :success
    assert_select "dd", text: "Beeinträchtigt"
    assert_select "dd", text: "Nie"
    assert_match "Hintergrundaufgaben werden nicht ausgeführt", response.body
    assert_select "p", text: "Es sind keine Warteschlangen registriert. Möglicherweise läuft der Worker nicht."
  end

  test "non super admin is redirected away" do
    users(:family_admin).update!(locale: "de")
    sign_in users(:family_admin)

    get admin_system_health_url

    assert_redirected_to root_path
  end

  test "unauthenticated user is redirected to sign in" do
    get admin_system_health_url

    assert_redirected_to new_session_path
  end

  test "the AI tab loads when it's opened, and has nothing to change" do
    sign_in users(:sure_support_staff)
    LlmUsage.create!(family: families(:dylan_family), provider: "gpu", model: "qwen3-8b", operation: "auto_categorize", call_id: SecureRandom.uuid)

    get admin_system_health_url(tab: "ai", locale: "de")
    assert_select "turbo-frame#system_health_ai[loading='lazy'][src='#{ai_admin_system_health_path(locale: "de")}']"

    stub_ai_workers("one", "two")
    get ai_admin_system_health_url
    assert_not_requested :any, /.*/
    assert_match(/AI workers have different AI configurations/, response.body)
    assert_select "li", text: /one:1: The AI config file/
    assert_select "td", text: "gpu / qwen3-8b"
    assert_select "form, input, select, textarea", count: 0
    assert_select "button", count: 1, text: I18n.t("settings.ai.health.diagnostics.copy")
  end

  test "someone who manages the server without being a super admin gets only the AI tab" do
    sign_in users(:family_admin)
    User.any_instance.stubs(:manages_instance_settings?).returns(true)
    SidekiqHealth.expects(:new).never
    ConfigurationHealth.expects(:new).never

    get admin_system_health_url(tab: "configuration")
    assert_response :ok
    assert_select "button[role='tab']", count: 1
    get ai_admin_system_health_url
    assert_response :ok
    post send_test_push_admin_system_health_url
    assert_redirected_to root_path
  end

  test "configuration tab reports missing email and provider configuration without secrets or probes" do
    sign_in users(:sure_support_staff)
    stub_healthy_sidekiq
    ApplicationMailer.stubs(:perform_deliveries).returns(true)
    ApplicationMailer.stubs(:delivery_method).returns(:smtp)
    ApplicationMailer.stubs(:smtp_settings).returns({ address: nil, port: nil, password: "smtp-secret" })
    ApplicationMailer.stubs(:default).returns({ from: "Sure <sender@sure.local>" })
    ApplicationMailer.stubs(:default_url_options).returns({})
    Setting.stubs(:enabled_securities_providers).returns([ "twelve_data", "yahoo_finance" ])
    Setting.stubs(:twelve_data_api_key).returns(nil)
    Setting.stubs(:exchange_rate_provider).returns("twelve_data")
    Provider::TwelveData.any_instance.expects(:usage).never
    Provider::YahooFinance.any_instance.expects(:health_status).never
    Ai::Health.expects(:new).never

    ClimateControl.modify("TWELVE_DATA_API_KEY" => nil, "EXCHANGE_RATE_PROVIDER" => nil) do
      get admin_system_health_url(tab: "configuration")
    end

    assert_response :success
    assert_select "button[role='tab'][aria-selected='true']", text: "Config"
    assert_select "[data-testid='configuration-smtp']" do
      assert_select "h2", text: "Email (SMTP)"
      assert_select "li", text: "SMTP_ADDRESS"
      assert_match(/SMTP cannot be configured in the admin UI/, response.body)
    end
    assert_select "[data-testid='configuration-securities']" do
      assert_select "span", text: "Incomplete configuration"
      assert_select "dt", text: "Twelve Data"
      assert_select "dd", text: "API key missing"
      assert_select "dt", text: "Yahoo Finance"
    end
    assert_select "[data-testid='configuration-exchange_rates']" do
      assert_select "span", text: "Not configured"
    end
    assert_select "[data-testid='configuration-storage']"
    assert_select "[data-testid='configuration-smtp'] code", text: "SMTP_USERNAME"
    assert_no_match(/smtp-secret/, response.body)
  end

  test "configuration tab does not expose configured mailer or storage values" do
    sign_in users(:sure_support_staff)
    stub_healthy_sidekiq
    ApplicationMailer.stubs(:perform_deliveries).returns(true)
    ApplicationMailer.stubs(:delivery_method).returns(:smtp)
    ApplicationMailer.stubs(:smtp_settings).returns({
      address: "smtp.private.test", port: 587, user_name: "private-user", password: "private-password"
    })
    ApplicationMailer.stubs(:default).returns({ from: "Sure <private-sender@private.test>" })
    ApplicationMailer.stubs(:default_url_options).returns({ host: "private-domain.test" })
    Rails.application.config.active_storage.stubs(:service).returns(:generic_s3)
    Rails.application.config.active_storage.stubs(:service_configurations).returns({
      generic_s3: {
        service: "S3", region: "private-region", bucket: "private-bucket", endpoint: "https://private-endpoint.test",
        access_key_id: "private-access-key", secret_access_key: "private-secret"
      }
    })

    get admin_system_health_url(tab: "configuration")

    assert_response :success
    assert_select "[data-testid='configuration-smtp'] span", text: "Configured"
    assert_select "[data-testid='configuration-storage'] span", text: "Configured"
    assert_no_match(/private-|smtp.private.test/, response.body)
  end

  test "German configuration tab has localized copy without fallback" do
    sign_in users(:sure_support_staff)
    stub_healthy_sidekiq
    get admin_system_health_url(tab: "configuration", locale: :de)

    assert_response :success
    assert_select "button[role='tab'][aria-selected='true']", text: "Konfig."
    assert_select "[data-testid='configuration-smtp'] h2", text: "E-Mail (SMTP)"
    assert_select "[data-testid='configuration-securities'] h2", text: "Marktpreise"
    assert_select "[data-testid='configuration-exchange_rates'] h2", text: "Wechselkurse"
    assert_select "[data-testid='configuration-storage'] h2", text: "Datei-Uploads und Speicher"
  end

  test "optional services are at the bottom with neutral absent statuses and collapsed guidance" do
    sign_in users(:sure_support_staff)
    stub_healthy_sidekiq
    get admin_system_health_url(tab: "configuration")

    assert_response :success
    assert_select "[data-testid='configuration-health'] > :last-child[data-testid='optional-services']" do
      assert_select "h2", text: "Optional services"
      assert_select "details:not([open])", count: 6
      %w[Langfuse Sentry Skylight Stripe PostHog Logtail].each do |name|
        assert_select "summary span", text: name
      end
      assert_select "input, form, button", count: 0
    end
  end

  test "optional service rendering exposes no configured values and creates no clients" do
    sign_in users(:sure_support_staff)
    stub_healthy_sidekiq
    Sentry.stubs(:configuration).returns(OpenStruct.new(dsn: "optional-sentry-secret", enabled_in_current_env?: true))
    LangfuseTracing.expects(:new).never
    Stripe::StripeClient.expects(:new).never
    PostHog::Client.expects(:new).never
    Sentry.expects(:capture_exception).never
    Logtail::Logger.expects(:create_default_logger).never
    posthog = Rails.configuration.x.posthog.clone
    posthog.api_key = "optional-posthog-secret"
    posthog.host = "https://optional-private-host.test"
    Rails.configuration.x.stubs(:posthog).returns(posthog)

    ClimateControl.modify(
      "LANGFUSE_PUBLIC_KEY" => "optional-public-secret", "LANGFUSE_SECRET_KEY" => "optional-langfuse-secret",
      "SKYLIGHT_AUTHENTICATION" => "optional-skylight-secret", "STRIPE_SECRET_KEY" => "optional-stripe-secret",
      "STRIPE_WEBHOOK_SECRET" => "optional-webhook-secret", "STRIPE_MONTHLY_PRICE_ID" => "optional-monthly-secret",
      "STRIPE_ANNUAL_PRICE_ID" => "optional-annual-secret", "LOGTAIL_API_KEY" => "optional-logtail-secret",
      "LOGTAIL_INGESTING_HOST" => "optional-logtail-host"
    ) do
      get admin_system_health_url(tab: "configuration")
    end

    assert_response :success
    assert_select "[data-testid='optional-services']" do |section|
      assert_no_match(/optional-.*?(secret|host)/, section.first.to_html)
      assert_select "[data-testid='optional-service-langfuse'] summary", text: /Configured/
      assert_select "[data-testid='optional-service-stripe'] summary", text: /Configured/
    end
  end

  test "German optional service copy renders with setup guidance" do
    sign_in users(:sure_support_staff)
    stub_healthy_sidekiq
    get admin_system_health_url(tab: "configuration", locale: :de)

    assert_response :success
    assert_select "[data-testid='optional-services'] h2", text: "Optionale Dienste"
    assert_select "[data-testid='optional-service-stripe'] p", text: /STRIPE_WEBHOOK_SECRET/
  end

  test "configuration translations exist in German without English fallback" do
    paths = lambda do |tree, prefix|
      tree.flat_map do |key, value|
        path = "#{prefix}.#{key}"
        value.is_a?(Hash) ? paths.call(value, path) : [ path ]
      end
    end
    %w[configuration optional_services].each do |section|
      prefix = "admin.system_health.#{section}"
      paths.call(I18n.t(prefix, locale: :en), prefix).each do |key|
        assert_kind_of String, I18n.t(key, locale: :de, fallback: false, default: nil), key
      end
    end
  end

  test "provider settings links belong only to the two provider cards in self hosted mode" do
    sign_in users(:sure_support_staff)
    stub_healthy_sidekiq
    Rails.application.config.stubs(:app_mode).returns("self_hosted".inquiry)
    ClimateControl.modify("EXCHANGE_RATE_PROVIDER" => "private-invalid-provider") do
      get admin_system_health_url(tab: "configuration")
    end
    %w[securities exchange_rates].each do |key|
      assert_select "[data-testid='configuration-#{key}'] a[href=?]", settings_hosting_path, count: 1
    end
    assert_select "[data-testid='configuration-health'] a[href=?]", settings_hosting_path, count: 2
    assert_select "[data-testid='configuration-exchange_rates']" do
      assert_select "span", text: "Not configured"
      assert_select "li", text: /Automatic rate lookups fail/
    end
    assert_no_match(/private-invalid-provider/, response.body)
    Rails.application.config.stubs(:app_mode).returns("managed".inquiry)
    get admin_system_health_url(tab: "configuration")
    assert_select "[data-testid='configuration-health'] a[href=?]", settings_hosting_path, count: 0
  end

  test "configuration tab preserves super admin authorization" do
    ConfigurationHealth.expects(:new).never
    get admin_system_health_url(tab: "configuration")
    assert_redirected_to new_session_path

    sign_in users(:family_admin)
    get admin_system_health_url(tab: "configuration")
    assert_redirected_to root_path
  end

  private
    def stub_ai_workers(*names)
      Sidekiq::ProcessSet.stubs(:new).returns(names.map do |name|
        stub(identity: "#{name}:1:x", labels: Ai::Health::Worker.labels(loaded: { source: :config_file, digest: name * 20 }, threads: 3, tracing: :off))
      end)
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
