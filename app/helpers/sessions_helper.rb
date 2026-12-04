module SessionsHelper
  # Options for the logout `button_to` forms. A session that signed in through
  # OIDC logs out with a redirect to the IdP's end_session_endpoint. Turbo
  # submits forms with fetch(), which cannot move the window to another origin
  # or send the IdP's cookies, so those sessions log out with a full navigation.
  def logout_form_options
    session[:id_token_hint].present? ? { data: { turbo: false } } : {}
  end
end
