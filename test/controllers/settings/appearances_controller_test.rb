require "test_helper"

class Settings::AppearancesControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
  end

  test "group by date toggle is hidden when compact table is disabled" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true, "transactions_compact" => false))

    get settings_appearance_url

    assert_response :success
    assert_no_selector_for_group_by_date
  end

  test "group by date toggle is shown when compact table is enabled" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true, "transactions_compact" => true))

    get settings_appearance_url

    assert_response :success
    assert_select "input#user_transactions_group_by_date"
  end

  test "group by date toggle is hidden when preview features are disabled entirely" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => false, "transactions_compact" => true))

    get settings_appearance_url

    assert_response :success
    assert_no_selector_for_group_by_date
  end

  test "show notes toggle is shown when compact table is enabled" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true, "transactions_compact" => true))

    get settings_appearance_url

    assert_response :success
    assert_select "input#user_transactions_show_notes"
  end

  test "show notes toggle is shown without the compact table and preview features" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => false, "transactions_compact" => false))

    get settings_appearance_url

    assert_response :success
    assert_select "input#user_transactions_show_notes"
  end

  test "show notes switch is named and described by its row" do
    get settings_appearance_url

    assert_response :success
    switch = css_select("input#user_transactions_show_notes").first
    assert_select "p##{switch["aria-labelledby"]}", text: I18n.t("settings.appearances.show.show_notes_title")
    assert_select "p##{switch["aria-describedby"]}", text: I18n.t("settings.appearances.show.show_notes_description")
  end

  test "show notes toggle is off by default" do
    get settings_appearance_url

    assert_response :success
    assert_select "input#user_transactions_show_notes:not([checked])"
  end

  test "updating show notes persists the preference" do
    patch settings_appearance_url, params: { user: { transactions_show_notes: "1" } }

    assert_redirected_to settings_appearance_url
    assert @user.reload.transactions_show_notes?
  end

  test "admin can enable auto-generate transaction names for the whole family" do
    sign_in users(:family_admin)
    families(:dylan_family).update!(auto_generate_transaction_names: false)

    patch settings_appearance_path, params: { family: { auto_generate_transaction_names: "1" } }

    assert_redirected_to settings_appearance_path
    assert families(:dylan_family).reload.auto_generate_transaction_names?
  end

  test "admin can disable auto-generate transaction names for the whole family" do
    sign_in users(:family_admin)
    families(:dylan_family).update!(auto_generate_transaction_names: true)

    patch settings_appearance_path, params: { family: { auto_generate_transaction_names: "0" } }

    assert_redirected_to settings_appearance_path
    assert_not families(:dylan_family).reload.auto_generate_transaction_names?
  end

  test "non-admin family member cannot change the family-wide setting" do
    sign_in users(:family_member)
    families(:dylan_family).update!(auto_generate_transaction_names: false)

    patch settings_appearance_path, params: { family: { auto_generate_transaction_names: "1" } }

    assert_redirected_to settings_appearance_path
    assert_not families(:dylan_family).reload.auto_generate_transaction_names?
  end

  test "zen mode turns on and back off" do
    user = users(:family_admin)
    sign_in user
    user.update!(preferences: {})

    patch settings_appearance_path, params: { user: { zen_mode: "1" } }
    assert_redirected_to settings_appearance_path
    assert_equal true, user.reload.preferences["zen_mode"]

    patch settings_appearance_path, params: { user: { zen_mode: "0" } }
    assert_equal false, user.reload.preferences["zen_mode"]
  end

  test "saving another appearance setting leaves zen mode and its siblings unchanged" do
    user = users(:family_admin)
    sign_in user
    user.update!(preferences: { "zen_mode" => true, "dashboard_two_column" => true, "disable_modal_click_outside" => true })

    patch settings_appearance_path, params: { user: { show_split_grouped: "0" } }

    prefs = user.reload.preferences
    assert_equal true, prefs["zen_mode"]
    assert_equal true, prefs["dashboard_two_column"]
    assert_equal true, prefs["disable_modal_click_outside"]
    assert_equal false, prefs["show_split_grouped"]
  end

  test "appearance page shows the zen mode toggle in its saved state" do
    user = users(:family_admin)
    sign_in user

    user.update!(preferences: { "zen_mode" => true })
    get settings_appearance_path
    assert_response :success
    assert_select "p", text: I18n.t("settings.appearances.show.zen_mode_toggle_title")
    assert_select "input[type=checkbox][name='user[zen_mode]'][checked]", 1

    user.update!(preferences: { "zen_mode" => false })
    get settings_appearance_path
    assert_select "input[type=checkbox][name='user[zen_mode]']", 1
    assert_select "input[type=checkbox][name='user[zen_mode]'][checked]", 0
  end

  test "zen mode switch takes its name and description from the setting row" do
    sign_in users(:family_admin)

    get settings_appearance_path

    switch = css_select("input#user_zen_mode").first
    assert switch, "zen mode switch not rendered"
    assert switch["aria-labelledby"].present?, "zen mode switch has no aria-labelledby"
    assert switch["aria-describedby"].present?, "zen mode switch has no aria-describedby"
    assert_select "p##{switch['aria-labelledby']}", text: I18n.t("settings.appearances.show.zen_mode_toggle_title")
    assert_select "p##{switch['aria-describedby']}", text: I18n.t("settings.appearances.show.zen_mode_toggle_description")
  end

  private
    def assert_no_selector_for_group_by_date
      assert_select "input#user_transactions_group_by_date", count: 0
    end
end
