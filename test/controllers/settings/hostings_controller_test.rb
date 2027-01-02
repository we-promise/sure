require "test_helper"
require "ostruct"

class Settings::HostingsControllerTest < ActionDispatch::IntegrationTest
  include ProviderTestHelper

  setup do
    # setting[...] values are instance-wide, so saving them takes a super
    # admin. Promote the fixture admin rather than switching users so the
    # family-scoped assertions below keep using dylan_family.
    users(:family_admin).update!(role: :super_admin)
    sign_in users(:family_admin)
    # The host's categorization variables would lock the settings these tests save.
    @categorization_env = %w[CATEGORIZATION_CONFIDENCE_THRESHOLD CATEGORIZATION_SHADOW_RATE].to_h { [ _1, ENV.delete(_1) ] }

    # Custom OpenAI base URLs trigger model discovery on render; keep it off the
    # network by default. Tests that care stub the endpoint explicitly.
    stub_request(:get, %r{/models(/user)?\z}).to_return(status: 404)

    @provider = mock
    Provider::Registry.stubs(:get_provider).with(:twelve_data).returns(@provider)

    @provider.stubs(:health_status).returns(:healthy)
    Provider::Registry.stubs(:get_provider).with(:yahoo_finance).returns(@provider)
    Provider::Registry.stubs(:get_provider).with(:rentcast).returns(nil)
    Provider::Registry.stubs(:get_provider).with(:realie).returns(nil)
    Provider::Registry.stubs(:get_provider).with(:chimnie).returns(nil)
    Provider::Registry.stubs(:get_provider).with(:terrascoutx).returns(nil)
    @provider.stubs(:usage).returns(provider_success_response(
      OpenStruct.new(
        used: 10,
        limit: 100,
        utilization: 10,
        plan: "free",
      )
    ))
  end

  teardown do
    @categorization_env&.each { |name, value| ENV[name] = value if value }
    # These tests persist global Setting.* values; reset them so state can't
    # leak into later (order-dependent) tests.
    %i[anthropic_access_token anthropic_base_url anthropic_model jev_api_key jev_endpoint jev_model categorization_provider llm_provider twelve_data_api_key openai_access_token openai_request_timeout ai_response_timeout ai_health_probe_timeout external_assistant_url external_assistant_token external_assistant_model external_assistant_agent_id rentcast_api_key realie_api_key chimnie_api_key terrascoutx_api_key demo_family_refresh_enabled demo_family_refresh_family_id
       web_push_vapid_public_key web_push_vapid_private_key web_push_vapid_subject market_data_sync_enabled market_data_sync_time market_data_sync_timezone page_cache_days page_cache_max_mb page_cache_cooldown_minutes plaid_transactions_refresh_mode].each do |key|
      Setting.public_send("#{key}=", nil)
    end
  end

  test "cannot edit when self hosting is disabled" do
    @provider.stubs(:usage).returns(@usage_response)

    Rails.configuration.stubs(:app_mode).returns("managed".inquiry)
    get settings_hosting_url
    assert_response :forbidden

    patch settings_hosting_url, params: { setting: { onboarding_state: "invite_only" } }
    assert_response :forbidden
  end

  test "a family admin cannot change instance-wide settings on an instance with several families" do
    with_self_hosting do
      sign_in users(:empty)

      patch settings_hosting_url, params: { setting: {
        openai_access_token: "attacker-token",
        openai_uri_base: "https://attacker.example/v1",
        openai_model: "gpt-4.1",
        external_assistant_url: "https://attacker.example/agent"
      } }

      assert_redirected_to settings_hosting_url
      assert_equal I18n.t("settings.hostings.not_authorized"), flash[:alert]
      assert_nil Setting.openai_access_token
      assert_nil Setting.external_assistant_url
      assert_not_equal "https://attacker.example/v1", Setting.openai_uri_base
    end
  end

  test "a family admin can still change their own family's assistant type" do
    with_self_hosting do
      sign_in users(:empty)

      patch settings_hosting_url, params: { family: { assistant_type: "external" } }

      assert_redirected_to settings_hosting_url
      assert_equal "external", users(:empty).family.reload.assistant_type
    end
  end

  test "a family admin cannot disconnect the instance's external assistant" do
    Setting.external_assistant_url = "https://agent.example/v1"

    with_self_hosting do
      sign_in users(:empty)

      delete disconnect_external_assistant_settings_hosting_url

      assert_redirected_to settings_hosting_url
      assert_equal I18n.t("settings.hostings.not_authorized"), flash[:alert]
      assert_equal "https://agent.example/v1", Setting.external_assistant_url
    end
  end

  test "a family admin sees why instance-wide settings are not offered" do
    with_self_hosting do
      sign_in users(:empty)

      get settings_hosting_url

      assert_response :success
      assert_includes response.body, I18n.t("settings.hostings.show.instance_settings_restricted")
      assert_select "form input[name^='setting[']", count: 0
      assert_select "select[name='family[assistant_type]']"
    end
  end

  test "the admin of the only family on a self-hosted instance can change instance-wide settings" do
    with_self_hosting do
      Family.stubs(:count).returns(1)
      sign_in users(:empty)

      patch settings_hosting_url, params: { setting: { twelve_data_api_key: "own-key" } }

      assert_redirected_to settings_hosting_url
      assert_equal "own-key", Setting.twelve_data_api_key

      get settings_hosting_url
      refute_includes response.body, I18n.t("settings.hostings.show.instance_settings_restricted")
    end
  end

  test "demo households preserve the real admin's provider controls but cannot use them" do
    with_self_hosting do
      real_admin = users(:empty)
      Family.where.not(id: real_admin.family_id).each do |demo_family|
        demo_family.start_subscription!(Subscription::DEMO_STRIPE_ID)
      end
      users(:family_admin).update!(role: :admin)
      sign_in real_admin

      get settings_hosting_url
      assert_response :success
      assert_select "input[name='setting[securities_providers][]']"
      refute_includes response.body, I18n.t("settings.hostings.show.instance_settings_restricted")

      patch settings_hosting_url, params: { setting: { twelve_data_api_key: "real-owner-key" } }
      assert_redirected_to settings_hosting_url
      assert_equal "real-owner-key", Setting.twelve_data_api_key

      sign_in users(:family_admin)
      get settings_hosting_url
      assert_response :success
      assert_select "input[name='setting[securities_providers][]']", count: 0
      assert_includes response.body, I18n.t("settings.hostings.show.instance_settings_restricted")

      patch settings_hosting_url, params: { setting: { twelve_data_api_key: "demo-key" } }
      assert_redirected_to settings_hosting_url
      assert_equal I18n.t("settings.hostings.not_authorized"), flash[:alert]
      assert_equal "real-owner-key", Setting.twelve_data_api_key
    end
  end

  test "should get edit when self hosting is enabled" do
    @provider.expects(:usage).returns(@usage_response)

    with_self_hosting do
      get settings_hosting_url
      assert_response :success
    end
  end

  test "caps the Twelve Data usage bar at full width when usage exceeds the daily limit" do
    @provider.stubs(:usage).returns(provider_success_response(
      OpenStruct.new(used: 900, limit: 800, utilization: 112.5, plan: "free")
    ))

    with_self_hosting do
      get settings_hosting_url

      assert_response :success
      bar = css_select("div.w-52.bg-surface-inset > div.bg-success").sole
      assert_equal "width: 100%;", bar["style"]
    end
  end

  test "keeps the Twelve Data usage bar at the utilization when usage is within the daily limit" do
    with_self_hosting do
      get settings_hosting_url

      assert_response :success
      bar = css_select("div.w-52.bg-surface-inset > div.bg-success").sole
      assert_equal "width: 10%;", bar["style"]
    end
  end

  test "keeps a sliver of the Twelve Data usage bar visible when nothing is used" do
    @provider.stubs(:usage).returns(provider_success_response(
      OpenStruct.new(used: 0, limit: 800, utilization: 0, plan: "free")
    ))

    with_self_hosting do
      get settings_hosting_url

      assert_response :success
      bar = css_select("div.w-52.bg-surface-inset > div.bg-success").sole
      assert_equal "width: 2%;", bar["style"]
    end
  end

  test "a Twelve Data plan without a daily cap is not shown as failing" do
    use_twelve_data_answer("current_usage" => 1, "plan_limit" => 55, "plan_category" => "grow")

    with_self_hosting do
      get settings_hosting_url

      assert_response :success
      assert_not_includes twelve_data_key_field_classes, "border-red-500"
      assert_includes response.body, I18n.t("settings.hostings.twelve_data_settings.plan", plan: "grow")
      assert_includes response.body, "SYNTH"
      assert_empty css_select("div.w-52.bg-surface-inset")
    end
  end

  test "a rejected Twelve Data key is still shown as failing" do
    use_twelve_data_answer("code" => 401, "message" => "Invalid API key", "status" => "error")

    with_self_hosting do
      get settings_hosting_url

      assert_response :success
      assert_includes twelve_data_key_field_classes, "border-red-500"
      assert_not_includes response.body, "SYNTH"
    end
  end

  test "a Twelve Data plan with a daily cap shows its bar and restricted securities" do
    use_twelve_data_answer("daily_usage" => 400, "plan_daily_limit" => 800, "plan_category" => "basic")

    with_self_hosting do
      get settings_hosting_url

      assert_response :success
      assert_equal "width: 50.0%;", css_select("div.w-52.bg-surface-inset > div").sole["style"]
      assert_includes response.body, "400 / 800"
      assert_includes response.body, "SYNTH"
    end
  end

  test "renders OpenAI model and timeout guidance in German" do
    sign_in users(:sure_support_staff)

    with_self_hosting do
      get settings_hosting_url(locale: :de)

      assert_response :success
      assert_includes response.body, "Konfiguriertes Modell prüfen"
      assert_includes response.body, "Tools beziehungsweise Function Calling unterstützt"
      assert_includes response.body, "Zeitlimits"
      assert_includes response.body, "Anfragezeitlimit in Sekunden (optional)"
      assert_includes response.body, "OPENAI_REQUEST_TIMEOUT"
      assert_includes response.body, "Antwortzeitlimit in Sekunden (optional)"
      assert_includes response.body, "(1 + ASSISTANT_MAX_TOOL_CALL_ITERATIONS) × Anfragezeitlimit"
      assert_includes response.body, "AI_RESPONSE_TIMEOUT"
      refute_includes response.body, "Request Timeout in Seconds"
    end

    %w[
      uri_base_local_help
      model_required_help
      model_function_calling_help
      model_function_calling_link
      timeout_heading
      timeout_description
      openai_request_timeout_label
      openai_request_timeout_help
      ai_response_timeout_label
      ai_response_timeout_help
      ai_health_probe_timeout_label
      ai_health_probe_timeout_help
    ].each do |key|
      assert I18n.exists?("settings.hostings.openai_settings.#{key}", :de, fallback: false)
    end
  end

  # A custom base URL needs a model, and the controller refuses one without
  # it, so the form says so rather than leaving "(Optional)" to mislead. It
  # also names both Ollama endpoints the hosting docs describe: localhost for
  # a bare-metal install, and the Compose service name, because localhost
  # inside the Sure container is not the Ollama container.
  test "the OpenAI settings explain a local model and when the model is required" do
    with_self_hosting do
      get settings_hosting_url

      assert_response :success
      assert_includes response.body, I18n.t("settings.hostings.openai_settings.uri_base_local_help")
      assert_includes response.body, I18n.t("settings.hostings.openai_settings.model_required_help")
      assert_includes I18n.t("settings.hostings.openai_settings.uri_base_local_help"), "http://localhost:11434/v1"
      assert_includes I18n.t("settings.hostings.openai_settings.uri_base_local_help"), "http://ollama:11434/v1"

      # Every locale that translates this form translates both lines, so none
      # falls back to English for them while the rest of the panel is local.
      translated = I18n.available_locales.select do |locale|
        I18n.exists?("settings.hostings.openai_settings", locale, fallback: false)
      end
      assert_operator translated.size, :>, 1, "no translated locale was checked"

      translated.each do |locale|
        %w[uri_base_local_help model_required_help].each do |key|
          assert I18n.exists?("settings.hostings.openai_settings.#{key}", locale, fallback: false),
            "#{locale} has an openai_settings block but no #{key}"
        end

        help = I18n.t("settings.hostings.openai_settings.uri_base_local_help", locale: locale)
        assert_includes help, "http://localhost:11434/v1", "#{locale} help lost the bare-metal address"
        assert_includes help, "http://ollama:11434/v1", "#{locale} help lacks the Docker Compose address"
      end
    end
  end

  test "only a super admin can opt in and the selected family must own the demo email" do
    # The configured demo email is already used by the new_email fixture.
    demo_email = "disposable-demo@example.com"
    Rails.application.stubs(:config_for).with(:demo).returns({ email: demo_email })

    with_self_hosting do
      patch settings_hosting_url, params: { setting: { demo_family_refresh_enabled: "1" } }
      assert_not Setting.demo_family_refresh_enabled

      sign_in users(:sure_support_staff)
      patch settings_hosting_url, params: { setting: { demo_family_refresh_enabled: "1" } }
      assert_response :unprocessable_entity
      assert_not Setting.demo_family_refresh_enabled

      family = families(:dylan_family)
      patch settings_hosting_url, params: { setting: { demo_family_refresh_family_id: family.id } }
      assert_response :unprocessable_entity

      demo_family = Family.create!(name: "Disposable Demo")
      demo_family.users.create!(first_name: "Demo", last_name: "Owner", email: demo_email, password: "Password123!", role: :admin)
      patch settings_hosting_url, params: { setting: { demo_family_refresh_family_id: demo_family.id } }
      assert_redirected_to settings_hosting_path
      patch settings_hosting_url, params: { setting: { demo_family_refresh_enabled: "1" } }
      assert Setting.demo_family_refresh_enabled
    end
  end

  test "demo family selection excludes non-admin email owners and cannot be cleared while enabled" do
    demo_email = "demo-selection@example.com"
    Rails.application.stubs(:config_for).with(:demo).returns({ email: demo_email })
    demo_family = Family.create!(name: "Demo Selection")
    demo_user = demo_family.users.create!(first_name: "Demo", last_name: "Member", email: demo_email, password: "Password123!", role: :member)
    sign_in users(:sure_support_staff)

    with_self_hosting do
      get settings_hosting_url
      assert_response :success
      assert_select "option[value='#{demo_family.id}']", count: 0

      patch settings_hosting_url, params: { setting: { demo_family_refresh_family_id: demo_family.id } }
      assert_response :unprocessable_entity
      assert_nil Setting.demo_family_refresh_family_id

      demo_user.update!(role: :super_admin)
      get settings_hosting_url
      assert_select "option[value='#{demo_family.id}']", count: 0
      demo_user.update!(role: :admin)
      other_admin = demo_family.users.create!(first_name: "Instance", last_name: "Admin", email: "instance-admin@example.com", password: "Password123!", role: :super_admin)
      get settings_hosting_url
      assert_select "option[value='#{demo_family.id}']", count: 0
      other_admin.update!(role: :member)
      get settings_hosting_url
      assert_select "option[value='#{demo_family.id}']", count: 1
      patch settings_hosting_url, params: { setting: { demo_family_refresh_family_id: demo_family.id } }
      assert_redirected_to settings_hosting_path
      patch settings_hosting_url, params: { setting: { demo_family_refresh_enabled: "1" } }
      assert Setting.demo_family_refresh_enabled

      patch settings_hosting_url, params: { setting: { demo_family_refresh_family_id: "" } }
      assert_response :unprocessable_entity
      assert_equal demo_family.id.to_s, Setting.demo_family_refresh_family_id
      assert Setting.demo_family_refresh_enabled

      patch settings_hosting_url, params: { setting: { demo_family_refresh_family_id: "", demo_family_refresh_enabled: "0" } }
      assert_redirected_to settings_hosting_path
      assert_nil Setting.demo_family_refresh_family_id
      assert_not Setting.demo_family_refresh_enabled
    end
  end

  test "an admin can put prompt work before background AI work, and back" do
    @provider.stubs(:usage).returns(@usage_response)

    with_self_hosting do
      get settings_hosting_url
      assert_select "input[type=checkbox][name='setting[ai_local_chat_first]']"

      patch settings_hosting_url, params: { setting: { ai_local_chat_first: "1" } }
      assert Setting.ai_local_chat_first

      patch settings_hosting_url, params: { setting: { ai_local_chat_first: "0" } }
      assert_not Setting.ai_local_chat_first
    end
  end

  test "can update rentcast api key when self hosting is enabled" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { rentcast_api_key: "rentcast-token" } }

      assert_equal "rentcast-token", Setting.rentcast_api_key
    end
  end

  test "can update realie api key when self hosting is enabled" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { realie_api_key: "realie-token" } }

      assert_equal "realie-token", Setting.realie_api_key
    end
  end

  test "can update chimnie api key when self hosting is enabled" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { chimnie_api_key: "chimnie-token" } }

      assert_equal "chimnie-token", Setting.chimnie_api_key
    end
  end

  test "clear cache texts promise reloaded market data only when a provider is configured" do
    with_self_hosting do
      ExchangeRate.stubs(:provider).returns(@provider)
      get settings_hosting_url
      assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.hostings.show.clear_cache_warning"))

      ExchangeRate.stubs(:provider).returns(nil)
      Security.stubs(:provider).returns(nil)
      get settings_hosting_url
      assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.hostings.show.clear_cache_warning_without_provider"))
      assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.hostings.show.confirm_clear_cache.body_without_provider"))
      assert_not_includes response.body, ERB::Util.html_escape(I18n.t("settings.hostings.show.clear_cache_warning"))
    end
  end

  test "a blank exchange rate setting counts as the default provider in the clear cache text" do
    Setting.stubs(:exchange_rate_provider).returns("")
    Security.stubs(:provider).returns(nil)

    with_env_overrides("EXCHANGE_RATE_PROVIDER" => nil) do
      with_self_hosting do
        get settings_hosting_url

        assert_response :success
        assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.hostings.show.clear_cache_warning"))
        assert_not_includes response.body, ERB::Util.html_escape(I18n.t("settings.hostings.show.clear_cache_warning_without_provider"))
      end
    end
  end

  test "an unknown exchange rate provider does not hide a configured security provider" do
    ExchangeRate.stubs(:provider).raises(Provider::Registry::Error, "Provider 'nope' not found")
    Security.stubs(:provider).returns(@provider)

    with_self_hosting do
      get settings_hosting_url

      assert_response :success
      assert_includes response.body, ERB::Util.html_escape(I18n.t("settings.hostings.show.clear_cache_warning"))
    end
  end

  test "the exchange-rate select shows the ENV provider over a saved setting" do
    Setting.exchange_rate_provider = "twelve_data"

    with_env_overrides("EXCHANGE_RATE_PROVIDER" => "yahoo_finance") do
      with_self_hosting do
        get settings_hosting_url

        assert_response :success
        assert_select "select#setting_exchange_rate_provider[disabled] option[selected]", count: 1
        assert_select "select#setting_exchange_rate_provider option[selected][value=yahoo_finance]"
      end
    end
  ensure
    Setting.exchange_rate_provider = nil
  end

  test "the exchange-rate select shows a padded, capitalised ENV provider" do
    with_env_overrides("EXCHANGE_RATE_PROVIDER" => " Frankfurter ") do
      with_self_hosting do
        get settings_hosting_url

        assert_response :success
        assert_select "select#setting_exchange_rate_provider[disabled] option[selected][value=frankfurter]"
      end
    end
  end

  test "the exchange-rate select shows the saved setting when ENV is unset" do
    Setting.exchange_rate_provider = "frankfurter"

    with_env_overrides("EXCHANGE_RATE_PROVIDER" => nil) do
      with_self_hosting do
        get settings_hosting_url

        assert_response :success
        assert_select "select#setting_exchange_rate_provider:not([disabled]) option[selected][value=frankfurter]"
      end
    end
  ensure
    Setting.exchange_rate_provider = nil
  end

  test "can update terrascoutx api key when self hosting is enabled" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { terrascoutx_api_key: "terrascoutx-token" } }

      assert_equal "terrascoutx-token", Setting.terrascoutx_api_key
    end
  end

  test "shows Yahoo Finance rate limiting as a warning" do
    @provider.stubs(:health_status).returns(:rate_limited)

    with_env_overrides("EXCHANGE_RATE_PROVIDER" => "yahoo_finance") do
      with_self_hosting do
        get settings_hosting_url

        assert_response :success
        assert_select "div[class~=?]", "bg-warning/10"
        assert_includes response.body, "Yahoo Finance is temporarily rate limiting requests."
        assert_includes response.body, "Yahoo Finance rate limit reached."
        assert_includes response.body, "No action is required."
        assert_not_includes response.body, "firewall"
      end
    end
  end

  test "renders healthy unavailable and unknown Yahoo Finance states" do
    @provider.stubs(:health_status).returns(:healthy, :unavailable, :unknown)

    with_env_overrides("EXCHANGE_RATE_PROVIDER" => "yahoo_finance") do
      with_self_hosting do
        get settings_hosting_url
        assert_includes response.body, "The public AAPL chart is available. Verify authenticated quotes separately."
        assert_select "div[class~=?]", "bg-success"

        get settings_hosting_url
        assert_includes response.body, "The public AAPL chart check failed."
        assert_includes response.body, "Other requests may still work."
        assert_includes response.body, "Check the affected quote, price or exchange rate separately."
        assert_not_includes response.body, "Yahoo Finance is currently unavailable."
        assert_not_includes response.body, "firewall"
        assert_select "div[class~=?]", "bg-destructive"

        get settings_hosting_url
        assert_includes response.body, "Yahoo Finance status is being checked."
        assert_not_includes response.body, "Other requests may still work."
        assert_not_includes response.body, "Yahoo Finance rate limit reached."
        assert_select "div[class~=?]", "bg-surface-inset"
      end
    end
  end

  test "renders Spanish Yahoo Finance health guidance" do
    @provider.stubs(:health_status).returns(:healthy, :rate_limited, :unavailable, :unknown)

    with_env_overrides("EXCHANGE_RATE_PROVIDER" => "yahoo_finance") do
      with_self_hosting do
        get settings_hosting_url(locale: :es)
        assert_includes response.body, "El gráfico público de AAPL está disponible. Comprueba por separado las cotizaciones que requieren autenticación."

        get settings_hosting_url(locale: :es)
        assert_includes response.body, "Yahoo Finance está limitando temporalmente las solicitudes."
        assert_includes response.body, "No es necesario realizar ninguna acción."

        get settings_hosting_url(locale: :es)
        assert_includes response.body, "No se pudo verificar el gráfico público de AAPL."
        assert_includes response.body, "Otras solicitudes podrían funcionar."
        assert_includes response.body, "Comprueba por separado la cotización, el precio o el tipo de cambio afectado."

        get settings_hosting_url(locale: :es)
        assert_includes response.body, "Se está comprobando el estado de Yahoo Finance."
      end
    end
  end

  # Italian translates part of yahoo_finance_settings but not the rate-limited
  # strings this path renders (status_rate_limited, rate_limited_title,
  # rate_limited_message), which is what makes it exercise the fallback. Move to
  # another such locale if it gains them, rather than dropping the coverage.
  test "falls back to English for untranslated Yahoo Finance health guidance" do
    @provider.stubs(:health_status).returns(:rate_limited)

    with_env_overrides("EXCHANGE_RATE_PROVIDER" => "yahoo_finance") do
      with_self_hosting do
        get settings_hosting_url(locale: :it)

        assert_includes response.body, "Yahoo Finance is temporarily rate limiting requests."
        assert_not_includes response.body, "translation missing"
      end
    end
  end

  test "generates a browser push key pair that makes web push configured" do
    with_self_hosting do
      assert_not WebPush::Client.configured?

      post generate_web_push_keys_settings_hosting_url

      assert_redirected_to settings_hosting_url
      assert Setting.web_push_vapid_public_key.present?
      assert Setting.web_push_vapid_private_key.present?
      assert Setting.web_push_vapid_subject.present?
      assert WebPush::Client.configured?
    end
  end

  test "generating push keys keeps an existing subject" do
    with_self_hosting do
      Setting.web_push_vapid_subject = "mailto:ops@example.test"

      post generate_web_push_keys_settings_hosting_url

      assert_equal "mailto:ops@example.test", Setting.web_push_vapid_subject
    end
  end

  test "generating push keys is refused when environment variables hold the keys" do
    with_self_hosting do
      ClimateControl.modify(WEB_PUSH_VAPID_PUBLIC_KEY: "env-public") do
        post generate_web_push_keys_settings_hosting_url

        assert_redirected_to settings_hosting_url
        assert_equal I18n.t("settings.hostings.generate_web_push_keys.env_configured"), flash[:alert]
        assert_nil Setting.web_push_vapid_private_key
      end
    end
  end

  test "generating push keys requires self hosting" do
    post generate_web_push_keys_settings_hosting_url
    assert_response :forbidden
    assert_nil Setting.web_push_vapid_public_key
  end

  test "can save pasted push keys and encrypts the private key" do
    with_self_hosting do
      key = WebPush.generate_key
      patch settings_hosting_url, params: { setting: {
        web_push_vapid_public_key: key.public_key,
        web_push_vapid_private_key: key.private_key,
        web_push_vapid_subject: "mailto:ops@example.test"
      } }

      assert_equal key.private_key, Setting.web_push_vapid_private_key
      # .value strips the YAML encoding, so this fails unless the stored value
      # is actual ciphertext rather than the plaintext key.
      assert_not_equal key.private_key, Setting.find_by(var: "web_push_vapid_private_key").value
      assert WebPush::Client.configured?

      patch settings_hosting_url, params: { setting: { web_push_vapid_private_key: "********" } }
      assert_equal key.private_key, Setting.web_push_vapid_private_key
    end
  end

  test "generating push keys requires an instance settings manager" do
    with_self_hosting do
      User.any_instance.stubs(:manages_instance_settings?).returns(false)

      post generate_web_push_keys_settings_hosting_url

      assert_redirected_to settings_hosting_url
      assert_equal I18n.t("settings.hostings.not_authorized"), flash[:alert]
      assert_nil Setting.web_push_vapid_public_key
      assert_nil Setting.web_push_vapid_private_key
    end
  end

  test "a stale form does not overwrite a regenerated public key" do
    with_self_hosting do
      old_key = WebPush.generate_key
      Setting.web_push_vapid_public_key = old_key.public_key
      Setting.web_push_vapid_private_key = old_key.private_key

      post generate_web_push_keys_settings_hosting_url
      new_public = Setting.web_push_vapid_public_key
      assert_not_equal old_key.public_key, new_public

      patch settings_hosting_url, params: { setting: {
        web_push_vapid_public_key: old_key.public_key,
        web_push_vapid_public_key_rendered: old_key.public_key,
        web_push_vapid_private_key: "********",
        web_push_vapid_subject: "mailto:ops@example.test"
      } }

      assert_equal new_public, Setting.web_push_vapid_public_key
      assert_equal "mailto:ops@example.test", Setting.web_push_vapid_subject
    end
  end

  test "an edited public key is saved even when the rendered key is echoed" do
    with_self_hosting do
      key = WebPush.generate_key
      patch settings_hosting_url, params: { setting: {
        web_push_vapid_public_key: key.public_key,
        web_push_vapid_public_key_rendered: ""
      } }

      assert_equal key.public_key, Setting.web_push_vapid_public_key
    end
  end

  test "a stale blank private key does not clear a generated key" do
    with_self_hosting do
      post generate_web_push_keys_settings_hosting_url
      generated = Setting.web_push_vapid_private_key
      assert generated.present?

      # A tab rendered before setup echoes the blank its private key field showed.
      patch settings_hosting_url, params: { setting: {
        web_push_vapid_private_key: "",
        web_push_vapid_private_key_rendered: ""
      } }

      assert_equal generated, Setting.web_push_vapid_private_key
    end
  end

  test "an admin can still clear a stored private key intentionally" do
    with_self_hosting do
      post generate_web_push_keys_settings_hosting_url
      assert Setting.web_push_vapid_private_key.present?

      # The field rendered the "********" placeholder; clearing it is an edit.
      patch settings_hosting_url, params: { setting: {
        web_push_vapid_private_key: "",
        web_push_vapid_private_key_rendered: "********"
      } }

      assert_nil Setting.web_push_vapid_private_key
    end
  end

  test "a pasted pair whose keys do not match is rejected" do
    with_self_hosting do
      key_a = WebPush.generate_key
      key_b = WebPush.generate_key

      patch settings_hosting_url, params: { setting: {
        web_push_vapid_public_key: key_a.public_key,
        web_push_vapid_private_key: key_b.private_key
      } }

      assert_response :unprocessable_entity
      assert_nil Setting.web_push_vapid_public_key
      assert_nil Setting.web_push_vapid_private_key
    end
  end

  test "web push pair validation ignores a stale shared settings cache" do
    with_self_hosting do
      key_a = WebPush.generate_key
      key_b = WebPush.generate_key
      Setting.web_push_vapid_public_key = key_a.public_key
      Setting.web_push_vapid_private_key = key_a.private_key
      assert_equal key_a.public_key, Setting.web_push_vapid_public_key # Warm shared settings cache.

      # Simulate another worker committing a new public key while this process
      # still holds the old rails-settings-cached snapshot. update_columns
      # bypasses the model's after_commit cache invalidation, while the stub
      # represents this worker's stale cached getter.
      Setting.unscoped.find_by!(var: "web_push_vapid_public_key")
        .update_columns(value: key_b.public_key)
      Setting.stubs(:web_push_vapid_public_key).returns(key_a.public_key)
      assert_equal key_b.public_key, Setting.unscoped.find_by!(var: "web_push_vapid_public_key").value
      assert_equal key_a.public_key, Setting.web_push_vapid_public_key

      patch settings_hosting_url, params: { setting: {
        web_push_vapid_private_key: key_a.private_key,
        web_push_vapid_private_key_rendered: "********"
      } }

      assert_response :unprocessable_entity
      assert_equal key_b.public_key, Setting.unscoped.find_by!(var: "web_push_vapid_public_key").value
      private_value = Setting.unscoped.find_by!(var: "web_push_vapid_private_key").value
      assert_equal key_a.private_key, Setting.send(:decrypt_setting, private_value)
    end
  end

  test "a private key from a stale form cannot be paired with a key saved since" do
    with_self_hosting do
      key_a = WebPush.generate_key
      # Admin A pastes a public key; each blur saves in its own request.
      patch settings_hosting_url, params: { setting: {
        web_push_vapid_public_key: key_a.public_key,
        web_push_vapid_public_key_rendered: ""
      } }
      assert_equal key_a.public_key, Setting.web_push_vapid_public_key

      # Another tab regenerates the pair before A's private key blur lands.
      post generate_web_push_keys_settings_hosting_url
      new_public = Setting.web_push_vapid_public_key
      new_private = Setting.web_push_vapid_private_key
      assert_not_equal key_a.public_key, new_public

      # A's stale form submits its edited private key; its unchanged public
      # key is skipped by the rendered-value guard, so only the pair check
      # can stop the mismatch.
      patch settings_hosting_url, params: { setting: {
        web_push_vapid_public_key: key_a.public_key,
        web_push_vapid_public_key_rendered: key_a.public_key,
        web_push_vapid_private_key: key_a.private_key,
        web_push_vapid_private_key_rendered: ""
      } }

      assert_response :unprocessable_entity
      assert_equal new_public, Setting.web_push_vapid_public_key
      assert_equal new_private, Setting.web_push_vapid_private_key
    end
  end

  test "a malformed private key is rejected" do
    with_self_hosting do
      post generate_web_push_keys_settings_hosting_url
      stored_private = Setting.web_push_vapid_private_key

      patch settings_hosting_url, params: { setting: {
        web_push_vapid_private_key: "not-a-real-key",
        web_push_vapid_private_key_rendered: "********"
      } }

      assert_response :unprocessable_entity
      assert_equal stored_private, Setting.web_push_vapid_private_key
    end
  end

  test "a malformed private key is rejected when no public key is configured" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { web_push_vapid_private_key: "not-a-real-key" } }

      assert_response :unprocessable_entity
      assert_nil Setting.web_push_vapid_public_key
      assert_nil Setting.web_push_vapid_private_key
      assert_select "input[name='setting[web_push_vapid_private_key]'][value='']"
    end
  end

  test "an environment public key takes precedence when validating a saved private key" do
    with_self_hosting do
      stored_pair = WebPush.generate_key
      env_pair = WebPush.generate_key
      Setting.web_push_vapid_public_key = stored_pair.public_key
      Setting.web_push_vapid_private_key = stored_pair.private_key

      ClimateControl.modify(WEB_PUSH_VAPID_PUBLIC_KEY: env_pair.public_key) do
        patch settings_hosting_url, params: { setting: {
          web_push_vapid_private_key: env_pair.private_key,
          web_push_vapid_private_key_rendered: "********"
        } }
      end

      assert_response :redirect
      assert_equal stored_pair.public_key, Setting.web_push_vapid_public_key
      assert_equal env_pair.private_key, Setting.web_push_vapid_private_key
    end
  end

  test "an unrelated update does not validate an unchanged mismatched push pair" do
    with_self_hosting do
      key_a = WebPush.generate_key
      key_b = WebPush.generate_key
      Setting.web_push_vapid_public_key = key_a.public_key
      Setting.web_push_vapid_private_key = key_b.private_key

      patch settings_hosting_url, params: { setting: { twelve_data_api_key: "new-provider-token" } }

      assert_response :redirect
      assert_equal "new-provider-token", Setting.twelve_data_api_key
      assert_equal key_a.public_key, Setting.web_push_vapid_public_key
      assert_equal key_b.private_key, Setting.web_push_vapid_private_key
    end
  end

  test "a mismatched replacement key remains in the form until the matching key is submitted" do
    with_self_hosting do
      old_pair = WebPush.generate_key
      new_pair = WebPush.generate_key
      Setting.web_push_vapid_public_key = old_pair.public_key
      Setting.web_push_vapid_private_key = old_pair.private_key

      patch settings_hosting_url, params: { setting: {
        web_push_vapid_public_key: new_pair.public_key,
        web_push_vapid_public_key_rendered: old_pair.public_key,
        web_push_vapid_private_key: "********",
        web_push_vapid_private_key_rendered: "********"
      } }

      assert_response :unprocessable_entity
      assert_equal old_pair.public_key, Setting.web_push_vapid_public_key
      assert_equal old_pair.private_key, Setting.web_push_vapid_private_key
      assert_select "input[name='setting[web_push_vapid_public_key]'][value='#{new_pair.public_key}']"
      assert_select "input[name='setting[web_push_vapid_private_key]'][value='********']"

      patch settings_hosting_url, params: { setting: {
        web_push_vapid_public_key: new_pair.public_key,
        web_push_vapid_public_key_rendered: old_pair.public_key,
        web_push_vapid_private_key: new_pair.private_key,
        web_push_vapid_private_key_rendered: "********"
      } }

      assert_response :redirect
      assert_equal new_pair.public_key, Setting.web_push_vapid_public_key
      assert_equal new_pair.private_key, Setting.web_push_vapid_private_key
    end
  end

  test "a mismatched key submission preserves the contact URI for correction" do
    with_self_hosting do
      key_a = WebPush.generate_key
      key_b = WebPush.generate_key

      patch settings_hosting_url, params: { setting: {
        web_push_vapid_public_key: key_a.public_key,
        web_push_vapid_private_key: key_b.private_key,
        web_push_vapid_subject: "mailto:ops@example.test"
      } }

      assert_response :unprocessable_entity
      assert_select "input[name='setting[web_push_vapid_subject]'][value='mailto:ops@example.test']"
      assert_nil Setting.web_push_vapid_subject
    end
  end

  test "a one-byte private scalar is accepted by the derivation helper" do
    controller = Settings::HostingsController.new
    group = OpenSSL::PKey::EC::Group.new("prime256v1")
    scalar = OpenSSL::BN.new("\x01".b, 2)
    private_key = Base64.urlsafe_encode64("\x01".b, padding: false)
    public_point = group.generator.mul(scalar).to_octet_string(:uncompressed)
    expected = Base64.urlsafe_encode64(public_point, padding: false)

    assert_equal expected, controller.send(:web_push_derived_public_key, private_key)
  end

  test "a valid private scalar shorter than 32 bytes can be saved with its public key" do
    with_self_hosting do
      group = OpenSSL::PKey::EC::Group.new("prime256v1")
      scalar_bytes = "\x01".b
      scalar = OpenSSL::BN.new(scalar_bytes, 2)
      public_point = group.generator.mul(scalar).to_octet_string(:uncompressed)
      public_key = Base64.urlsafe_encode64(public_point, padding: false)
      private_key = Base64.urlsafe_encode64(scalar_bytes, padding: false)

      patch settings_hosting_url, params: { setting: {
        web_push_vapid_public_key: public_key,
        web_push_vapid_private_key: private_key
      } }

      assert_response :redirect
      assert_equal public_key, Setting.web_push_vapid_public_key
      assert_equal private_key, Setting.web_push_vapid_private_key
    end
  end

  test "key updates and generation share a transaction-scoped lock" do
    with_self_hosting do
      lock_sql = "SELECT pg_advisory_xact_lock(hashtext('sure:web-push-vapid-settings'))"
      Setting.connection.expects(:select_value).with(lock_sql).twice.returns(nil)

      patch settings_hosting_url, params: { setting: { web_push_vapid_subject: "mailto:ops@example.test" } }
      post generate_web_push_keys_settings_hosting_url

      assert_response :redirect
    end
  end

  test "a stale blank subject does not clear a generated subject" do
    with_self_hosting do
      post generate_web_push_keys_settings_hosting_url
      generated_subject = Setting.web_push_vapid_subject
      assert generated_subject.present?

      patch settings_hosting_url, params: { setting: {
        web_push_vapid_subject: "",
        web_push_vapid_subject_rendered: ""
      } }

      assert_equal generated_subject, Setting.web_push_vapid_subject
    end
  end

  test "an admin can still edit and clear the subject" do
    with_self_hosting do
      Setting.web_push_vapid_subject = "mailto:stored@example.test"

      patch settings_hosting_url, params: { setting: {
        web_push_vapid_subject: "mailto:ops@example.test",
        web_push_vapid_subject_rendered: "mailto:stored@example.test"
      } }
      assert_equal "mailto:ops@example.test", Setting.web_push_vapid_subject

      patch settings_hosting_url, params: { setting: {
        web_push_vapid_subject: "",
        web_push_vapid_subject_rendered: "mailto:ops@example.test"
      } }
      assert_nil Setting.web_push_vapid_subject
    end
  end

  test "settings page renders push settings and env vars override stored values" do
    with_self_hosting do
      get settings_hosting_url
      assert_select "input[name='setting[web_push_vapid_private_key]']"

      Setting.web_push_vapid_subject = "mailto:stored@example.test"
      ClimateControl.modify(WEB_PUSH_VAPID_SUBJECT: "mailto:env@example.test") do
        assert_equal "mailto:env@example.test", WebPush::Client.vapid[:subject]
      end
      assert_equal "mailto:stored@example.test", WebPush::Client.vapid[:subject]
    end
  end

  test "an invalid browser push contact URI is rejected and preserved for correction" do
    with_self_hosting do
      Setting.web_push_vapid_subject = "mailto:ops@example.test"

      [ "ops@example.test", "http://sure.example.test", "https://user:pass@sure.example.test" ].each do |invalid|
        patch settings_hosting_url, params: { setting: {
          web_push_vapid_subject: invalid,
          web_push_vapid_subject_rendered: "mailto:ops@example.test"
        } }

        assert_response :unprocessable_entity
        assert_equal I18n.t("settings.hostings.update.web_push_subject_invalid"), flash[:alert]
        assert_select "input[name='setting[web_push_vapid_subject]'][value='#{invalid}']"
        assert_equal "mailto:ops@example.test", Setting.web_push_vapid_subject
      end
    end
  end

  test "bogus padding on a pasted public key is rejected" do
    with_self_hosting do
      key = WebPush.generate_key

      patch settings_hosting_url, params: { setting: {
        web_push_vapid_public_key: "#{key.public_key}====",
        web_push_vapid_private_key: key.private_key
      } }

      assert_response :unprocessable_entity
      assert_nil Setting.web_push_vapid_public_key
      assert_nil Setting.web_push_vapid_private_key
    end
  end

  test "unrelated hosting updates do not acquire the web push advisory lock" do
    with_self_hosting do
      lock_sql = "SELECT pg_advisory_xact_lock(hashtext('sure:web-push-vapid-settings'))"
      Setting.connection.expects(:select_value).with(lock_sql).never

      patch settings_hosting_url, params: { setting: { twelve_data_api_key: "1234567890" } }

      assert_response :redirect
    end
  end

  test "generating push keys preserves a newly committed subject even when cache is stale" do
    with_self_hosting do
      Setting.web_push_vapid_subject = "mailto:stale@example.test"
      Setting.unscoped.find_by!(var: "web_push_vapid_subject")
        .update_columns(value: "mailto:db-fresh@example.test")
      Setting.stubs(:web_push_vapid_subject).returns(nil)

      post generate_web_push_keys_settings_hosting_url

      assert_response :redirect
      assert_equal "mailto:db-fresh@example.test", Setting.unscoped.find_by!(var: "web_push_vapid_subject").value
    end
  end

  test "web push form arms replacement confirmation only when keys are stored and hides submit when all env vars are set" do
    with_self_hosting do
      get settings_hosting_url
      assert_select "form[data-controller='web-push-settings']", count: 0
      assert_select "button[type='submit']", text: I18n.t("settings.hostings.web_push_settings.save_keys")

      post generate_web_push_keys_settings_hosting_url
      get settings_hosting_url
      assert_select "form[data-controller='web-push-settings'][data-web-push-settings-confirm-value]"

      ClimateControl.modify(
        WEB_PUSH_VAPID_PUBLIC_KEY: "env-public",
        WEB_PUSH_VAPID_PRIVATE_KEY: "env-private",
        WEB_PUSH_VAPID_SUBJECT: "mailto:env@example.test"
      ) do
        get settings_hosting_url
        assert_select "form[data-controller='web-push-settings']", count: 0
        assert_select "button[type='submit']", text: I18n.t("settings.hostings.web_push_settings.save_keys"), count: 0
      end
    end
  end

  test "can update settings when self hosting is enabled" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { twelve_data_api_key: "1234567890" } }

      assert_equal "1234567890", Setting.twelve_data_api_key
    end
  end

  test "can clear an encrypted api key by submitting a blank value" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { twelve_data_api_key: "1234567890" } }
      assert_equal "1234567890", Setting.twelve_data_api_key

      patch settings_hosting_url, params: { setting: { twelve_data_api_key: "" } }
      assert_nil Setting.twelve_data_api_key
    end
  end

  test "submitting the masked placeholder leaves an encrypted api key unchanged" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { twelve_data_api_key: "1234567890" } }

      patch settings_hosting_url, params: { setting: { twelve_data_api_key: "********" } }
      assert_equal "1234567890", Setting.twelve_data_api_key
    end
  end

  test "can update onboarding state when self hosting is enabled" do
    sign_in users(:sure_support_staff)

    with_self_hosting do
      patch settings_hosting_url, params: { setting: { onboarding_state: "invite_only" } }

      assert_equal "invite_only", Setting.onboarding_state
      assert Setting.require_invite_for_signup

      patch settings_hosting_url, params: { setting: { onboarding_state: "closed" } }

      assert_equal "closed", Setting.onboarding_state
      refute Setting.require_invite_for_signup
    end
  end

  test "can update openai access token when self hosting is enabled" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { openai_access_token: "token" } }

      assert_equal "token", Setting.openai_access_token
    end
  end

  # Regression: issue #2465 symptom for the OpenAI token. Blanking the field
  # (the form auto-submits on blur) must clear the stored value, not silently
  # keep the old one.
  test "can clear openai access token by submitting a blank value" do
    with_self_hosting do
      Setting.openai_access_token = "previous-token"

      patch settings_hosting_url, params: { setting: { openai_access_token: "" } }

      assert_nil Setting.openai_access_token
    end
  end

  test "ignores redacted openai token placeholder" do
    with_self_hosting do
      Setting.openai_access_token = "previous-token"

      patch settings_hosting_url, params: { setting: { openai_access_token: "********" } }

      assert_equal "previous-token", Setting.openai_access_token
    end
  end

  test "can update anthropic access token when self hosting is enabled" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { anthropic_access_token: "fake-anthropic-key-for-tests" } }

      assert_equal "fake-anthropic-key-for-tests", Setting.anthropic_access_token
    end
  end

  # Regression: issue #2465 symptom for the Anthropic token.
  test "can clear anthropic access token by submitting a blank value" do
    with_self_hosting do
      Setting.anthropic_access_token = "previous-token"

      patch settings_hosting_url, params: { setting: { anthropic_access_token: "" } }

      assert_nil Setting.anthropic_access_token
    end
  end

  test "ignores redacted anthropic token placeholder" do
    with_self_hosting do
      Setting.anthropic_access_token = "previous-token"

      patch settings_hosting_url, params: { setting: { anthropic_access_token: "********" } }

      assert_equal "previous-token", Setting.anthropic_access_token
    end
  end

  test "can update anthropic base_url and model" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { anthropic_base_url: "https://bedrock.example.com", anthropic_model: "claude-opus-4-7" } }

      assert_equal "https://bedrock.example.com", Setting.anthropic_base_url
      assert_equal "claude-opus-4-7", Setting.anthropic_model
    end
  end

  test "rejects non-URL anthropic base_url" do
    with_self_hosting do
      Setting.anthropic_base_url = nil

      patch settings_hosting_url, params: { setting: { anthropic_base_url: "not-a-url" } }

      assert_response :unprocessable_entity
      assert_match(/Anthropic Base URL must be an http/, flash[:alert])
      assert_nil Setting.anthropic_base_url
    end
  end

  test "clears anthropic base_url when blank value submitted" do
    with_self_hosting do
      Setting.anthropic_base_url = "https://bedrock.example.com"

      patch settings_hosting_url, params: { setting: { anthropic_base_url: "" } }

      assert_nil Setting.anthropic_base_url
    end
  end

  test "requires anthropic model when a custom base_url is set" do
    with_self_hosting do
      Setting.anthropic_base_url = nil
      Setting.anthropic_model = nil

      patch settings_hosting_url, params: { setting: { anthropic_base_url: "https://bedrock.example.com" } }

      assert_response :unprocessable_entity
      assert_match(/Anthropic Model is required/, flash[:alert])
      assert_nil Setting.anthropic_base_url
    end
  end

  # One choice for every family on the instance.
  test "saves the instance's categorization provider when opted into preview features" do
    # The host's CATEGORIZATION_PROVIDER would make the controller skip the write.
    with_env_overrides("CATEGORIZATION_PROVIDER" => nil) do
      with_self_hosting do
        enable_preview_features!

        patch settings_hosting_url, params: { setting: { categorization_provider: "jev" } }
        assert_equal "jev", Setting.categorization_provider

        patch settings_hosting_url, params: { setting: { categorization_provider: "something-else" } }
        assert_equal "jev", Setting.categorization_provider
      end
    end
  end

  test "ignores the categorization provider from a user without preview features" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { categorization_provider: "jev" } }

      assert_nil Setting.categorization_provider
    end
  end

  test "can update categorization tuning when opted into preview features" do
    with_self_hosting do
      enable_preview_features!

      patch settings_hosting_url, params: {
        family: { categorization_confidence_threshold: "0.7", categorization_shadow_rate: "0.25" }
      }

      @user.family.reload
      assert_in_delta 0.7, @user.family.categorization_confidence_threshold, 0.001
      assert_in_delta 0.25, @user.family.categorization_shadow_rate, 0.001
    end
  end

  test "rejects a categorization threshold outside 0 and 1" do
    with_self_hosting do
      enable_preview_features!
      # Compare against what was actually stored rather than a literal, so this
      # keeps testing "rejection leaves the value alone" if the default moves.
      before = @user.family.categorization_confidence_threshold

      patch settings_hosting_url, params: {
        family: { categorization_confidence_threshold: "1.5" }
      }

      assert_response :unprocessable_entity
      assert_match(/between 0 and 1/, flash[:alert])
      assert_in_delta before, @user.family.reload.categorization_confidence_threshold, 0.001
    end
  end

  test "rejects a non-numeric categorization shadow rate" do
    with_self_hosting do
      enable_preview_features!

      patch settings_hosting_url, params: { family: { categorization_shadow_rate: "lots" } }

      assert_response :unprocessable_entity
      assert_in_delta 0.0, @user.family.reload.categorization_shadow_rate, 0.001
    end
  end

  test "ignores categorization tuning from a user without preview features" do
    with_self_hosting do
      family = users(:family_admin).family
      assert_not family.preview_features_enabled?

      patch settings_hosting_url, params: { family: { categorization_shadow_rate: "0.5" } }

      assert_in_delta 0.0, family.reload.categorization_shadow_rate, 0.001
    end
  end

  test "can update jev api key when self hosting is enabled" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { jev_api_key: "fake-jev-key-for-tests" } }

      assert_equal "fake-jev-key-for-tests", Setting.jev_api_key
    end
  end

  test "ignores redacted jev api key placeholder" do
    with_self_hosting do
      Setting.jev_api_key = "previous-key"

      patch settings_hosting_url, params: { setting: { jev_api_key: "********" } }

      assert_equal "previous-key", Setting.jev_api_key
    end
  end

  test "can clear jev api key by submitting a blank value" do
    with_self_hosting do
      Setting.jev_api_key = "previous-key"

      patch settings_hosting_url, params: { setting: { jev_api_key: "" } }

      assert_nil Setting.jev_api_key
    end
  end

  test "the jev panel warns when JEV_ENDPOINT is set to an endpoint RubyLLM can't reach" do
    with_self_hosting do
      users(:family_admin).update!(preferences: (users(:family_admin).preferences || {}).merge("preview_features_enabled" => true))
      with_env_overrides("CATEGORIZATION_PROVIDER" => "jev", "JEV_API_KEY" => "env-jev-key",
                         "JEV_ENDPOINT" => "https://gw.example.com/v1/jev") do
        get settings_hosting_url

        assert_response :success
        assert_select "p.text-warning", /not supported and is ignored/
      end
    end
  end

  test "can update jev endpoint and model" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { jev_endpoint: "https://api.typesafe.ai/v1/systemone", jev_model: "jev-latest" } }

      assert_equal "https://api.typesafe.ai/v1/systemone", Setting.jev_endpoint
      assert_equal "jev-latest", Setting.jev_model
    end
  end

  # A gateway endpoint can carry its key in the userinfo or the query string,
  # and `show` has no admin gate: any member who turns on preview features sees
  # the categorization panel once the family's provider is Jev. The Jev
  # connection is an instance setting, so a member gets no field for it, and
  # whoever manages it sees the endpoint without its credentials.
  test "the jev panel shows a member neither the endpoint field nor its credentials" do
    with_self_hosting do
      Setting.jev_endpoint = "https://gw-user:gw-secret@gw.example.com/v1/systemone?api_key=qk-secret" # pipelock:ignore Credential in URL
      member = users(:family_member)
      Setting.categorization_provider = "jev"
      member.update!(preferences: (member.preferences || {}).merge("preview_features_enabled" => true))
      sign_in member

      get settings_hosting_url

      assert_response :success
      assert_select "input[name='setting[jev_endpoint]']", 0
      assert_no_match(/gw-secret|qk-secret|gw-user/, response.body)
    end
  end

  test "the jev panel shows the instance settings manager the endpoint without its credentials" do
    with_self_hosting do
      Setting.jev_endpoint = "https://gw-user:gw-secret@gw.example.com/v1/systemone?api_key=qk-secret" # pipelock:ignore Credential in URL
      admin = users(:family_admin)
      Setting.categorization_provider = "jev"
      admin.update!(preferences: (admin.preferences || {}).merge("preview_features_enabled" => true))

      get settings_hosting_url

      assert_response :success
      assert_select "input[name='setting[jev_endpoint]'][value='https://gw.example.com/v1/systemone']", 1
      assert_no_match(/gw-secret|qk-secret|gw-user/, response.body)
    end
  end

  # The field auto-submits on blur, so the redacted value it now shows comes
  # straight back. Saving it would silently strip the operator's credentials.
  test "submitting the redacted jev endpoint back keeps the stored one" do
    with_self_hosting do
      stored = "https://gw-user:gw-secret@gw.example.com/v1/systemone?api_key=qk-secret" # pipelock:ignore Credential in URL
      Setting.jev_endpoint = stored

      patch settings_hosting_url, params: { setting: { jev_endpoint: "https://gw.example.com/v1/systemone" } }

      assert_equal stored, Setting.jev_endpoint
    end
  end

  # Only the echoed redacted value is held back: a different endpoint still
  # replaces a stored one that carries credentials.
  test "submitting a different jev endpoint replaces a stored one with credentials" do
    with_self_hosting do
      Setting.jev_endpoint = "https://gw-user:gw-secret@gw.example.com/v1/systemone?api_key=qk-secret" # pipelock:ignore Credential in URL

      patch settings_hosting_url, params: { setting: { jev_endpoint: "https://other.example.com/v1/systemone" } }

      assert_equal "https://other.example.com/v1/systemone", Setting.jev_endpoint
    end
  end

  test "rejects non-URL jev endpoint" do
    with_self_hosting do
      Setting.jev_endpoint = nil

      patch settings_hosting_url, params: { setting: { jev_endpoint: "not-a-url" } }

      assert_response :unprocessable_entity
      assert_match(/Jev Endpoint must be an http/, flash[:alert])
      assert_nil Setting.jev_endpoint
    end
  end

  # Section 7: https for cloud endpoints, http for a server on a private network.
  test "accepts an http jev endpoint on a private network" do
    with_self_hosting do
      Setting.jev_endpoint = nil

      patch settings_hosting_url, params: { setting: { jev_endpoint: "http://jev:8080/v1/systemone" } }

      assert_equal "http://jev:8080/v1/systemone", Setting.jev_endpoint
    end
  end

  # Sure's Jev transport speaks TypeSafe's dialect and OpenRouter's decisions dialect; other paths are refused.
  test "rejects a neither-dialect jev endpoint, accepts the decisions one" do
    with_self_hosting do
      Setting.jev_endpoint = nil

      patch settings_hosting_url, params: { setting: { jev_endpoint: "https://gw.example.com/v1/jev" } }

      assert_response :unprocessable_entity
      assert_match(%r{/v1/systemone}, flash[:alert])
      assert_nil Setting.jev_endpoint

      patch settings_hosting_url, params: { setting: { jev_endpoint: "https://openrouter.ai/api/alpha/decisions" } }

      assert_equal "https://openrouter.ai/api/alpha/decisions", Setting.jev_endpoint
    end
  end

  test "clears jev endpoint when blank value submitted" do
    with_self_hosting do
      Setting.jev_endpoint = "https://api.typesafe.ai/v1/systemone"

      patch settings_hosting_url, params: { setting: { jev_endpoint: "" } }

      assert_nil Setting.jev_endpoint
    end
  end

  test "can update llm_provider to anthropic" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { llm_provider: "anthropic" } }

      assert_equal "anthropic", Setting.llm_provider
    end
  end

  test "max items per batch field is shown for every LLM provider" do
    with_self_hosting do
      get settings_hosting_url

      assert_select "input[name=?]", "setting[llm_max_items_per_call]", count: 1
      assert_select "[data-provider=openai] input[name=?]", "setting[llm_max_items_per_call]", count: 0
    end
  end

  test "falls back to openai when stored llm_provider is invalid" do
    with_self_hosting do
      Setting.llm_provider = "bogus"
      Provider::Openai.stubs(:configured?).returns(false)

      get settings_hosting_url

      assert_response :success
      assert_select "select[name=?] option[selected][value=?]", "setting[llm_provider]", "openai"
      assert_no_match(/translation missing/i, @response.body)
    end
  ensure
    Setting.llm_provider = nil
  end

  test "rejects unknown llm_provider values" do
    with_self_hosting do
      Setting.llm_provider = "openai"

      patch settings_hosting_url, params: { setting: { llm_provider: "bogus" } }

      assert_equal "openai", Setting.llm_provider
    end
  end

  test "can update openai uri base and model together when self hosting is enabled" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { openai_uri_base: "https://api.example.com/v1", openai_model: "gpt-4" } }

      assert_equal "https://api.example.com/v1", Setting.openai_uri_base
      assert_equal "gpt-4", Setting.openai_model
    end
  end

  test "cannot update openai uri base without model when self hosting is enabled" do
    with_self_hosting do
      Setting.openai_model = ""

      patch settings_hosting_url, params: { setting: { openai_uri_base: "https://api.example.com/v1" } }

      assert_response :unprocessable_entity
      assert_match(/OpenAI model is required/, flash[:alert])
      assert Setting.openai_uri_base.blank?, "Expected openai_uri_base to remain blank after failed validation"
    end
  end

  # Regression: issue #1824. The OpenAI form auto-submits on blur, so entering
  # the URI base before the model fires a partial submit that fails validation.
  # The re-rendered form must show the user's submitted URI base — not the
  # still-blank saved value — so they can finish typing the model.
  test "preserves submitted openai uri base in form when validation fails" do
    with_self_hosting do
      Setting.openai_uri_base = nil
      Setting.openai_model = ""

      patch settings_hosting_url, params: { setting: { openai_uri_base: "https://api.example.com/v1" } }

      assert_response :unprocessable_entity
      assert_select "input[name=?]", "setting[openai_uri_base]" do |inputs|
        assert_equal "https://api.example.com/v1", inputs.first["value"]
      end
    end
  ensure
    Setting.openai_uri_base = nil
    Setting.openai_model = nil
  end

  test "suggests models from the custom openai endpoint" do
    with_self_hosting do
      Setting.openai_uri_base = "https://openrouter.ai/api/v1"
      Setting.openai_model = "google/gemini-2.5-flash"
      stub_request(:get, "https://openrouter.ai/api/v1/models/user")
        .to_return(status: 200, body: { data: [ { id: "google/gemini-2.5-flash" }, { id: "anthropic/claude-sonnet-4.5" } ] }.to_json)

      get settings_hosting_url

      assert_response :success
      assert_select "input[name='setting[openai_model]'][list='openai-model-options']"
      assert_select "datalist#openai-model-options option", count: 2
      assert_select "datalist#openai-model-options option[value='anthropic/claude-sonnet-4.5']"
    end
  ensure
    Setting.openai_uri_base = nil
    Setting.openai_model = nil
  end

  test "openai model stays free text when the endpoint cannot list models" do
    with_self_hosting do
      Setting.openai_uri_base = "https://llm.example.com/v1"
      Setting.openai_model = "my-model"
      stub_request(:get, "https://llm.example.com/v1/models").to_return(status: 401)

      get settings_hosting_url

      assert_response :success
      assert_select "input[name='setting[openai_model]']:not([list])"
      assert_select "datalist#openai-model-options", count: 0
      assert_select "[data-testid='openai-model-discovery-hint']",
                    text: I18n.t("settings.hostings.openai_settings.model_discovery_error.http_status", status: "401")
    end
  ensure
    Setting.openai_uri_base = nil
    Setting.openai_model = nil
  end

  test "settings page survives a stored openai base url without a host" do
    with_self_hosting do
      Setting.openai_uri_base = "http:/foo"
      Setting.openai_model = "my-model"

      get settings_hosting_url

      assert_response :success
      assert_select "[data-testid='openai-model-discovery-hint']",
                    text: I18n.t("settings.hostings.openai_settings.model_discovery_error.invalid_url")
    end
  ensure
    Setting.openai_uri_base = nil
    Setting.openai_model = nil
  end

  # Cloudflare Workers AI's OpenAI-compatible base has no GET /models: it
  # answers 405. The model field must stay plain free text with a hint.
  CLOUDFLARE_AI_BASE = "https://api.cloudflare.com/client/v4/accounts/0123456789abcdef/ai/v1".freeze

  def stub_cloudflare_models_405
    stub_request(:get, "#{CLOUDFLARE_AI_BASE}/models").to_return(
      status: 405,
      headers: { "Content-Type" => "application/json" },
      body: { result: nil, success: false, errors: [ { code: 7001, message: "GET not supported for requested URI." } ], messages: [] }.to_json
    )
  end

  def assert_free_text_model_field_with_405_hint
    assert_select "input[type='text'][name='setting[openai_model]']:not([list]):not([disabled])"
    assert_select "datalist#openai-model-options", count: 0
    assert_select "[data-testid='openai-model-discovery-hint']",
                  text: "This endpoint doesn't list its models (HTTP 405). Type the model id; it will still work."
  end

  test "cloudflare base url without a token: rejected save keeps free text and shows the hint" do
    with_self_hosting do
      with_env_overrides("OPENAI_URI_BASE" => nil, "OPENAI_ACCESS_TOKEN" => nil, "OPENAI_MODEL" => nil) do
        Setting.openai_access_token = nil
        Setting.openai_uri_base = nil
        Setting.openai_model = nil
        request = stub_cloudflare_models_405

        patch settings_hosting_url, params: { setting: { openai_access_token: "", openai_uri_base: CLOUDFLARE_AI_BASE, openai_model: "" } }

        assert_response :unprocessable_entity
        assert_requested request
        assert_free_text_model_field_with_405_hint
      end
    end
  ensure
    Setting.openai_uri_base = nil
    Setting.openai_model = nil
  end

  test "cloudflare base url saved with a model: settings page keeps free text and shows the hint" do
    with_self_hosting do
      with_env_overrides("OPENAI_URI_BASE" => nil, "OPENAI_ACCESS_TOKEN" => nil, "OPENAI_MODEL" => nil) do
        Setting.openai_uri_base = CLOUDFLARE_AI_BASE
        Setting.openai_model = "@cf/meta/llama-3.1-8b-instruct"
        stub_cloudflare_models_405

        get settings_hosting_url

        assert_response :success
        assert_free_text_model_field_with_405_hint
        assert_select "input[name='setting[openai_model]'][value='@cf/meta/llama-3.1-8b-instruct']"
      end
    end
  ensure
    Setting.openai_uri_base = nil
    Setting.openai_model = nil
  end

  test "does not call a models endpoint without a custom openai base url" do
    with_self_hosting do
      with_env_overrides("OPENAI_URI_BASE" => nil) do
        Setting.openai_uri_base = nil

        get settings_hosting_url

        assert_response :success
        assert_not_requested :get, %r{/models(/user)?\z}
      end
    end
  end

  test "rejected openai update suggests models from the submitted base url" do
    with_self_hosting do
      Setting.openai_uri_base = nil
      Setting.openai_model = ""
      stub_request(:get, "https://api.example.com/v1/models")
        .to_return(status: 200, body: { data: [ { id: "llama3.1:8b" } ] }.to_json)

      patch settings_hosting_url, params: { setting: { openai_uri_base: "https://api.example.com/v1" } }

      assert_response :unprocessable_entity
      assert_select "datalist#openai-model-options option[value='llama3.1:8b']"
    end
  ensure
    Setting.openai_uri_base = nil
    Setting.openai_model = nil
  end

  # PR #1862 review (jjmata): symmetric coverage for the model field. When the
  # user changes the URI base and clears the model in the same auto-submit, the
  # cross-field validation fails — the re-rendered model input must reflect the
  # user's submitted (cleared) value, not silently revert to the saved model.
  test "preserves submitted openai model in form when validation fails" do
    with_self_hosting do
      Setting.openai_uri_base = "https://saved.example.com/v1"
      Setting.openai_model = "saved-model"

      patch settings_hosting_url, params: { setting: {
        openai_uri_base: "https://new.example.com/v1",
        openai_model: ""
      } }

      assert_response :unprocessable_entity
      assert_select "input[name=?]", "setting[openai_uri_base]" do |inputs|
        assert_equal "https://new.example.com/v1", inputs.first["value"]
      end
      assert_select "input[name=?]", "setting[openai_model]" do |inputs|
        assert_not_equal "saved-model", inputs.first["value"].to_s,
          "model field must reflect the submitted (cleared) value, not the saved model"
      end
    end
  ensure
    Setting.openai_uri_base = nil
    Setting.openai_model = nil
  end

  test "can update openai model alone when self hosting is enabled" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { openai_model: "gpt-4" } }

      assert_equal "gpt-4", Setting.openai_model
    end
  end

  test "cannot clear openai model when custom uri base is set" do
    with_self_hosting do
      Setting.openai_uri_base = "https://api.example.com/v1"
      Setting.openai_model = "gpt-4"

      patch settings_hosting_url, params: { setting: { openai_model: "" } }

      assert_response :unprocessable_entity
      assert_match(/OpenAI model is required/, flash[:alert])
      assert_equal "gpt-4", Setting.openai_model
    end
  end

  test "can clear data cache when self hosting is enabled" do
    account = accounts(:investment)
    holding = account.holdings.first
    exchange_rate = exchange_rates(:one)
    security_price = holding.security.prices.first
    account_balance = account.balances.create!(date: Date.current, balance: 1000, currency: "USD")
    Family::MarketDataRefresher.any_instance.expects(:refresh)

    with_self_hosting do
      perform_enqueued_jobs(only: DataCacheClearJob) do
        delete clear_cache_settings_hosting_url
      end
    end

    assert_redirected_to settings_hosting_url
    assert_equal I18n.t("settings.hostings.clear_cache.cache_cleared"), flash[:notice]

    # Market data is shared with other families, so it is refreshed rather than deleted
    assert ExchangeRate.exists?(exchange_rate.id)
    assert Security::Price.exists?(security_price.id)
    assert_not Holding.exists?(holding.id)
    assert_not Balance.exists?(account_balance.id)
  end

  test "super admin can reset market data for the whole instance" do
    sign_in users(:sure_support_staff)
    MarketDataResetJob.stubs(:guard_key).returns("market_data_reset_job:test:#{SecureRandom.hex(8)}")

    with_self_hosting do
      assert_enqueued_with(job: MarketDataResetJob) do
        delete reset_market_data_settings_hosting_url
      end
    end

    assert_redirected_to settings_hosting_url
    assert_equal I18n.t("settings.hostings.reset_market_data.market_data_reset"), flash[:notice]
  ensure
    Sidekiq.redis { |conn| conn.call("DEL", MarketDataResetJob.guard_key) }
  end

  test "a second market data reset is not queued while one is pending" do
    sign_in users(:sure_support_staff)
    MarketDataResetJob.stubs(:enqueue_once).returns(:already_queued)

    with_self_hosting do
      delete reset_market_data_settings_hosting_url
    end

    assert_redirected_to settings_hosting_url
    assert_equal I18n.t("settings.hostings.reset_market_data.market_data_reset_already_queued"), flash[:notice]
  end

  test "a market data reset that cannot be queued says so" do
    sign_in users(:sure_support_staff)
    MarketDataResetJob.stubs(:enqueue_once).returns(:failed)

    with_self_hosting do
      delete reset_market_data_settings_hosting_url
    end

    assert_redirected_to settings_hosting_url
    assert_equal I18n.t("settings.hostings.reset_market_data.market_data_reset_failed"), flash[:alert]
  end

  test "family admin cannot reset market data for the whole instance" do
    users(:family_admin).update!(role: :admin)

    with_self_hosting do
      assert_no_enqueued_jobs only: MarketDataResetJob do
        delete reset_market_data_settings_hosting_url
      end
    end

    assert_redirected_to settings_hosting_url
    assert_equal I18n.t("settings.hostings.not_authorized"), flash[:alert]
  end

  test "only super admins see the market data reset" do
    users(:family_admin).update!(role: :admin)

    with_self_hosting do
      get settings_hosting_url
      assert_response :success
      assert_select "form[action='#{reset_market_data_settings_hosting_path}']", count: 0
      assert_select "form[action='#{clear_cache_settings_hosting_path}']", count: 1

      sign_in users(:sure_support_staff)
      get settings_hosting_url
      assert_response :success
      assert_select "form[action='#{reset_market_data_settings_hosting_path}']", count: 1
    end
  end

  test "can update assistant type to external" do
    with_self_hosting do
      assert_equal "builtin", users(:family_admin).family.assistant_type

      patch settings_hosting_url, params: { family: { assistant_type: "external" } }

      assert_redirected_to settings_hosting_url
      assert_equal "external", users(:family_admin).family.reload.assistant_type
    end
  end

  test "ignores invalid assistant type values" do
    with_self_hosting do
      patch settings_hosting_url, params: { family: { assistant_type: "hacked" } }

      assert_redirected_to settings_hosting_url
      assert_equal "builtin", users(:family_admin).family.reload.assistant_type
    end
  end

  test "ignores assistant type update when ASSISTANT_TYPE env is set" do
    with_self_hosting do
      with_env_overrides("ASSISTANT_TYPE" => "external") do
        patch settings_hosting_url, params: { family: { assistant_type: "external" } }

        assert_redirected_to settings_hosting_url
        # DB value should NOT change when env override is active
        assert_equal "builtin", users(:family_admin).family.reload.assistant_type
      end
    end
  end

  test "can turn the in-app assistant off" do
    with_self_hosting do
      patch settings_hosting_url, params: { family: { assistant_type: "mcp_only" } }

      assert_redirected_to settings_hosting_url
      assert_equal "mcp_only", users(:family_admin).family.reload.assistant_type

      get settings_hosting_url
      assert_response :success
      assert_select "select[name='family[assistant_type]'] option[value='mcp_only'][selected]"
    end
  end

  test "can update external assistant settings" do
    with_self_hosting do
      Assistant::External::ModelCatalog.any_instance.stubs(:models).returns([
        { id: "openclaw/finance-bot", label: "finance-bot (openclaw/finance-bot)" }
      ])
      patch settings_hosting_url, params: { setting: {
        external_assistant_url: "https://agent.example.com/v1/chat/completions",
        external_assistant_token: "my-secret-token",
        external_assistant_model: "openclaw/finance-bot"
      } }

      assert_redirected_to settings_hosting_url
      assert_equal "https://agent.example.com/v1/chat/completions", Setting.external_assistant_url
      assert_equal "my-secret-token", Setting.external_assistant_token
      assert_equal "openclaw/finance-bot", Setting.external_assistant_model
    end
  ensure
    Setting.external_assistant_url = nil
    Setting.external_assistant_token = nil
    Setting.external_assistant_model = nil
  end

  test "external assistant panel is hidden for builtin and shown for external" do
    with_self_hosting do
      get settings_hosting_url
      assert_response :success
      assert_select "[data-testid='external-assistant-info']", count: 0

      users(:family_admin).family.update!(assistant_type: "external")
      Assistant::External::ModelCatalog.any_instance.stubs(:models).returns([])

      get settings_hosting_url
      assert_response :success
      assert_select "[data-testid='external-assistant-info']", count: 1
    end
  end

  test "external agent dropdown uses discovered model ids" do
    with_self_hosting do
      users(:family_admin).family.update!(assistant_type: "external")
      Setting.external_assistant_url = "https://agent.example.com/v1/chat/completions"
      Setting.external_assistant_token = "secret"
      Setting.external_assistant_model = "openclaw/research"
      Assistant::External::ModelCatalog.any_instance.stubs(:models).returns([
        { id: "openclaw/main", label: "main (openclaw/main)" },
        { id: "openclaw/research", label: "research (openclaw/research)" }
      ])

      get settings_hosting_url

      assert_response :success
      assert_select "select[name='setting[external_assistant_model]'][aria-required='true']" do
        assert_select "option[value='']", count: 0
        assert_select "option[value='openclaw/main']", text: /main/
        assert_select "option[selected][value='openclaw/research']", text: /research/
      end
    end
  ensure
    Setting.external_assistant_url = nil
    Setting.external_assistant_token = nil
    Setting.external_assistant_model = nil
  end

  test "rejects an external agent not returned by discovery" do
    with_self_hosting do
      Setting.external_assistant_url = "https://agent.example.com/v1/chat/completions"
      Setting.external_assistant_token = "secret"
      Assistant::External::ModelCatalog.any_instance.stubs(:models).returns([
        { id: "openclaw/main", label: "main (openclaw/main)" }
      ])

      patch settings_hosting_url, params: { setting: { external_assistant_model: "openclaw/missing" } }

      assert_response :unprocessable_entity
      assert_nil Setting.external_assistant_model
      assert_equal "Select an agent returned by the configured endpoint.", flash[:alert]
    end
  end

  test "validation error page keeps the discovered agent options" do
    with_self_hosting do
      with_env_overrides("EXTERNAL_ASSISTANT_URL" => nil, "EXTERNAL_ASSISTANT_TOKEN" => nil, "EXTERNAL_ASSISTANT_MODEL" => nil) do
        users(:family_admin).family.update!(assistant_type: "external")
        Setting.external_assistant_url = "https://agent.example.com/v1/chat/completions"
        Setting.external_assistant_token = "secret"
        Setting.external_assistant_model = "openclaw/main"
        Assistant::External::ModelCatalog.any_instance.stubs(:models).returns([
          { id: "openclaw/main", label: "main (openclaw/main)" },
          { id: "openclaw/research", label: "research (openclaw/research)" }
        ])

        patch settings_hosting_url, params: { setting: { external_assistant_model: "openclaw/missing" } }

        assert_response :unprocessable_entity
        assert_select "select[name='setting[external_assistant_model]']:not([disabled])" do
          assert_select "option[selected][value='openclaw/main']"
          assert_select "option[value='openclaw/research']"
        end
      end
    end
  ensure
    Setting.external_assistant_url = nil
    Setting.external_assistant_token = nil
    Setting.external_assistant_model = nil
  end

  test "rejected external assistant changes leave stored settings untouched" do
    with_self_hosting do
      with_env_overrides("EXTERNAL_ASSISTANT_URL" => nil, "EXTERNAL_ASSISTANT_TOKEN" => nil, "EXTERNAL_ASSISTANT_MODEL" => nil) do
        Setting.external_assistant_url = "https://old.example.com/v1/chat/completions"
        Setting.external_assistant_token = "old-secret"
        Setting.external_assistant_model = "openclaw/main"
        Assistant::External::ModelCatalog.any_instance.stubs(:models)
          .raises(Assistant::External::ModelCatalog::Error, "Agent discovery returned HTTP 401.")

        patch settings_hosting_url, params: { setting: {
          external_assistant_url: "https://new.example.com/v1/chat/completions",
          external_assistant_token: "new-secret",
          external_assistant_model: "openclaw/main"
        } }

        assert_response :unprocessable_entity
        assert_equal "https://old.example.com/v1/chat/completions", Setting.external_assistant_url
        assert_equal "old-secret", Setting.external_assistant_token
        assert_equal "openclaw/main", Setting.external_assistant_model
      end
    end
  ensure
    Setting.external_assistant_url = nil
    Setting.external_assistant_token = nil
    Setting.external_assistant_model = nil
  end

  test "changing the endpoint clears an agent the new endpoint does not offer" do
    with_self_hosting do
      with_env_overrides("EXTERNAL_ASSISTANT_URL" => nil, "EXTERNAL_ASSISTANT_TOKEN" => nil, "EXTERNAL_ASSISTANT_MODEL" => nil) do
        Setting.external_assistant_url = "https://old.example.com/v1/chat/completions"
        Setting.external_assistant_token = "secret"
        Setting.external_assistant_model = "openclaw/research"
        Setting.external_assistant_agent_id = "research"
        Assistant::External::ModelCatalog.any_instance.stubs(:models).returns([
          { id: "openclaw/main", label: "main (openclaw/main)" }
        ])

        patch settings_hosting_url, params: { setting: {
          external_assistant_url: "https://new.example.com/v1/chat/completions",
          external_assistant_token: "********",
          external_assistant_model: "openclaw/research"
        } }

        assert_redirected_to settings_hosting_url
        assert_equal I18n.t("settings.hostings.assistant_settings.external_agent_reselect"), flash[:alert]
        assert_equal "https://new.example.com/v1/chat/completions", Setting.external_assistant_url
        assert_equal "secret", Setting.external_assistant_token
        assert_nil Setting.external_assistant_model
        assert_nil Setting.external_assistant_agent_id
      end
    end
  ensure
    Setting.external_assistant_url = nil
    Setting.external_assistant_token = nil
    Setting.external_assistant_model = nil
    Setting.external_assistant_agent_id = nil
  end

  test "settings page shows a discovery error instead of failing on TLS errors" do
    with_self_hosting do
      with_env_overrides("EXTERNAL_ASSISTANT_URL" => nil, "EXTERNAL_ASSISTANT_TOKEN" => nil, "EXTERNAL_ASSISTANT_MODEL" => nil) do
        users(:family_admin).family.update!(assistant_type: "external")
        Setting.external_assistant_url = "https://agent.example.com/v1/chat/completions"
        Setting.external_assistant_token = "secret"
        stub_request(:get, "https://agent.example.com/v1/models").to_raise(OpenSSL::SSL::SSLError)

        get settings_hosting_url

        assert_response :success
        assert_select "p.text-destructive", text: /Could not load agents/
      end
    end
  ensure
    Setting.external_assistant_url = nil
    Setting.external_assistant_token = nil
  end

  test "does not overwrite token with masked placeholder" do
    with_self_hosting do
      Setting.external_assistant_token = "real-secret"

      patch settings_hosting_url, params: { setting: { external_assistant_token: "********" } }

      assert_equal "real-secret", Setting.external_assistant_token
    end
  ensure
    Setting.external_assistant_token = nil
  end

  # Regression: issue #2465 symptom for the external assistant token.
  test "can clear external assistant token by submitting a blank value" do
    with_self_hosting do
      Setting.external_assistant_token = "real-secret"

      patch settings_hosting_url, params: { setting: { external_assistant_token: "" } }

      assert_nil Setting.external_assistant_token
    end
  ensure
    Setting.external_assistant_token = nil
  end

  test "disconnect external assistant clears settings and resets type" do
    with_self_hosting do
      with_env_overrides("EXTERNAL_ASSISTANT_URL" => nil, "EXTERNAL_ASSISTANT_TOKEN" => nil) do
        Setting.external_assistant_url = "https://agent.example.com/v1/chat"
        Setting.external_assistant_token = "token"
        Setting.external_assistant_agent_id = "finance-bot"
        users(:family_admin).family.update!(assistant_type: "external")

        delete disconnect_external_assistant_settings_hosting_url

        assert_redirected_to settings_hosting_url
        # Force cache refresh so configured? reads fresh DB state after
        # the disconnect action cleared the settings within its own request.
        Setting.clear_cache
        assert_not Assistant::External.configured?
        assert_equal "builtin", users(:family_admin).family.reload.assistant_type
      end
    end
  ensure
    Setting.external_assistant_url = nil
    Setting.external_assistant_token = nil
    Setting.external_assistant_model = nil
  end

  test "disconnect external assistant requires admin" do
    with_self_hosting do
      sign_in users(:family_member)
      delete disconnect_external_assistant_settings_hosting_url

      assert_redirected_to settings_hosting_url
      assert_equal I18n.t("settings.hostings.not_authorized"), flash[:alert]
    end
  end

  test "accepts valid llm budget overrides and blanks clear them" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: {
        llm_context_window: "4096",
        llm_max_response_tokens: "1024",
        llm_max_items_per_call: "40",
        openai_request_timeout: "180",
        ai_response_timeout: "240",
        ai_health_probe_timeout: "30"
      } }

      assert_redirected_to settings_hosting_url
      assert_equal 4096, Setting.llm_context_window
      assert_equal 1024, Setting.llm_max_response_tokens
      assert_equal 40, Setting.llm_max_items_per_call
      assert_equal 180, Setting.openai_request_timeout
      assert_equal 240, Setting.ai_response_timeout
      assert_equal 30, Setting.ai_health_probe_timeout

      patch settings_hosting_url, params: { setting: {
        llm_context_window: "",
        llm_max_response_tokens: "",
        llm_max_items_per_call: "",
        openai_request_timeout: "",
        ai_response_timeout: "",
        ai_health_probe_timeout: ""
      } }

      assert_nil Setting.llm_context_window
      assert_nil Setting.llm_max_response_tokens
      assert_nil Setting.llm_max_items_per_call
      assert_nil Setting.openai_request_timeout
      assert_nil Setting.ai_response_timeout
      assert_nil Setting.ai_health_probe_timeout
    end
  ensure
    Setting.llm_context_window = nil
    Setting.llm_max_response_tokens = nil
    Setting.llm_max_items_per_call = nil
    Setting.openai_request_timeout = nil
    Setting.ai_response_timeout = nil
    Setting.ai_health_probe_timeout = nil
  end

  test "saves how long cached pages are kept, and a blank goes back to the default" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { page_cache_days: "30" } }

      assert_redirected_to settings_hosting_url
      assert_equal 30, Setting.page_cache_days
      assert_equal 30.days, Setting.page_cache_ttl

      patch settings_hosting_url, params: { setting: { page_cache_days: "" } }

      assert_nil Setting.page_cache_days
      assert_equal Setting::PAGE_CACHE_DAYS_DEFAULT.days, Setting.page_cache_ttl
    end
  end

  test "saves the page cache's size limit and rebuild cooldown" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { page_cache_max_mb: "250", page_cache_cooldown_minutes: "0" } }

      assert_redirected_to settings_hosting_url
      assert_equal 250.megabytes, PageCache.max_bytes
      assert_equal 0.minutes, Setting.page_cache_cooldown

      patch settings_hosting_url, params: { setting: { page_cache_max_mb: "", page_cache_cooldown_minutes: "" } }

      assert_equal Setting::PAGE_CACHE_MAX_MB_DEFAULT.megabytes, PageCache.max_bytes
      assert_equal Setting::PAGE_CACHE_COOLDOWN_MINUTES_DEFAULT.minutes, Setting.page_cache_cooldown
    end
  end

  test "an environment value the cache ignores doesn't lock its setting" do
    with_self_hosting do
      with_env_overrides("PAGE_CACHE_MAX_MB" => "0") do
        get settings_hosting_url
        assert_select "input[name='setting[page_cache_max_mb]'][disabled]", count: 0

        patch settings_hosting_url, params: { setting: { page_cache_max_mb: "250" } }
        assert_equal 250, Setting.page_cache_max_mb
      end
    end
  end

  test "a valid environment value locks its setting" do
    with_self_hosting do
      with_env_overrides("PAGE_CACHE_MAX_MB" => "300") do
        get settings_hosting_url
        assert_select "input[name='setting[page_cache_max_mb]'][disabled]"

        patch settings_hosting_url, params: { setting: { page_cache_max_mb: "250" } }
        assert_not_equal 250, Setting.page_cache_max_mb
        assert_equal 300.megabytes, PageCache.max_bytes
      end
    end
  end

  test "rejects a cache size or cooldown out of range" do
    with_self_hosting do
      { page_cache_max_mb: %w[0 100001], page_cache_cooldown_minutes: %w[-1 10081] }.each do |key, values|
        values.each do |value|
          patch settings_hosting_url, params: { setting: { key => value } }

          assert_response :unprocessable_entity
          assert_nil Setting.public_send(key)
        end
      end
    end
  end

  test "rejects a cache length outside 1 to 365 days" do
    with_self_hosting do
      %w[0 366 soon].each do |value|
        patch settings_hosting_url, params: { setting: { page_cache_days: value } }

        assert_response :unprocessable_entity
        assert_equal I18n.t("settings.hostings.update.invalid_page_cache_days", minimum: 1, maximum: 365), flash[:alert]
        assert_nil Setting.page_cache_days
      end
    end
  end

  test "rejects llm budget below field minimum" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { llm_context_window: "0" } }

      assert_response :unprocessable_entity
      assert_equal "Context Window (Optional) must be a whole number ≥ 256.", flash[:alert]
      assert_nil Setting.llm_context_window

      patch settings_hosting_url, params: { setting: { llm_max_response_tokens: "-5" } }

      assert_response :unprocessable_entity
      assert_equal "Max Response Tokens (Optional) must be a whole number ≥ 64.", flash[:alert]
      assert_nil Setting.llm_max_response_tokens

      patch settings_hosting_url, params: { setting: { llm_max_items_per_call: "not-a-number" } }

      assert_response :unprocessable_entity
      assert_equal "Max Items Per Batch (Optional) must be a whole number ≥ 1.", flash[:alert]
      assert_nil Setting.llm_max_items_per_call

      patch settings_hosting_url, params: { setting: { openai_request_timeout: "0" } }

      assert_response :unprocessable_entity
      assert_match(/must be a whole number/, flash[:alert])
      assert_nil Setting.openai_request_timeout

      patch settings_hosting_url, params: { setting: { ai_health_probe_timeout: "0" } }

      assert_response :unprocessable_entity
      assert_match(/must be a whole number/, flash[:alert])
      assert_nil Setting.ai_health_probe_timeout
    end
  ensure
    Setting.llm_context_window = nil
    Setting.llm_max_response_tokens = nil
    Setting.llm_max_items_per_call = nil
    Setting.openai_request_timeout = nil
  end

  test "shows environment backed OpenAI request timeout when field is disabled" do
    with_self_hosting do
      Setting.openai_request_timeout = 180

      with_env_overrides("OPENAI_REQUEST_TIMEOUT" => "300") do
        get settings_hosting_url

        assert_response :success
        assert_select "input[name='setting[openai_request_timeout]'][value='300'][disabled='disabled']"
      end
    end
  ensure
    Setting.openai_request_timeout = nil
  end

  test "shows environment backed health check timeout when field is disabled" do
    with_self_hosting do
      Setting.ai_health_probe_timeout = 30

      with_env_overrides("AI_HEALTH_PROBE_TIMEOUT" => "45") do
        get settings_hosting_url

        assert_response :success
        assert_select "input[name='setting[ai_health_probe_timeout]'][value='45'][disabled='disabled']"
      end

      # A non-positive env value is ignored by the probes, so it must not lock the field either.
      with_env_overrides("AI_HEALTH_PROBE_TIMEOUT" => "0") do
        get settings_hosting_url

        assert_response :success
        assert_select "input[name='setting[ai_health_probe_timeout]'][value='30']:not([disabled])"
      end
    end
  ensure
    Setting.ai_health_probe_timeout = nil
  end

  ENV_LOCKED_AI_FIELDS = {
    "input[name='setting[openai_uri_base]']" => [ "OPENAI_URI_BASE", :openai_uri_base, "http://stored.example", "http://env.example/v1" ],
    "input[name='setting[openai_model]']" => [ "OPENAI_MODEL", :openai_model, "stored-model", "env-model" ],
    "input[name='setting[llm_context_window]']" => [ "LLM_CONTEXT_WINDOW", :llm_context_window, 4096, "8192" ],
    "input[name='setting[llm_max_response_tokens]']" => [ "LLM_MAX_RESPONSE_TOKENS", :llm_max_response_tokens, 256, "1024" ],
    "input[name='setting[ai_response_timeout]']" => [ "AI_RESPONSE_TIMEOUT", :ai_response_timeout, 120, "200" ],
    "input[name='setting[llm_max_items_per_call]']" => [ "LLM_MAX_ITEMS_PER_CALL", :llm_max_items_per_call, 10, "40" ],
    "input[name='setting[anthropic_base_url]']" => [ "ANTHROPIC_BASE_URL", :anthropic_base_url, "https://stored.example", "https://env.example" ],
    "input[name='setting[anthropic_model]']" => [ "ANTHROPIC_MODEL", :anthropic_model, "stored-claude", "env-claude" ]
  }.freeze

  test "env-locked AI fields show the environment value, not the stored setting" do
    with_self_hosting do
      ENV_LOCKED_AI_FIELDS.each_value { |_env, key, stored, _value| Setting.public_send("#{key}=", stored) }
      Setting.openai_json_mode = "none"

      env = ENV_LOCKED_AI_FIELDS.values.to_h { |name, _key, _stored, value| [ name, value ] }
      with_env_overrides(env.merge("LLM_JSON_MODE" => "strict")) do
        get settings_hosting_url
      end

      assert_response :success
      ENV_LOCKED_AI_FIELDS.each do |selector, (_env, _key, stored, value)|
        assert_select "#{selector}[disabled='disabled'][value='#{value}']", 1, "#{selector} should show #{value}"
        assert_select "#{selector}[value='#{stored}']", 0, "#{selector} should not show the stored #{stored}"
      end
      assert_select "select[name='setting[openai_json_mode]'][disabled='disabled'] option[selected][value='strict']"
      assert_select "select[name='setting[openai_json_mode]'] option[selected][value='none']", 0
    end
  ensure
    %i[openai_uri_base openai_model llm_context_window llm_max_response_tokens llm_max_items_per_call openai_json_mode].each { |key| Setting.public_send("#{key}=", nil) }
  end

  test "an env value the runtime ignores locks the field but shows the value in use" do
    with_self_hosting do
      Setting.llm_max_items_per_call = 10
      Setting.llm_max_response_tokens = 256
      Setting.llm_context_window = 4096
      Setting.ai_response_timeout = 120
      Setting.openai_json_mode = "none"

      with_env_overrides("LLM_MAX_ITEMS_PER_CALL" => "0", "LLM_MAX_RESPONSE_TOKENS" => "0", "LLM_CONTEXT_WINDOW" => "0",
                         "AI_RESPONSE_TIMEOUT" => "10", "LLM_JSON_MODE" => "bogus") do
        get settings_hosting_url
      end

      assert_response :success
      assert_select "input[name='setting[llm_max_items_per_call]'][disabled='disabled'][value='10']"
      assert_select "input[name='setting[llm_max_response_tokens]'][disabled='disabled'][value='256']"
      assert_select "input[name='setting[llm_context_window]'][disabled='disabled'][value='4096']"
      # Chat.response_timeout raises a positive env value below MIN_RESPONSE_TIMEOUT to that minimum.
      assert_select "input[name='setting[ai_response_timeout]'][disabled='disabled'][value='#{Chat::MIN_RESPONSE_TIMEOUT.to_i}']"
      assert_select "select[name='setting[openai_json_mode]'][disabled='disabled'] option[selected][value='none']"
    end
  ensure
    %i[llm_max_items_per_call llm_max_response_tokens llm_context_window openai_json_mode].each { |key| Setting.public_send("#{key}=", nil) }
  end

  test "without env values, or with blank ones, AI fields stay editable and show the stored setting" do
    with_self_hosting do
      ENV_LOCKED_AI_FIELDS.each_value { |_env, key, stored, _value| Setting.public_send("#{key}=", stored) }

      [ nil, "" ].each do |blank|
        env = ENV_LOCKED_AI_FIELDS.values.to_h { |name, *| [ name, blank ] }
        with_env_overrides(env.merge("LLM_JSON_MODE" => blank)) do
          get settings_hosting_url
        end

        assert_response :success
        ENV_LOCKED_AI_FIELDS.each do |selector, (_env, _key, stored, _value)|
          assert_select "#{selector}[value='#{stored}']:not([disabled])", 1, "#{selector} should show the stored #{stored} (env #{blank.inspect})"
        end
      end
    end
  ensure
    %i[openai_uri_base openai_model llm_context_window llm_max_response_tokens llm_max_items_per_call].each { |key| Setting.public_send("#{key}=", nil) }
  end

  test "can clear data only when admin" do
    with_self_hosting do
      sign_in users(:family_member)

      assert_no_enqueued_jobs do
        delete clear_cache_settings_hosting_url
      end

      assert_redirected_to settings_hosting_url
      assert_equal I18n.t("settings.hostings.not_authorized"), flash[:alert]
    end
  end

  # --- Securities provider toggle ---

  test "can update securities providers" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { securities_providers: [ "twelve_data", "yahoo_finance" ] } }

      assert_redirected_to settings_hosting_url
      assert_equal "twelve_data,yahoo_finance", Setting.securities_providers
    end
  ensure
    Setting.securities_providers = ""
  end

  test "filters out invalid provider names" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { securities_providers: [ "twelve_data", "fake_provider", "hacked" ] } }

      assert_redirected_to settings_hosting_url
      # Only valid providers are stored
      enabled = Setting.enabled_securities_providers
      assert_includes enabled, "twelve_data"
      refute_includes enabled, "fake_provider"
      refute_includes enabled, "hacked"
    end
  ensure
    Setting.securities_providers = ""
  end

  test "removing a provider marks linked securities offline" do
    with_self_hosting do
      security = Security.create!(ticker: "CSPX", exchange_operating_mic: "XLON", price_provider: "tiingo", offline: false)

      # First enable tiingo
      Setting.securities_providers = "twelve_data,tiingo"

      # Then remove tiingo
      patch settings_hosting_url, params: { setting: { securities_providers: [ "twelve_data" ] } }

      security.reload
      assert security.offline?, "Security should be marked offline when its provider is removed"
      assert_equal "provider_disabled", security.offline_reason
    end
  ensure
    Setting.securities_providers = ""
  end

  test "re-adding a provider brings securities back online" do
    with_self_hosting do
      security = Security.create!(
        ticker: "CSPX2", exchange_operating_mic: "XLON",
        price_provider: "tiingo", offline: true, offline_reason: "provider_disabled"
      )

      # Start without tiingo
      Setting.securities_providers = "twelve_data"

      # Re-add tiingo
      patch settings_hosting_url, params: { setting: { securities_providers: [ "twelve_data", "tiingo" ] } }

      security.reload
      refute security.offline?, "Security should come back online when its provider is re-added"
      assert_nil security.offline_reason
    end
  ensure
    Setting.securities_providers = ""
  end

  test "unchecking every securities provider does not re-enable twelve_data via the legacy fallback" do
    with_self_hosting do
      # Start from the out-of-the-box default (only twelve_data enabled)
      assert_equal [ "twelve_data" ], Setting.enabled_securities_providers

      patch settings_hosting_url, params: { setting: { securities_providers: [] } }

      assert_redirected_to settings_hosting_url
      assert_equal [], Setting.enabled_securities_providers
    end
  ensure
    # Explicitly restore the real default value rather than assigning nil —
    # rails-settings-cached's cache layer doesn't reliably invalidate on
    # delete within a single test process, so a later test can still read
    # back the just-deleted blank override instead of falling through to
    # the field's default.
    Setting.securities_providers = ""
    Setting.securities_provider = "twelve_data"
  end

  # --- T-Invest visibility (issue #3089) ---

  test "hides T-Invest settings when neither tinkoff_invest nor moex_public is enabled" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { securities_providers: [ "twelve_data" ] } }

      get settings_hosting_url

      assert_response :success
      # "T-Invest (T-Bank)" also appears as a checkbox label in the always-rendered
      # securities checklist, so assert on the settings block's own field instead.
      assert_select "input[name='setting[tinkoff_invest_api_key]']", false
    end
  ensure
    Setting.securities_providers = ""
  end

  test "shows T-Invest settings when tinkoff_invest is enabled, without the moex-only notice" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { securities_providers: [ "tinkoff_invest" ] } }

      get settings_hosting_url

      assert_response :success
      assert_select "input[name='setting[tinkoff_invest_api_key]']"
      assert_not_includes response.body, I18n.t("settings.hostings.tinkoff_invest_settings.moex_only_notice")
    end
  ensure
    Setting.securities_providers = ""
  end

  test "shows T-Invest settings with the moex-only notice when moex_public is enabled, even without tinkoff_invest" do
    with_self_hosting do
      patch settings_hosting_url, params: { setting: { securities_providers: [ "moex_public" ] } }

      notices = {
        en: "Not enabled for prices above — T-Invest is used to fetch brand logos for all your securities whenever a token is configured, independent of the checkbox above.",
        de: "Oben nicht für Kursdaten aktiviert – sobald ein Token eingerichtet ist, ruft T-Invest unabhängig vom obigen Kontrollkästchen Logos für alle deine Wertpapiere ab."
      }
      notices.each do |locale, notice|
        get settings_hosting_url(locale: locale)

        assert_response :success
        assert_select "input[name='setting[tinkoff_invest_api_key]']"
        assert_includes response.body, notice
        assert_equal notice, I18n.t("settings.hostings.tinkoff_invest_settings.moex_only_notice", locale: locale, fallback: false, raise: true)
      end
    end
  ensure
    Setting.securities_providers = ""
  end

  test "shows T-Invest settings when a token is already configured, even with neither checkbox enabled" do
    with_self_hosting do
      Setting.tinkoff_invest_api_key = "some-token"
      patch settings_hosting_url, params: { setting: { securities_providers: [ "twelve_data" ] } }

      get settings_hosting_url

      assert_response :success
      assert_select "input[name='setting[tinkoff_invest_api_key]']"
      assert_includes response.body, I18n.t("settings.hostings.tinkoff_invest_settings.moex_only_notice")
    end
  ensure
    Setting.securities_providers = ""
    Setting.tinkoff_invest_api_key = nil
  end

  # The cron job lives under one global key in the shared Redis, so these
  # tests stub Sidekiq::Cron instead: parallel workers creating and deleting
  # the real job made them fail at random.
  test "can update market data sync settings when self hosting is enabled" do
    with_self_hosting do
      Sidekiq::Cron::Job.expects(:create)
        .with(has_entries(name: MarketDataScheduler::JOB_NAME, class: "ImportMarketDataJob", cron: regexp_matches(/\A30 18 /)))
        .returns(OpenStruct.new(valid?: true))

      patch settings_hosting_url, params: { setting: { market_data_sync_enabled: "1", market_data_sync_time: "18:30" } }

      assert_redirected_to settings_hosting_url
      assert Setting.market_data_sync_enabled
      assert_equal "18:30", Setting.market_data_sync_time
    end
  end

  test "disabling market data sync removes its cron job" do
    with_self_hosting do
      Sidekiq::Cron::Job.expects(:create)
        .with(has_entries(name: MarketDataScheduler::JOB_NAME))
        .returns(OpenStruct.new(valid?: true))
      patch settings_hosting_url, params: { setting: { market_data_sync_enabled: "1" } }

      job = mock("cron job")
      job.expects(:destroy)
      Sidekiq::Cron::Job.expects(:find).with(MarketDataScheduler::JOB_NAME).returns(job)
      patch settings_hosting_url, params: { setting: { market_data_sync_enabled: "0" } }
    end
  end

  test "rejects an invalid market data sync time" do
    with_self_hosting do
      original_time = Setting.market_data_sync_time

      patch settings_hosting_url, params: { setting: { market_data_sync_time: "not-a-time" } }

      assert_redirected_to settings_hosting_path
      assert_equal original_time, Setting.market_data_sync_time
    end
  end

  test "still applies market_data_sync_enabled when market_data_sync_time in the same request is invalid" do
    with_self_hosting do
      Setting.market_data_sync_enabled = false
      Sidekiq::Cron::Job.stubs(:create).returns(OpenStruct.new(valid?: true))

      patch settings_hosting_url, params: { setting: { market_data_sync_enabled: "1", market_data_sync_time: "not-a-time" } }

      assert_redirected_to settings_hosting_path
      assert Setting.market_data_sync_enabled, "enabled flag from the same submission should not be dropped by the invalid time"
    end
  end

  test "logs a failed market data schedule sync to the debug log" do
    with_self_hosting do
      MarketDataScheduler.stubs(:sync!).raises(StandardError, "cron create failed")

      assert_difference -> { DebugLogEntry.where(category: "market_data_schedule").count }, 1 do
        patch settings_hosting_url, params: { setting: { market_data_sync_enabled: "1" } }
      end

      assert_redirected_to settings_hosting_url
      entry = DebugLogEntry.where(category: "market_data_schedule").last
      assert_equal "Settings::HostingsController", entry.source
      assert_equal users(:family_admin), entry.user
      assert_equal "cron create failed", entry.metadata["exception_message"]
    end
  end

  test "updates plaid_transactions_refresh_mode setting and ignores invalid modes" do
    with_env_overrides("PLAID_TRANSACTIONS_REFRESH_MODE" => nil) do
      with_self_hosting do
        assert_equal "manual", Setting.plaid_transactions_refresh_mode_in_effect

        patch settings_hosting_url, params: { setting: { plaid_transactions_refresh_mode: "never" } }
        assert_redirected_to settings_hosting_path
        assert_equal "never", Setting.plaid_transactions_refresh_mode

        patch settings_hosting_url, params: { setting: { plaid_transactions_refresh_mode: "all" } }
        assert_redirected_to settings_hosting_path
        assert_equal "all", Setting.plaid_transactions_refresh_mode

        patch settings_hosting_url, params: { setting: { plaid_transactions_refresh_mode: "bogus" } }
        assert_redirected_to settings_hosting_path
        assert_equal I18n.t("settings.hostings.update.invalid_plaid_refresh_mode"), flash[:alert]
        assert_equal "all", Setting.plaid_transactions_refresh_mode
      end
    end
  end

  private
    # The real client reading a stubbed /api_usage answer, and one holding that
    # needs a higher plan.
    def use_twelve_data_answer(body)
      provider = Provider::TwelveData.new("synthetic_key")
      provider.stubs(:client).returns(stub(get: stub(body: body.to_json)))
      Provider::Registry.stubs(:get_provider).with(:twelve_data).returns(provider)
      Family.any_instance.stubs(:securities_with_plan_restrictions).returns([ { ticker: "SYNTH", name: "Synthetic Fund", required_plan: "Pro" } ])
    end

    def twelve_data_key_field_classes
      css_select("input[name='setting[twelve_data_api_key]']").sole.ancestors("div.form-field").first["class"].split
    end

    def enable_preview_features!
      @user = users(:family_admin)
      @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    end
end
