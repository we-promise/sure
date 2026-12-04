require "test_helper"

class Zakah::HawlControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    sign_in @user
    ensure_tailwind_build
  end

  test "edit and update redirect users without preview access" do
    set_preferences("preview_features_enabled" => false, "zakah_enabled" => true)

    get edit_zakah_hawl_path
    assert_redirected_to root_path
    assert_equal I18n.t("preview.not_enabled"), flash[:alert]

    patch zakah_hawl_path
    assert_redirected_to root_path
    assert_equal I18n.t("preview.not_enabled"), flash[:alert]
  end

  test "edit and update redirect preview users who have not turned zakah on" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => false)

    get edit_zakah_hawl_path
    assert_redirected_to root_path
    assert_equal I18n.t("zakah.not_enabled"), flash[:alert]

    patch zakah_hawl_path
    assert_redirected_to root_path
    assert_equal I18n.t("zakah.not_enabled"), flash[:alert]
  end

  test "edit in a modal frame leaves the frame for users without preview access" do
    set_preferences("preview_features_enabled" => false, "zakah_enabled" => true)

    get edit_zakah_hawl_path, headers: { "Turbo-Frame" => "modal" }

    assert_leaves_frame I18n.t("preview.not_enabled")
  end

  test "edit in a modal frame leaves the frame for users who have not turned zakah on" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => false)

    get edit_zakah_hawl_path, headers: { "Turbo-Frame" => "modal" }

    assert_leaves_frame I18n.t("zakah.not_enabled")
  end

  test "edit opens the form in the modal" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)

    get edit_zakah_hawl_path, headers: { "Turbo-Frame" => "modal" }

    assert_response :success
    assert_select "turbo-frame#modal", count: 1
    assert_select "turbo-frame#modal dialog form[action=?][data-turbo-frame=_top]", zakah_hawl_path
    assert_select "turbo-frame#modal form input[name=_method][value=patch]"
    assert_select "turbo-frame#modal input[type=date][aria-describedby=zakah_setting_hawl_start_on_help_text]"
    assert_select "turbo-frame#modal p#zakah_setting_hawl_start_on_help_text", text: I18n.t("zakah.hawl.edit.hint")
  end

  test "a direct visit to edit has one modal frame" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)

    get edit_zakah_hawl_path

    assert_response :success
    assert_select "#modal", count: 1
    assert_select "dialog form[action=?]", zakah_hawl_path
  end

  test "edit shows the saved date in a date field" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
    ZakahSetting.create!(user: @user, hawl_start_on: Date.new(2025, 6, 26), hawl_confirmed_at: 1.day.ago)

    get edit_zakah_hawl_path, headers: { "Turbo-Frame" => "modal" }

    assert_select "form input[type=date][name=?][value=?]", "zakah_setting[hawl_start_on]", "2025-06-26"
  end

  test "update saves the date and confirms it, creating the setting once" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)

    assert_difference("ZakahSetting.count", 1) do
      patch zakah_hawl_path, params: { zakah_setting: { hawl_start_on: "2025-06-26" } }
    end

    assert_redirected_to zakah_path
    assert_equal I18n.t("zakah.hawl.update.saved"), flash[:notice]
    setting = @user.reload.zakah_setting
    assert_equal Date.new(2025, 6, 26), setting.hawl_start_on
    assert_in_delta Time.current, setting.hawl_confirmed_at, 1.minute

    assert_no_difference("ZakahSetting.count") do
      patch zakah_hawl_path, params: { zakah_setting: { hawl_start_on: "2025-07-01" } }
    end
    assert_equal Date.new(2025, 7, 1), setting.reload.hawl_start_on
  end

  test "update changes only its own columns, on the current user's setting" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
    setting = ZakahSetting.create!(user: @user)
    other = ZakahSetting.create!(user: users(:family_member), hawl_start_on: Date.new(2024, 1, 1))
    row = ZakahAccountSetting.create!(user: @user, account: accounts(:depository), included: false)

    patch zakah_hawl_path, params: { zakah_setting: { hawl_start_on: "2025-06-26", madhab: "other",
                                                      user_id: users(:family_member).id },
                                     zakah_account_setting: { included: true } }

    assert_redirected_to zakah_path
    assert_equal Date.new(2025, 6, 26), setting.reload.hawl_start_on
    assert_equal "islamweb", setting.madhab
    assert_equal @user, setting.user
    assert_equal Date.new(2024, 1, 1), other.reload.hawl_start_on
    assert_nil other.hawl_confirmed_at
    assert_equal false, row.reload.included
  end

  test "an empty date clears the date and its confirmation" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
    setting = ZakahSetting.create!(user: @user, hawl_start_on: Date.new(2025, 6, 26), hawl_confirmed_at: 1.day.ago)

    patch zakah_hawl_path, params: { zakah_setting: { hawl_start_on: "" } }

    assert_redirected_to zakah_path
    setting.reload
    assert_nil setting.hawl_start_on
    assert_nil setting.hawl_confirmed_at
  end

  test "a malformed date re-renders the form and preserves the saved date and confirmation" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
    start_on = Date.current - 1
    confirmed_at = 1.day.ago.change(usec: 0)
    setting = ZakahSetting.create!(user: @user, hawl_start_on: start_on, hawl_confirmed_at: confirmed_at)

    patch zakah_hawl_path, params: { zakah_setting: { hawl_start_on: "2025-13-45" } }

    assert_response :unprocessable_entity
    error = I18n.t("activerecord.errors.models.zakah_setting.attributes.hawl_start_on.invalid")
    assert_select "dialog form[action=?]", zakah_hawl_path do
      assert_select "p", text: /#{Regexp.escape(error)}/
    end
    assert_equal start_on, setting.reload.hawl_start_on
    assert_equal confirmed_at, setting.hawl_confirmed_at
  end

  test "omitting the date returns a bad request and preserves the saved date and confirmation" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
    start_on = Date.current - 1
    confirmed_at = 1.day.ago.change(usec: 0)
    setting = ZakahSetting.create!(user: @user, hawl_start_on: start_on, hawl_confirmed_at: confirmed_at)

    patch zakah_hawl_path, params: { zakah_setting: { madhab: "islamweb" } }

    assert_response :bad_request
    assert_equal start_on, setting.reload.hawl_start_on
    assert_equal confirmed_at, setting.hawl_confirmed_at
  end

  test "a future date is refused and the form shows why" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)

    patch zakah_hawl_path, params: { zakah_setting: { hawl_start_on: (Date.current + 1).iso8601 } }

    assert_response :unprocessable_entity
    assert_select "dialog form[action=?]", zakah_hawl_path
    assert_select "[role=alert], .text-destructive, dialog", text: /#{Regexp.escape(I18n.t("activerecord.errors.models.zakah_setting.attributes.hawl_start_on.in_future"))}/
    assert_nil @user.reload.zakah_setting&.hawl_start_on
  end

  private
    def assert_leaves_frame(alert)
      assert_response :success
      assert_select "turbo-frame#modal turbo-stream[action=redirect][target=?]", root_path
      assert_equal alert, flash[:alert]
    end

    def set_preferences(prefs)
      @user.update!(preferences: (@user.preferences || {}).merge(prefs))
    end
end
