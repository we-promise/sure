require "test_helper"

class ZakahControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    sign_in @user
    ensure_tailwind_build
  end

  test "redirects users without preview access, even with zakah on" do
    set_preferences("preview_features_enabled" => false, "zakah_enabled" => true)

    get zakah_path

    assert_redirected_to root_path
    assert_equal I18n.t("preview.not_enabled"), flash[:alert]
  end

  test "the preview gate runs before the zakah gate" do
    set_preferences("preview_features_enabled" => false, "zakah_enabled" => false)

    get zakah_path

    assert_redirected_to root_path
    assert_equal I18n.t("preview.not_enabled"), flash[:alert]
  end

  test "redirects preview users who have not turned zakah on" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => false)

    get zakah_path

    assert_redirected_to root_path
    assert_equal I18n.t("zakah.not_enabled"), flash[:alert]
  end

  test "renders the empty page for preview users with zakah on" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)

    get zakah_path

    assert_response :success
    assert_select "h1", text: I18n.t("zakah.show.title")
    assert_select "header span[title=?]", I18n.t("shared.preview")
    assert_includes response.body, I18n.t("zakah.show.placeholder")
  end

  test "the nav has no Zakah entry without preview access" do
    set_preferences("preview_features_enabled" => false, "zakah_enabled" => true)

    get root_path

    assert_response :success
    assert_select "a[href=?]", zakah_path, count: 0
  end

  test "the nav has no Zakah entry until zakah is turned on" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => false)

    get root_path

    assert_response :success
    assert_select "a[href=?]", zakah_path, count: 0
  end

  test "the nav shows Zakah under Portfolio, desktop only, with the preview dot" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)

    get root_path

    assert_response :success
    desktop = css_select("nav > ul > li > a").map { |link| link["href"] }
    assert_includes desktop.each_cons(2).to_a, [ portfolio_path, zakah_path ]
    assert_select "nav > ul > li > a[href=?]", zakah_path do
      assert_select "p", text: I18n.t("layouts.application.nav.zakah")
      assert_select "span[role=img][title=?]", I18n.t("shared.preview")
    end
    assert_select "nav[data-viewport-target=bottomNav] a[href=?]", zakah_path, count: 0
  end

  private
    def set_preferences(prefs)
      @user.update!(preferences: (@user.preferences || {}).merge(prefs))
    end
end
