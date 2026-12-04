require "test_helper"

class Settings::PreferencesControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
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

  test "zakat is off by default and the card names the rules Sure follows" do
    user = users(:family_admin)
    assert_not user.zakat_enabled?

    get settings_preferences_url

    assert_response :success
    assert_includes response.body, "Show Zakat"
    assert_select "input#user_zakat_enabled:not([checked])"
    assert_includes response.body, "Mālikī, Shāfiʿī and Ḥanbalī"
    assert_includes response.body, "85 g of gold"
  end

  test "update turns zakat on and off" do
    user = users(:family_admin)

    patch settings_preferences_url, params: { user: { zakat_enabled: "1" } }
    assert_redirected_to settings_preferences_url
    assert user.reload.zakat_enabled?

    patch settings_preferences_url, params: { user: { zakat_enabled: "0" } }
    assert_not user.reload.zakat_enabled?
  end

  test "zakat choices are shown only once zakat is on" do
    get settings_preferences_url
    assert_select "select[name='user[zakat_calendar]']", count: 0

    users(:family_admin).update!(preferences: { "zakat_enabled" => true })
    get settings_preferences_url

    assert_select "select[name='user[zakat_calendar]'] option[selected][value='lunar']"
    assert_select "select[name='user[zakat_hawl_method]'] option[selected][value='majority']"
    assert_select "select[name='user[zakat_nisab_metal]'] option[selected][value='gold']"
  end

  test "update saves each zakat choice and the card names the matching rules" do
    user = users(:family_admin)

    patch settings_preferences_url, params: { user: { zakat_enabled: "1", zakat_calendar: "solar", zakat_hawl_method: "hanafi", zakat_nisab_metal: "silver" } }

    assert_redirected_to settings_preferences_url
    assert_equal({ calendar: :solar, hawl_method: :hanafi, nisab_metal: :silver }, user.reload.zakat_options)

    get settings_preferences_url
    assert_select "select[name='user[zakat_hawl_method]'] option[selected][value='hanafi']"
    assert_includes response.body, "595 g of silver"
    assert_includes response.body, "first and last day of the year"
    assert_not_includes response.body, "85 g of gold, as in"
  end

  test "update ignores unknown zakat choices and keeps the previous one" do
    user = users(:family_admin)
    user.update!(preferences: { "zakat_enabled" => true, "zakat_calendar" => "solar" })

    patch settings_preferences_url, params: { user: { zakat_calendar: "julian", zakat_nisab_metal: "platinum" } }

    assert_equal({ calendar: :solar, hawl_method: :majority, nisab_metal: :gold }, user.reload.zakat_options)
  end

  test "turning zakat on leaves preview features as they were" do
    user = users(:family_admin)

    patch settings_preferences_url, params: { user: { zakat_enabled: "1" } }

    assert user.reload.zakat_enabled?
    assert_not user.preview_features_enabled?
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
end
