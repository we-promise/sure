require "test_helper"

class ZakahHomeControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    sign_in @user
    ensure_tailwind_build
  end

  test "redirects users without preview access, even with zakah on" do
    set_preferences("preview_features_enabled" => false, "zakah_enabled" => true)

    get zakah_home_path

    assert_redirected_to root_path
    assert_equal I18n.t("preview.not_enabled"), flash[:alert]
  end

  test "redirects preview users until zakah is turned on" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => false)

    get zakah_home_path

    assert_redirected_to root_path
    assert_equal I18n.t("zakah.not_enabled"), flash[:alert]
  end

  test "offers Zakat al-Mal and Zakat al-Fitr" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)

    get zakah_home_path

    assert_response :success
    assert_select "h1", text: I18n.t("zakah_home.show.title")
    assert_select "[data-zakah-home-card=mal] a[href=?]", zakah_path, text: I18n.t("zakah_home.show.mal.open")
    assert_select "[data-zakah-home-card=fitr] a[href=?]", fitr_root_path, text: I18n.t("zakah_home.show.fitr.open")
    assert_select "[data-breadcrumbs]" do
      assert_select "a[href=?]", root_path, text: I18n.t("breadcrumbs.home")
      assert_select "span", text: I18n.t("breadcrumbs.zakah")
    end
  end

  test "the nav's Zakah entry opens this screen" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)

    get zakah_home_path

    assert_select "nav > ul > li > a[href=?]", zakah_home_path do
      assert_select "p", text: I18n.t("layouts.application.nav.zakah")
    end
  end

  private
    def set_preferences(prefs)
      @user.update!(preferences: (@user.preferences || {}).merge(prefs))
    end
end
