require "test_helper"

class Fitr::SeasonsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    sign_in @user
    ensure_tailwind_build
  end

  test "redirects users without preview access, even with zakah on" do
    set_preferences("preview_features_enabled" => false, "zakah_enabled" => true)

    get fitr_root_path

    assert_redirected_to root_path
    assert_equal I18n.t("preview.not_enabled"), flash[:alert]
  end

  test "redirects preview users until zakah is turned on" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => false)

    get fitr_root_path

    assert_redirected_to root_path
    assert_equal I18n.t("zakah.not_enabled"), flash[:alert]
  end

  test "shows that Zakat al-Fitr is coming soon, with a way back" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)

    get fitr_root_path

    assert_response :success
    assert_select "h1", text: I18n.t("fitr.seasons.current.title")
    assert_select "p", text: I18n.t("fitr.seasons.current.coming_soon.title")
    assert_select "a[href=?]", zakah_home_path, text: I18n.t("fitr.seasons.current.back")
  end

  private
    def set_preferences(prefs)
      @user.update!(preferences: (@user.preferences || {}).merge(prefs))
    end
end
