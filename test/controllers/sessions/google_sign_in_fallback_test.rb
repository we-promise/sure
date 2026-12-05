require "test_helper"

class GoogleSignInFallbackTest < ActionDispatch::IntegrationTest
  test "without a Google OAuth client the login page still offers Sign in with Google and explains it" do
    AuthConfig.stubs(:sso_providers).returns([])

    get new_session_path
    assert_response :success
    assert_select "form[method=get][action=?]", new_session_path do
      assert_select "input[type=hidden][name=google_sign_in][value=unavailable]"
      assert_select "button", text: /Sign in with Google/
    end
    assert_no_match I18n.t("sessions.google_sign_in_fallback.unavailable"), response.body

    get new_session_path(google_sign_in: "unavailable")
    assert_response :success
    assert_match I18n.t("sessions.google_sign_in_fallback.unavailable"), response.body
    assert_select "input[type=email]"
  end

  test "with a Google OAuth client only Sure's own Google button is shown" do
    AuthConfig.stubs(:sso_providers).returns([ { id: "google", strategy: "google_oauth2", name: "google_oauth2", label: "Sign in with Google" } ])

    get new_session_path
    assert_response :success
    assert_select "form[action='/auth/google_oauth2']", count: 1
    assert_select "input[name=google_sign_in]", count: 0
  end
end
