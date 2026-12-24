require "test_helper"

class Settings::PreferencesControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
  end

  test "saving the date format keeps a saved language that is now disabled" do
    user = users(:family_admin)
    user.update_column(:locale, "fr")
    InterfaceLocales.stubs(:available).returns(%i[en])

    get settings_preferences_url

    assert_response :success
    saved_option = css_select("select#user_locale option[selected]").sole
    assert_equal "fr", saved_option["value"]
    assert_select "select#user_locale option[value='']", text: I18n.t("settings.preferences.show.language_auto")
    assert_select "select#user_locale option[value=de]", count: 0

    patch user_url(user), params: {
      user: {
        redirect_to: "preferences",
        locale: saved_option["value"],
        family_attributes: { id: user.family.id, date_format: "%Y-%m-%d" }
      }
    }

    assert_redirected_to settings_preferences_url
    assert_equal "fr", user.reload.locale
    assert_equal "%Y-%m-%d", user.family.date_format

    patch user_url(user), params: { user: { redirect_to: "preferences", locale: "" } }

    assert_redirected_to settings_preferences_url
    assert_nil user.reload.locale
  end

  test "the risk-free rate is offered to an admin with preview features, at the family's value" do
    user = users(:family_admin)
    user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => true))
    user.family.update!(risk_free_rate_percent: BigDecimal("4.35"))

    get settings_preferences_url

    assert_response :success
    assert_select "input[type='number'][name='user[family_attributes][risk_free_rate_percent]'][min='-10'][max='100'][step='0.01'][value='4.35']"
    input = css_select("input[name='user[family_attributes][risk_free_rate_percent]']").sole
    assert_select "p##{input["aria-describedby"]}", text: I18n.t("settings.preferences.show.risk_free_rate_percent_hint")
  end

  test "the risk-free rate is not offered without preview features" do
    get settings_preferences_url

    assert_response :success
    assert_select "input[name='user[family_attributes][risk_free_rate_percent]']", count: 0
  end

  test "the risk-free rate is not offered to a non-admin" do
    member = users(:family_member)
    member.update!(preferences: (member.preferences || {}).merge("preview_features_enabled" => true))
    sign_in member

    get settings_preferences_url

    assert_response :success
    assert_select "input[name='user[family_attributes][risk_free_rate_percent]']", count: 0
  end

  test "get" do
    get settings_preferences_url

    assert_response :success
  end

  test "shows the saved timezone instead of another city sharing its zone" do
    users(:family_admin).family.update!(timezone: "Europe/Moscow")

    get settings_preferences_url

    assert_response :success
    assert_select "input[type=hidden][name='user[family_attributes][timezone]'][value='Europe/Moscow']"
    assert_select "button#timezone_trigger", text: "(+03:00) Europe/Moscow"
    assert_select "[role=option][data-value='Europe/Moscow']", count: 1
    assert_select "[role=option][aria-selected=true][data-value='Europe/Moscow']", count: 1
  end

  test "admins see the investing-as-spending toggle" do
    get settings_preferences_url

    assert_response :success
    assert_select "input[name='user[family_attributes][investment_contributions_as_spending]']"
    assert_match I18n.t("settings.preferences.show.investment_contributions_as_spending"), response.body
  end

  test "every user sees the synced balance updates toggle, off by default" do
    sign_in users(:family_member)
    get settings_preferences_url

    assert_response :success
    assert_select "input[type=checkbox][name='user[show_balance_updates]']:not([checked])"
    assert_match I18n.t("settings.preferences.show.show_balance_updates"), response.body
  end

  test "members do not see the investing-as-spending toggle" do
    sign_in users(:family_member)
    get settings_preferences_url

    assert_response :success
    assert_select "input[name='user[family_attributes][investment_contributions_as_spending]']", count: 0
  end

  test "group moniker uses group currencies copy and hides legacy currency field" do
    users(:family_admin).family.update!(moniker: "Group")

    get settings_preferences_url

    assert_response :success
    assert_includes response.body, "Group Currencies"
    assert_includes response.body, "your group"
    assert_select "select[name='user[family_attributes][currency]']", count: 0
  end

  test "renders preview features toggle for non-admin users too" do
    sign_in users(:family_member)
    get settings_preferences_url

    assert_response :success
    assert_includes response.body, "Enable preview features"
  end

  test "update toggles preview_features_enabled on" do
    user = users(:family_admin)
    assert_not user.preview_features_enabled?

    patch settings_preferences_url, params: { user: { preview_features_enabled: "1" } }

    assert_redirected_to settings_preferences_url
    assert user.reload.preview_features_enabled?
  end

  test "changing preview features syncs the manual loans" do
    loan_account = accounts(:loan)
    assert loan_account.manual?

    assert_difference -> { loan_account.syncs.count }, 1 do
      patch settings_preferences_url, params: { user: { preview_features_enabled: "1" } }
    end
  end

  test "update toggles preview_features_enabled off" do
    user = users(:family_admin)
    user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => true))
    assert user.preview_features_enabled?

    patch settings_preferences_url, params: { user: { preview_features_enabled: "0" } }

    assert_redirected_to settings_preferences_url
    assert_not user.reload.preview_features_enabled?
  end

  test "household budget toggle and sharing card only render once personal_budgets is on" do
    user = users(:family_admin)
    user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => true))

    get settings_preferences_url
    assert_response :success
    assert_not_includes response.body, I18n.t("settings.preferences.show.household_budget_enabled")
    assert_not_includes response.body, I18n.t("settings.preferences.show.budget_sharing_title")

    user.family.update!(personal_budgets: true)

    get settings_preferences_url
    assert_response :success
    assert_includes response.body, I18n.t("settings.preferences.show.household_budget_enabled")
    assert_includes response.body, I18n.t("settings.preferences.show.budget_sharing_title")
  end

  test "hides the sharing card when personal_budgets is on but preview features are off" do
    user = users(:family_admin)
    user.family.update!(personal_budgets: true)
    assert_not user.preview_features_enabled?

    get settings_preferences_url

    assert_response :success
    assert_not_includes response.body, I18n.t("settings.preferences.show.household_budget_enabled")
    assert_not_includes response.body, I18n.t("settings.preferences.show.budget_sharing_title")
  end

  test "browser notification card is preview gated" do
    get settings_preferences_url
    assert_select "[data-controller='web-push']", count: 0
    assert_select "input[name='user[push_budget_warnings_enabled]']", count: 0
    user = users(:family_admin)
    user.update!(preferences: user.preferences.merge("preview_features_enabled" => true))
    get settings_preferences_url
    assert_select "[data-controller='web-push']", count: 1
    # The opt in covers iOS too, so it is not part of the browser card.
    assert_select "#user_push_budget_warnings_enabled", count: 1
    assert_select "[data-controller='web-push'] input[name='user[push_budget_warnings_enabled]']", count: 0
  end

  test "budget warnings default off and are saved only for this user" do
    user = users(:family_admin)
    other = users(:family_member)
    user.update!(preferences: user.preferences.merge("preview_features_enabled" => true))
    assert_not user.push_budget_warnings_enabled?
    patch settings_preferences_url, params: { user: { push_budget_warnings_enabled: "1" } }
    assert_redirected_to settings_preferences_url
    assert user.reload.push_budget_warnings_enabled?
    assert_not other.reload.push_budget_warnings_enabled?
    patch settings_preferences_url, params: { user: { push_budget_warnings_enabled: "0" } }
    assert_not user.reload.push_budget_warnings_enabled?
  end

  test "browser registration inventory contains only current session ids and digests" do
    require Rails.root.join("test/support/web_push_test_helper")
    extend WebPushTestHelper
    user = users(:family_admin)
    user.update!(preferences: user.preferences.merge("preview_features_enabled" => true))
    current_session = Current.session
    device = register_web_push(user: user, session: current_session)
    other = register_web_push(user: user, endpoint: "https://fcm.googleapis.com/other")
    get settings_preferences_url
    inventory = JSON.parse(css_select("[data-web-push-registrations-value]").first["data-web-push-registrations-value"])
    assert_equal({ device.id => device.endpoint_digest }, inventory)
    assert_not_includes inventory.keys, other.id
    assert_not_includes response.body, device.endpoint
    assert_not_includes response.body, device.auth
  end

  test "enabling preview and budget warnings together saves both values" do
    user = users(:family_admin)
    user.update!(preferences: {})
    patch settings_preferences_url, params: { user: { preview_features_enabled: "1", push_budget_warnings_enabled: "1" } }
    assert_redirected_to settings_preferences_url
    assert user.reload.preview_features_enabled?
    assert user.push_budget_warnings_enabled?
  end

  test "disabling preview in the request prevents enabling budget warnings" do
    user = users(:family_admin)
    user.update!(preferences: { "preview_features_enabled" => true })
    patch settings_preferences_url, params: { user: { preview_features_enabled: "0", push_budget_warnings_enabled: "1" } }
    assert_not user.reload.preview_features_enabled?
    assert_not user.push_budget_warnings_enabled?
  end

  test "admins with preview access see the manual reconciliation toggle" do
    user = users(:family_admin)
    user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => true))

    get settings_preferences_url

    assert_response :success
    assert_select "input[name='user[family_attributes][manual_reconciliation]']"
    assert_match I18n.t("settings.preferences.show.manual_reconciliation"), response.body
  end

  test "hides the manual reconciliation toggle without preview access" do
    get settings_preferences_url

    assert_response :success
    assert_select "input[name='user[family_attributes][manual_reconciliation]']", count: 0
  end

  test "members with preview access do not see the manual reconciliation toggle" do
    user = users(:family_member)
    user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => true))
    sign_in user

    get settings_preferences_url

    assert_response :success
    assert_select "input[name='user[family_attributes][manual_reconciliation]']", count: 0
  end

  test "a member can turn their own AI off and on, even when chat has no model to run on" do
    member = users(:family_member)
    member.update!(ai_enabled: true)
    User.any_instance.stubs(:ai_available?).returns(false)
    sign_in member

    get settings_preferences_path
    assert_response :success
    assert_select "#ai input[type=checkbox][name='user[ai_enabled]'][checked]"

    patch user_path(member), params: { user: { ai_enabled: "false", redirect_to: "preferences" } }
    assert_redirected_to settings_preferences_path
    assert_not member.reload.ai_enabled

    patch user_path(member), params: { user: { ai_enabled: "true", redirect_to: "preferences" } }
    assert member.reload.ai_enabled
  end

  test "it lists what the household's own document store is sent, and leaves out a consent that needs agreeing again" do
    member = users(:family_member)
    member.update!(ai_enabled: true)
    member.family.update!(ai_consents: member.family.ai_consents.merge("bill_setup" => { "sends" => %w[transaction_dates] }))
    sign_in member

    get settings_preferences_path

    assert_includes css_select("#ai").text, I18n.t("ai.sends.document_chunks")
    assert_not_includes css_select("#ai").text, I18n.t("ai.sends.whole_documents")
    assert_not_includes css_select("#ai").text, I18n.t("ai.sends.bill_configuration")
  end

  test "the other preference forms leave the AI switch alone" do
    get settings_preferences_path

    assert_select "form input[name='user[locale]'], form select[name='user[locale]']"
    assert_select "form:has([name='user[locale]']) [name='user[ai_enabled]']", count: 0
  end

  test "a member whose AI an admin turned off sees who did it and can't turn it on" do
    member = users(:family_member)
    member.update!(ai_allowed: false, ai_enabled: false)
    sign_in member

    get settings_preferences_path
    assert_select "#ai input[type=checkbox][disabled]:not([checked])"
    assert_select "#ai", text: /#{I18n.t("ai.availability.blocked_by_admin.member")}/

    patch user_path(member), params: { user: { ai_enabled: "true", redirect_to: "preferences" } }
    assert_not member.reload.ai_enabled
  end
end
