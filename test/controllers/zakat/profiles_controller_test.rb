require "test_helper"

class Zakat::ProfilesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    sign_in @user
    ensure_tailwind_build
  end

  test "edit renders defaults before the profile exists" do
    get edit_zakat_profile_url
    assert_response :success
  end

  test "update creates the signed-in user's profile" do
    patch zakat_profile_url, params: { zakat_profile: { madhab: "hanafi", calendar: "gregorian", long_debt_policy: "twelve_months" } }

    assert_redirected_to zakat_url
    profile = @user.reload.zakat_profile
    assert_equal "hanafi", profile.madhab
    assert_equal "gregorian", profile.calendar
    assert_equal BigDecimal("0.02577"), profile.rate
  end

  test "update rejects unknown values" do
    patch zakat_profile_url, params: { zakat_profile: { madhab: "maliki" } }

    assert_response :unprocessable_entity
    assert_nil @user.reload.zakat_profile
  end

  test "a user_id in the params is ignored" do
    other = users(:family_member)

    patch zakat_profile_url, params: { zakat_profile: { madhab: "hanafi", user_id: other.id } }

    assert_nil other.reload.zakat_profile
    assert_equal "hanafi", @user.reload.zakat_profile.madhab
  end
end
