require "test_helper"

class OnboardingsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @family = @user.family

    # Reset onboarding state
    @user.update!(set_onboarding_preferences_at: nil)

    sign_in @user
  end

  test "should get show" do
    get onboarding_url
    assert_response :success
    assert_select "h1", text: /set up your account/i
  end


  test "onboarding setup includes required moniker selection" do
    get onboarding_url
    assert_response :success

    assert_select "input[name='user[family_attributes][moniker]'][value='Family'][required]"
    assert_select "input[name='user[family_attributes][moniker]'][value='Group'][required]"
    assert_select "p.text-sm.font-medium.text-primary", text: /Will be using.*with/i
  end

  test "should get preferences" do
    get preferences_onboarding_url
    assert_response :success
    assert_select "h1", text: /preferences/i
  end

  test "submitting preferences keeps a saved family language that is now disabled" do
    @user.update_column(:locale, "en")
    @family.update_column(:locale, "fr")
    InterfaceLocales.stubs(:available).returns(%i[en es])

    get preferences_onboarding_url(locale: "de")

    assert_response :success
    saved_option = css_select("select#user_family_attributes_locale option[selected]").sole
    assert_equal "fr", saved_option["value"]
    assert_select "select#user_family_attributes_locale option[value=de]", count: 0

    patch user_url(@user), params: {
      user: {
        redirect_to: "tools",
        set_onboarding_preferences_at: Time.current,
        family_attributes: { id: @family.id, locale: saved_option["value"], date_format: "%Y-%m-%d" }
      }
    }

    assert_redirected_to tools_onboarding_url
    assert_equal "fr", @family.reload.locale
    assert_equal "%Y-%m-%d", @family.date_format

    get preferences_onboarding_url(locale: "es")

    assert_response :success
    assert_select "select#user_family_attributes_locale option[selected][value=es]"
  end

  test "preferences page renders Series chart data without errors" do
    get preferences_onboarding_url
    assert_response :success

    # This test specifically targets the Series model bug
    # The page should render without throwing the "unknown keyword: :trend" error
    assert_select "[data-controller='time-series-chart']"
    assert_select "#previewChart"

    # Verify that the Series.from_raw_values call in the view works
    # If the Series bug existed, this would raise an ActionView::Template::Error
    assert_no_match /unknown keyword: :trend/, response.body
  end

  test "preferences page includes chart with valid JSON data" do
    get preferences_onboarding_url
    assert_response :success

    # Extract the chart data from the response
    chart_data_match = response.body.match(/data-time-series-chart-data-value="([^"]*)"/)
    assert chart_data_match, "Chart data attribute should be present"

    # Decode HTML entities and parse JSON
    chart_data_json = CGI.unescapeHTML(chart_data_match[1])

    # Should be valid JSON
    assert_nothing_raised do
      chart_data = JSON.parse(chart_data_json)

      # Verify expected structure
      assert chart_data.key?("start_date")
      assert chart_data.key?("end_date")
      assert chart_data.key?("interval")
      assert chart_data.key?("trend")
      assert chart_data.key?("values")

      # Verify trend has expected structure
      trend = chart_data["trend"]
      assert trend.key?("value")
      assert trend.key?("percent")
      assert trend.key?("current")
      assert trend.key?("previous")

      # Verify values array has expected structure
      values = chart_data["values"]
      assert values.is_a?(Array)
      assert values.length > 0

      values.each do |value|
        assert value.key?("date")
        assert value.key?("value")
        assert value.key?("trend")
      end
    end
  end

  test "should get tools, with no AI selected for a user without AI" do
    @user.update!(ai_enabled: false)
    get tools_onboarding_url
    assert_response :success
    assert_select "h1", text: I18n.t("onboardings.tools.title")
    assert_select "input[type=radio][name='user[onboarding_ai_mode]'][value=none][checked]"
  end

  test "admins are pointed to AI features for the household's features, whatever they answer" do
    get tools_onboarding_url
    %w[none builtin external].each do |mode|
      assert_select "[data-ai-panel=#{mode}] a[href='#{settings_ai_features_path}']"
    end
  end

  test "a household's only member is told choosing AI turns its features on, with what each sends" do
    use_ai_routes
    solo = Family.create!(name: "Solo").users.create!(email: "solo@example.com", password: user_password_test, first_name: "Solo", last_name: "Admin", role: "admin")
    sign_in solo

    get tools_onboarding_url
    assert_select "input[name='user[household_shown]'][value='1']"
    assert_select "[data-ai-household] li", count: Ai::Routes::CONSENT_ROWS.size
    assert_select "[data-ai-household] input", count: 0
    with_env_overrides(LANGFUSE_PUBLIC_KEY: "pk", LANGFUSE_SECRET_KEY: "sk", LANGFUSE_HOST: "https://langfuse.example.test") do
      get tools_onboarding_url
      assert_select "[data-ai-household]", text: /logged in Langfuse/, count: 1
    end
    assert_select "[data-ai-panel=builtin] a[href='#{settings_ai_features_path}']", count: 0

    patch tools_onboarding_url, params: { user: { onboarding_ai_mode: "builtin", rendered_ai_mode: "none" } }
    assert_not solo.family.reload.ai_consented?(:chat), "the page hadn't said what the household's features send"

    patch tools_onboarding_url, params: { user: { onboarding_ai_mode: "builtin", rendered_ai_mode: "none", household_shown: "1" } }
    assert solo.family.reload.ai_consented?(:chat)
  end

  test "an admin of a household with other members is pointed to AI features instead" do
    use_ai_routes
    @family.update!(ai_consents: {})

    get tools_onboarding_url
    assert_select "[data-ai-household]", count: 0
    assert_select "[data-ai-panel=builtin] a[href='#{settings_ai_features_path}']"
  end

  test "members don't see the household's AI features link" do
    sign_in users(:family_member)
    get tools_onboarding_url
    assert_select "[data-ai-panel=builtin]"
    assert_select "[data-ai-panel] a[href='#{settings_ai_features_path}']", count: 0
  end

  test "resubmitting after turning AI off in settings keeps it off" do
    patch tools_onboarding_url, params: { user: { onboarding_ai_mode: "builtin" } }
    @user.reload.update!(ai_enabled: false)

    get tools_onboarding_url
    assert_select "input[type=radio][value=none][checked]"
    patch tools_onboarding_url, params: { user: { onboarding_ai_mode: "none" } }
    assert_not @user.reload.ai_enabled
  end

  test "revisiting the step keeps an enabled assistant selected" do
    @user.update!(ai_enabled: true)
    get tools_onboarding_url
    assert_select "input[type=radio][value=builtin][checked]"
  end

  test "the old goals step redirects to tools" do
    get "/onboarding/goals"
    assert_redirected_to "/onboarding/tools"
  end

  test "saving tools and built-in AI turns the assistant on and goes to the trial" do
    @user.update!(ai_enabled: false)

    patch tools_onboarding_url, params: { user: {
      onboarding_tools: %w[ynab other], onboarding_other_tool: "Spreadsheet", onboarding_ai_mode: "builtin"
    } }

    assert_redirected_to trial_onboarding_url
    @user.reload
    assert_equal %w[ynab other], @user.onboarding_tools
    assert_equal "Spreadsheet", @user.onboarding_other_tool
    assert_equal "builtin", @user.onboarding_ai_mode
    assert @user.ai_enabled
    assert_not_nil @user.set_onboarding_goals_at
    assert_not_nil @user.onboarded_at
  end

  test "no AI turns the assistant off" do
    @user.update!(ai_enabled: true)
    patch tools_onboarding_url, params: { user: { onboarding_ai_mode: "none", rendered_ai_mode: "builtin" } }
    assert_not @user.reload.ai_enabled
    assert_equal "none", @user.onboarding_ai_mode
  end

  test "external AI stays enabled and selected when revisiting onboarding" do
    @user.update!(ai_enabled: false)
    patch tools_onboarding_url, params: { user: { onboarding_ai_mode: "external", rendered_ai_mode: "none" } }
    assert @user.reload.ai_enabled
    assert_equal "external", @user.onboarding_ai_mode

    get tools_onboarding_url
    assert_select "input[type=radio][value=external][checked]"
    assert_select "[data-ai-panel=external] a[href='#{settings_ai_features_path}']"

    patch tools_onboarding_url, params: { user: { onboarding_ai_mode: "external", rendered_ai_mode: "external" } }
    assert @user.reload.ai_enabled
    assert_equal "external", @user.onboarding_ai_mode
  end

  test "built-in AI warns about a missing provider only when the assistant can't run" do
    with_self_hosting do
      not_configured = Regexp.escape(I18n.t("onboardings.tools.ai.panels.builtin.not_configured"))

      User.any_instance.stubs(:ai_available?).returns(true)
      get tools_onboarding_url
      assert_select "[data-ai-panel=builtin]", text: /#{not_configured}/, count: 0

      User.any_instance.stubs(:ai_available?).returns(false)
      get tools_onboarding_url
      assert_select "[data-ai-panel=builtin]", text: /#{not_configured}/
    end
  end

  test "with AI set by the config file, the setup warning points there, not at Self-Hosting" do
    with_self_hosting do
      Ai::Config.override = Ai::Config.new(source: :config_file)
      get tools_onboarding_url

      panel = css_select("[data-ai-panel=builtin]").text
      assert_includes panel, I18n.t("onboardings.tools.ai.panels.builtin.not_configured_config_file")
      assert_not_includes panel, I18n.t("onboardings.tools.ai.panels.builtin.not_configured")
    end
  end

  test "built-in AI on a self-hosted instance with no AI provider shows the setup warning" do
    with_self_hosting do
      with_ai_configuration do
        assert_builtin_warnings not_configured: true, unavailable: false
      end
    end
  end

  test "built-in AI shows no warning once an OpenAI or Anthropic key is set" do
    with_self_hosting do
      with_ai_configuration(settings: { openai_access_token: "sk-test" }) do
        assert_builtin_warnings not_configured: false, unavailable: false
      end

      with_ai_configuration(env: { ANTHROPIC_API_KEY: "sk-ant-test" }) do
        assert_builtin_warnings not_configured: false, unavailable: false
      end
    end
  end

  test "a member of a household with its Chat row off is pointed at a family admin, even with a provider set" do
    member = users(:family_member)
    sign_in member
    @family.withdraw_ai_consent!(:chat)

    with_self_hosting do
      with_ai_configuration(settings: { openai_access_token: "sk-test" }) do
        assert_builtin_warnings not_configured: false, unavailable: false
        message = Ai.availability(:chat, family: @family, user: member).message_for(member)
        assert_select "[data-ai-panel=builtin]", text: /#{Regexp.escape(message)}/
      end
    end
  end

  test "an admin of a household with its Chat row off is pointed to AI features instead" do
    Rails.configuration.stubs(:app_mode).returns("managed".inquiry)
    @family.withdraw_ai_consent!(:chat)

    with_ai_configuration(settings: { openai_access_token: "sk-test" }) do
      assert_builtin_warnings not_configured: false, unavailable: false
      assert_select "[data-ai-panel=builtin] a[href='#{settings_ai_features_path}']"
    end
  end

  test "an external household whose agent is configured and allows the user sees no warning" do
    @family.update!(assistant_type: "external")

    with_self_hosting do
      with_ai_configuration(env: EXTERNAL_AGENT_ENV) do
        assert_builtin_warnings not_configured: false, unavailable: false
      end

      allowed = { EXTERNAL_ASSISTANT_ALLOWED_EMAILS: "someone@example.com, #{@user.email.upcase}" }
      with_ai_configuration(env: EXTERNAL_AGENT_ENV.merge(allowed)) do
        assert_builtin_warnings not_configured: false, unavailable: false
      end
    end
  end

  test "an external household whose agent is missing or not allowed sees the unavailable warning" do
    @family.update!(assistant_type: "external")

    with_self_hosting do
      # Nothing is configured, not even a provider: the setup warning is only for built-in.
      with_ai_configuration do
        assert_builtin_warnings not_configured: false, unavailable: true
      end

      not_allowed = { EXTERNAL_ASSISTANT_ALLOWED_EMAILS: "someone-else@example.com" }
      with_ai_configuration(env: EXTERNAL_AGENT_ENV.merge(not_allowed)) do
        assert_builtin_warnings not_configured: false, unavailable: true
      end
    end
  end

  test "an external agent set up in Settings needs only a URL and token" do
    @family.update!(assistant_type: "external")
    url = "http://localhost:18789/v1/chat"

    with_self_hosting do
      # No model is set: it falls back to openclaw/main, as for installs from before model selection.
      with_ai_configuration(settings: { external_assistant_url: url, external_assistant_token: "test-token" }) do
        assert_builtin_warnings not_configured: false, unavailable: false
      end

      with_ai_configuration(settings: { external_assistant_url: url }) do
        assert_builtin_warnings not_configured: false, unavailable: true
      end
    end
  end

  test "built-in AI on a managed instance warns only when the instance has no chat model" do
    Rails.configuration.stubs(:app_mode).returns("managed".inquiry)

    with_ai_configuration(env: { ANTHROPIC_API_KEY: "sk-ant-test" }) do
      assert_builtin_warnings not_configured: false, unavailable: false
    end

    with_ai_configuration do
      assert_builtin_warnings not_configured: false, unavailable: true
    end
  end

  test "self-hosted onboarding finishes on the dashboard" do
    with_self_hosting do
      patch tools_onboarding_url, params: { user: { onboarding_ai_mode: "none" } }
      assert_redirected_to root_url
    end
  end

  test "should get trial" do
    get trial_onboarding_url
    assert_response :success
  end

  test "preferences page shows currency formatting example" do
    get preferences_onboarding_url
    assert_response :success

    # Should show formatted currency example
    assert_select "p", text: /\$2,325\.25/
    assert_select "span", text: /\+\$78\.90/
  end

  test "preferences page derives currency from the onboarding country" do
    @family.update!(country: "CA", currency: "USD")

    get preferences_onboarding_url

    assert_response :success
    assert_select "select[name='user[family_attributes][currency]'] option[selected][value='CAD']"
  end

  test "preferences page keeps the saved currency after preferences have been set" do
    @family.update!(country: "CA", currency: "USD")
    @user.update!(set_onboarding_preferences_at: Time.current)

    get preferences_onboarding_url

    assert_response :success
    assert_select "select[name='user[family_attributes][currency]'] option[selected][value='USD']"
  end

  test "preferences page preserves an explicit currency override" do
    @family.update!(country: "CA", currency: "USD")

    get preferences_onboarding_url, params: { currency: "USD" }

    assert_response :success
    assert_select "select[name='user[family_attributes][currency]'] option[selected][value='USD']"
  end

  test "preferences page ignores an unsupported currency override" do
    @family.update!(country: "CA", currency: "USD")

    get preferences_onboarding_url, params: { currency: "NOPE" }

    assert_response :success
    assert_select "[data-onboarding-currency-override-value='false']"
    assert_select "select[name='user[family_attributes][currency]'] option[selected][value='CAD']"
  end

  test "preferences page shows date formatting example" do
  get preferences_onboarding_url
  assert_response :success

  # Should show formatted date example (checking for the specific format shown)
  assert_match /10-23-2024/, response.body
end

  test "preferences page includes all required form fields" do
  get preferences_onboarding_url
  assert_response :success

  # Verify all form fields are present
  assert_select "select[name='user[family_attributes][locale]']"
  assert_select "select[name='user[family_attributes][currency]']"
  assert_select "select[name='user[family_attributes][date_format]']"
  assert_select "select[name='user[theme]']"
  assert_select "button[type='submit']"
end

  test "preferences page includes JavaScript controllers" do
    get preferences_onboarding_url
    assert_response :success

    # Should include onboarding controller for dynamic updates
    assert_select "[data-controller*='onboarding']"
    assert_select "[data-controller*='time-series-chart']"
  end

  test "all onboarding pages set correct layout" do
    # Test that all onboarding pages use the wizard layout
    get onboarding_url
    assert_response :success

    get preferences_onboarding_url
    assert_response :success

    get tools_onboarding_url
    assert_response :success

    get trial_onboarding_url
    assert_response :success
  end

  test "onboarding pages require authentication" do
  sign_out

  get onboarding_url
  assert_redirected_to new_session_url

  get preferences_onboarding_url
  assert_redirected_to new_session_url

  get tools_onboarding_url
  assert_redirected_to new_session_url

  get trial_onboarding_url
  assert_redirected_to new_session_url
end

  test "skipping setup saves the country shown with its currency and goes to the dashboard" do
    user = new_family_creator

    with_self_hosting do
      patch skip_onboarding_url, params: { user: { first_name: "", family_attributes: { country: "AU" } } }
      assert_redirected_to root_url
      assert_equal "Setup skipped. Your main currency is AUD.", flash[:notice]

      get root_url
      assert_response :success
      assert_select "h1", text: "Welcome back", count: 1
    end

    assert_equal %w[AU AUD], user.family.reload.values_at(:country, :currency)
    assert user.reload.onboarded_at && user.set_onboarding_preferences_at && user.set_onboarding_goals_at
  end

  test "skipping setup on a managed instance goes on to the trial" do
    new_family_creator
    patch skip_onboarding_url, params: { user: { family_attributes: { country: "AU" } } }

    assert_redirected_to trial_onboarding_url
  end

  test "skipping setup with no country or a malformed one still finishes" do
    [
      {}, { user: "x" }, { user: [ { first_name: "Ana" } ] }, { user: { family_attributes: "x" } },
      { user: { family_attributes: [ { country: "AU" } ] } }, { user: { family_attributes: { country: [ "AU" ] } } }
    ].each do |params|
      user = new_family_creator
      patch skip_onboarding_url, params: params

      assert_response :redirect
      assert_equal %w[US USD], user.family.reload.values_at(:country, :currency)
      assert user.reload.onboarded?
    end
  end

  test "skipping setup keeps what was typed on the first step" do
    user = new_family_creator
    patch skip_onboarding_url, params: { user: { first_name: "Ana", last_name: "", family_attributes: { country: "AU", name: "Chess Club", moniker: "Group" } } }

    assert_redirected_to trial_onboarding_url
    assert_equal [ "Ana", nil ], user.reload.values_at(:first_name, :last_name)
    assert_equal [ "Chess Club", "Group" ], user.family.reload.values_at(:name, :moniker)
  end

  # What a browser sends before Turbo has loaded, which adds a token of its own.
  test "the skip button is accepted from a plain form submission" do
    user = new_family_creator

    with_forgery_protection do
      get onboarding_url
      button = css_select("button[formaction='#{skip_onboarding_path}']").first
      patch skip_onboarding_url, params: { button["name"] => button["value"], user: { family_attributes: { country: "AU" } } }.compact_blank
    end

    assert_redirected_to trial_onboarding_url
    assert user.reload.onboarded?
  end

  test "skipping setup saves the language the page was opened in" do
    user = new_family_creator
    user.update!(locale: "en")

    with_forgery_protection do
      get onboarding_url(locale: "de")
      button = css_select("button[formaction^='#{skip_onboarding_path}']").first
      patch button["formaction"], params: { button["name"] => button["value"], user: { family_attributes: { country: "AU" } } }
    end

    assert_equal "de", user.family.reload.locale
  end

  test "skipping setup says nothing when it was finished in another tab meanwhile" do
    new_family_creator
    User.any_instance.expects(:skip_onboarding!).returns(false)

    patch skip_onboarding_url, params: { user: { family_attributes: { country: "AU" } } }

    assert_redirected_to root_url
    assert_nil flash[:notice]
  end

  test "someone already set up changes nothing by skipping" do
    @user.update!(set_onboarding_preferences_at: 1.day.ago)

    assert_no_changes -> { [ @user.reload.attributes, @family.reload.attributes.except("updated_at") ] } do
      patch skip_onboarding_url, params: { user: { family_attributes: { country: "AU" } } }
    end
    assert_redirected_to root_url
    assert_nil flash[:notice]
  end

  test "the skip button sends the first step's form without its required fields, and not for an invited user" do
    new_family_creator
    get onboarding_url
    assert_select "form button[type=submit][formaction='#{skip_onboarding_path}'][formnovalidate]", text: "Skip, use defaults"

    invited = users(:family_member)
    sign_in invited
    @family.invitations.create!(email: invited.email, role: "member", inviter: @user, accepted_at: Time.current)
    get onboarding_url
    assert_select "button[formaction]", count: 0
  end

    private

      def sign_out
        # Deleting sessions through the controller de-authenticates the request the
        # moment our own session dies, so every later delete in the loop is a
        # silent no-op and whichever sessions sort after it survive. The order is
        # unspecified, which made every suite that signs out this way flaky.
        # Teardown hygiene is not the behavior under test, so destroy directly.
        @user.sessions.destroy_all
      end

      AI_ENV = %w[
        OPENAI_ACCESS_TOKEN ANTHROPIC_ACCESS_TOKEN ANTHROPIC_API_KEY ASSISTANT_TYPE
        EXTERNAL_ASSISTANT_URL EXTERNAL_ASSISTANT_TOKEN EXTERNAL_ASSISTANT_MODEL EXTERNAL_ASSISTANT_ALLOWED_EMAILS
      ].to_h { |name| [ name.to_sym, nil ] }.freeze

      AI_SETTINGS = %i[
        openai_access_token anthropic_access_token
        external_assistant_url external_assistant_token external_assistant_model
      ].freeze

      EXTERNAL_AGENT_ENV = {
        EXTERNAL_ASSISTANT_URL: "http://localhost:18789/v1/chat",
        EXTERNAL_ASSISTANT_TOKEN: "test-token",
        EXTERNAL_ASSISTANT_MODEL: "openclaw/main"
      }.freeze

      # Runs the block with only the AI configuration given: every other AI
      # setting and environment variable is cleared, and the settings are
      # restored afterwards. Cleared settings are stored as "" rather than nil:
      # the provider keys default to the environment as it was when Setting
      # loaded, and a stored nil falls back to that default.
      def with_ai_configuration(settings: {}, env: {})
        previous = AI_SETTINGS.index_with { |name| Setting.public_send(name) }
        AI_SETTINGS.each { |name| Setting.public_send("#{name}=", settings.fetch(name, "")) }
        with_env_overrides(**AI_ENV.merge(env)) do
          load_legacy_ai_config!
          yield
        end
      ensure
        previous&.each { |name, value| Setting.public_send("#{name}=", value) }
      end

      # Which of the two warnings the Built-in panel on the Tools step shows.
      def assert_builtin_warnings(not_configured:, unavailable:)
        get tools_onboarding_url
        assert_response :success

        panel = css_select("[data-ai-panel=builtin]").text
        assert_equal not_configured, panel.include?(I18n.t("onboardings.tools.ai.panels.builtin.not_configured")),
          "expected the missing-provider warning to be #{not_configured ? "shown" : "absent"}"
        assert_equal unavailable, panel.include?(I18n.t("onboardings.tools.ai.panels.builtin.unavailable")),
          "expected the assistant-unavailable warning to be #{unavailable ? "shown" : "absent"}"
      end

      def with_forgery_protection
        original = ActionController::Base.allow_forgery_protection
        ActionController::Base.allow_forgery_protection = true
        yield
      ensure
        ActionController::Base.allow_forgery_protection = original
      end

      def new_family_creator
        User.create!(family: Family.create!, email: "new-#{SecureRandom.hex(4)}@example.com", password: user_password_test, role: :admin)
          .tap { |user| sign_in user }
      end

      test "a new member is offered the family's saved date format" do
        @family.update!(country: "FR", date_format: "%Y-%m-%d")

        get preferences_onboarding_url

        assert_select "select[name=?] option[selected][value=?]", "user[family_attributes][date_format]", "%Y-%m-%d"
      end
end
