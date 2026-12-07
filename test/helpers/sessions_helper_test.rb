require "test_helper"

class SessionsHelperTest < ActionView::TestCase
  test "logout form skips Turbo when the session signed in through OIDC" do
    session[:id_token_hint] = "an-id-token"

    assert_equal({ data: { turbo: false } }, logout_form_options)
  end

  test "logout form keeps Turbo for a password session" do
    assert_equal({}, logout_form_options)
  end
end
