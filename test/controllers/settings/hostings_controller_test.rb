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
    # These tests persist global Setting.* values; reset them so state can't
    # leak into later (order-dependent) tests.
    %i[twelve_data_api_key rentcast_api_key realie_api_key chimnie_api_key terrascoutx_api_key demo_family_refresh_enabled demo_family_refresh_family_id
       market_data_sync_enabled market_data_sync_time market_data_sync_timezone page_cache_days page_cache_max_mb page_cache_cooldown_minutes chat_retention_days
       ai_health_probe_timeout].each do |key|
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

      patch settings_hosting_url, params: { setting: { twelve_data_api_key: "attacker-token" } }

      assert_redirected_to settings_hosting_url
      assert_equal I18n.t("settings.hostings.not_authorized"), flash[:alert]
      assert_not_equal "attacker-token", Setting.twelve_data_api_key
    end
  end

  test "a family admin sees why instance-wide settings are not offered" do
    with_self_hosting do
      sign_in users(:empty)

      get settings_hosting_url

      assert_response :success
      assert_includes response.body, I18n.t("settings.hostings.show.instance_settings_restricted")
      assert_select "form input[name^='setting[']", count: 0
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
      bar = css_select("div.w-52.bg-surface-inset > div.bg-green-500").sole
      assert_equal "width: 100%;", bar["style"]
    end
  end

  test "keeps the Twelve Data usage bar at the utilization when usage is within the daily limit" do
    with_self_hosting do
      get settings_hosting_url

      assert_response :success
      bar = css_select("div.w-52.bg-surface-inset > div.bg-green-500").sole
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
      bar = css_select("div.w-52.bg-surface-inset > div.bg-green-500").sole
      assert_equal "width: 2%;", bar["style"]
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
      demo_family.users.create!(first_name: "Demo", last_name: "Owner", email: demo_email, password: "password123", role: :admin)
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
    demo_user = demo_family.users.create!(first_name: "Demo", last_name: "Member", email: demo_email, password: "password123", role: :member)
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
      other_admin = demo_family.users.create!(first_name: "Instance", last_name: "Admin", email: "instance-admin@example.com", password: "password123", role: :super_admin)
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

  test "an admin sets how long unused chats are kept, and a blank keeps them all" do
    @provider.stubs(:usage).returns(@usage_response)

    with_self_hosting do
      get settings_hosting_url
      assert_select "input[type=number][name='setting[chat_retention_days]']"

      patch settings_hosting_url, params: { setting: { chat_retention_days: "90" } }
      assert_equal 90, Setting.chat_retention_days

      patch settings_hosting_url, params: { setting: { chat_retention_days: "-1" } }
      assert_response :unprocessable_entity
      assert_includes response.body, Setting::CHAT_RETENTION_DAYS_RANGE.max.to_s
      assert_equal 90, Setting.chat_retention_days

      patch settings_hosting_url, params: { setting: { chat_retention_days: "" } }
      assert_equal 0, Setting.chat_retention_days
    end
  end

  test "an admin sets the AI check timeout, and a blank goes back to the default" do
    @provider.stubs(:usage).returns(@usage_response)

    with_self_hosting do
      get settings_hosting_url
      assert_select "input[type=number][name='setting[ai_health_probe_timeout]']"

      patch settings_hosting_url, params: { setting: { ai_health_probe_timeout: "60" } }
      assert_equal 60, AiHealth::Probe.timeout

      patch settings_hosting_url, params: { setting: { ai_health_probe_timeout: "0" } }
      assert_response :unprocessable_entity
      assert_equal 60, AiHealth::Probe.timeout

      patch settings_hosting_url, params: { setting: { ai_health_probe_timeout: "" } }
      assert_equal AiHealth::Probe::DEFAULT_TIMEOUT, AiHealth::Probe.timeout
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
        assert_includes response.body, "Yahoo Finance is active and working."
        assert_select "div[class~=?]", "bg-success"

        get settings_hosting_url
        assert_includes response.body, "Yahoo Finance is currently unavailable."
        assert_includes response.body, "Could not verify Yahoo Finance."
        assert_includes response.body, "Check your internet connection and try again later."
        assert_not_includes response.body, "firewall"
        assert_select "div[class~=?]", "bg-destructive"

        get settings_hosting_url
        assert_includes response.body, "Yahoo Finance status is being checked."
        assert_not_includes response.body, "Could not verify Yahoo Finance."
        assert_not_includes response.body, "Yahoo Finance rate limit reached."
        assert_select "div[class~=?]", "bg-surface-inset"
      end
    end
  end

  test "renders Spanish Yahoo Finance health guidance" do
    @provider.stubs(:health_status).returns(:rate_limited, :unavailable, :unknown)

    with_env_overrides("EXCHANGE_RATE_PROVIDER" => "yahoo_finance") do
      with_self_hosting do
        get settings_hosting_url(locale: :es)
        assert_includes response.body, "Yahoo Finance está limitando temporalmente las solicitudes."
        assert_includes response.body, "No es necesario realizar ninguna acción."

        get settings_hosting_url(locale: :es)
        assert_includes response.body, "Yahoo Finance no está disponible en este momento."
        assert_includes response.body, "Comprueba tu conexión a internet"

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
end
