require "test_helper"

# The optional madhab choice on the onboarding preferences step.
class Zakat::SignupMadhabTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    ZakatProfile.where(user: @user).delete_all
    sign_in @user
  end

  test "the preferences step offers all five profiles, without needing preview" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    get preferences_onboarding_url

    assert_response :success
    assert_select "select[name=zakat_madhab] option[value]", minimum: 5
    %w[hanafi maliki shafii hanbali contemporary].each do |madhab|
      assert_select "select[name=zakat_madhab] option[value=?]", madhab
    end
  end

  test "choosing a madhab while saving preferences stores an explicit choice" do
    patch user_url(@user), params: { user: { theme: "light", redirect_to: "tools" }, zakat_madhab: "shafii" }

    profile = ZakatProfile.find_by!(user: @user)
    assert_equal "shafii", profile.madhab
    assert profile.explicit_choice?
    assert_equal "light", @user.reload.theme
  end

  test "deciding later saves nothing, and sign-up continues as before" do
    patch user_url(@user), params: { user: { theme: "dark", redirect_to: "tools" }, zakat_madhab: "" }

    assert_redirected_to tools_onboarding_url
    assert_nil ZakatProfile.find_by(user: @user)
  end

  test "an unknown value is ignored" do
    patch user_url(@user), params: { user: { theme: "dark", redirect_to: "tools" }, zakat_madhab: "zahiri" }

    assert_nil ZakatProfile.find_by(user: @user)
  end

  test "a request without the field leaves an existing choice alone" do
    ZakatProfile.create!(user: @user, madhab: "hanbali", madhab_source: "explicit")

    patch user_url(@user), params: { user: { theme: "dark" } }

    assert_equal "hanbali", ZakatProfile.find_by(user: @user).madhab
  end
end
