require "test_helper"

class SessionsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)

    # Ensure the shared OAuth application exists
    Doorkeeper::Application.find_or_create_by!(name: "Sure Mobile") do |app|
      app.redirect_uri = "sureapp://oauth/callback"
      app.scopes = "read_write"
      app.confidential = false
    end

    # Clear the memoized class variable so it picks up the test record
    MobileDevice.instance_variable_set(:@shared_oauth_application, nil)
  end

  teardown do
    # Clear OmniAuth mock auth after each test
    OmniAuth.config.mock_auth[:openid_connect] = nil
  end

  def with_origin_check
    original = ActionController::Base.allow_forgery_protection
    ActionController::Base.allow_forgery_protection = true
    yield
  ensure
    ActionController::Base.allow_forgery_protection = original
  end

  def with_codespaces_origin_check(&block)
    with_env_overrides(
      CODESPACES: "true",
      GITHUB_CODESPACES_PORT_FORWARDING_DOMAIN: "app.github.dev",
      CODESPACE_NAME: "shiny-guide-6vj6x5qpjf5wpv",
      PORT: "3000"
    ) do
      Rails.env.stubs(:development?).returns(true)
      host! "shiny-guide-6vj6x5qpjf5wpv-3000.app.github.dev"
      https!
      with_origin_check(&block)
    end
  end

  def stub_provider(name)
    ProviderLoader.stubs(:load_providers).returns([
      { name: name, strategy: "openid_connect", issuer: "https://idp.example", label: "IdP" }
    ])
  end

  def stub_discovery(end_session_endpoint)
    body = { "end_session_endpoint" => end_session_endpoint }.to_json
    response = OpenStruct.new(success?: true, body: body)
    connection = mock
    connection.stubs(:get).returns(response)
    Faraday.stubs(:new).returns(connection)
  end

  # Runs the browser half of desktop SSO and returns the minted code with its PKCE verifier.
  def mint_desktop_sso_code
    verifier = SecureRandom.hex(32)
    challenge = Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false)
    oidc_identity = oidc_identities(:bob_google)

    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "openid_connect", strategy: "openid_connect", label: "Google" }
    ])
    setup_omniauth_mock(provider: oidc_identity.provider, uid: oidc_identity.uid, email: @user.email, name: "Bob Dylan")

    get "/auth/desktop/openid_connect", params: { code_challenge: challenge }
    get "/auth/openid_connect/callback"
    code = Rack::Utils.parse_query(URI.parse(@response.redirect_url).query)["code"]
    assert code.present?
    [ code, verifier ]
  end

  # Build authenticated claims that exercise provider and issuer checks in callbacks.
  def setup_omniauth_mock(provider:, uid:, email:, name:, first_name: nil, last_name: nil, email_verified: nil, raw_info: nil, issuer: "https://test.example.com", id_token: nil)
    OmniAuth.config.mock_auth[:openid_connect] = OmniAuth::AuthHash.new({
      provider: provider,
      uid: uid,
      info: {
        email: email,
        email_verified: email_verified,
        name: name,
        first_name: first_name,
        last_name: last_name
      }.compact,
      extra: { raw_info: { iss: issuer }.merge(raw_info || {}) },
      credentials: id_token ? { id_token: id_token } : {}
    })
  end

  test "codespaces accepts its localhost preview origin with a valid CSRF token" do
    with_codespaces_origin_check do
      get new_session_url
      token = css_select("input[name=authenticity_token]").first["value"]

      post sessions_url,
        params: { email: @user.email, password: user_password_test, authenticity_token: token },
        headers: { "Origin" => "https://localhost:3000" }

      assert_redirected_to root_url
      assert Session.exists?(user_id: @user.id)
    end
  end

  test "codespaces still requires a valid CSRF token" do
    with_codespaces_origin_check do
      post sessions_url,
        params: { email: @user.email, password: user_password_test },
        headers: { "Origin" => "https://localhost:3000" }

      assert_response :unprocessable_content
    end
  end

  test "codespaces still rejects unrelated origins" do
    with_codespaces_origin_check do
      get new_session_url
      token = css_select("input[name=authenticity_token]").first["value"]

      post sessions_url,
        params: { email: @user.email, password: user_password_test, authenticity_token: token },
        headers: { "Origin" => "https://attacker.example" }

      assert_response :unprocessable_content
    end
  end

  test "codespaces rejects a mismatched forwarded host with a valid CSRF token" do
    with_codespaces_origin_check do
      host! "other-codespace-3000.app.github.dev"
      get new_session_url
      token = css_select("input[name=authenticity_token]").first["value"]

      post sessions_url,
        params: { email: @user.email, password: user_password_test, authenticity_token: token },
        headers: { "Origin" => "https://localhost:3000" }

      assert_response :unprocessable_content
    end
  end

  test "codespaces rejects a mismatched localhost port with a valid CSRF token" do
    with_codespaces_origin_check do
      get new_session_url
      token = css_select("input[name=authenticity_token]").first["value"]

      post sessions_url,
        params: { email: @user.email, password: user_password_test, authenticity_token: token },
        headers: { "Origin" => "https://localhost:3001" }

      assert_response :unprocessable_content
    end
  end

  test "ordinary local development keeps standard same-origin validation" do
    Rails.env.stubs(:development?).returns(true)

    with_origin_check do
      host! "localhost:3000"
      get new_session_url
      token = css_select("input[name=authenticity_token]").first["value"]

      post sessions_url,
        params: { email: @user.email, password: user_password_test, authenticity_token: token },
        headers: { "Origin" => "http://localhost:3000" }

      assert_redirected_to root_url
    end
  end

  test "login page" do
    get new_session_url
    assert_response :success
  end

  test "login page offers passkey sign-in" do
    AuthConfig.stubs(:passkey_login_enabled?).returns(true)

    get new_session_url

    assert_response :success
    assert_select "button", text: I18n.t("sessions.new.passkey_button")
    assert_select "[data-webauthn-authentication-conditional-value='true']"
    assert_select "[data-webauthn-authentication-unsupported-message-value=?]", I18n.t("sessions.new.passkey_unsupported")
    assert_select "[data-webauthn-authentication-error-fallback-value=?]", I18n.t("passkey_sessions.invalid_credential")
    # Browsers only surface passkeys from autofill when the field carries the
    # "webauthn" token.
    assert_select "input[type=email][autocomplete='username webauthn']"
  end

  test "login page hides passkey sign-in when disabled" do
    AuthConfig.stubs(:passkey_login_enabled?).returns(false)

    get new_session_url

    assert_response :success
    assert_select "button", text: I18n.t("sessions.new.passkey_button"), count: 0
    assert_select "input[type=email][autocomplete='email']"
  end

  test "can sign in" do
    sign_in @user
    assert_redirected_to root_url
    assert Session.exists?(user_id: @user.id)

    get root_url
    assert_response :success
  end

  test "password sign-in leaves a pending invitation for the user's address unaccepted" do
    invitation = Invitation.create!(
      email: "invitee-before-signup@example.com",
      role: "member",
      family: @user.family,
      inviter: @user
    )
    invitation.update_columns(email: @user.email)

    get new_session_url(invitation: invitation.token)
    post sessions_url, params: { email: @user.email, password: user_password_test }

    assert_redirected_to root_url
    assert_nil invitation.reload.accepted_at
    assert_equal "admin", @user.reload.role
  end

  test "does not issue a session when user is deleted before row locking" do
    @user.stubs(:with_lock).raises(ActiveRecord::RecordNotFound)
    User.stubs(:authenticate_by_email).returns(@user)

    assert_no_difference("Session.count") do
      post sessions_url, params: { email: @user.email, password: user_password_test }
    end

    assert_redirected_to new_session_url
    assert cookies[:session_token].blank?
  end

  test "ambiguous email does not start a web session" do
    skip "Encryption not configured" unless User.encryption_ready?

    email = store_legacy_plaintext_email(users(:empty), @user.email)
    assert_no_difference "Session.count" do
      post sessions_url, params: { email: email, password: user_password_test }
    end
    assert_response :unprocessable_entity
    assert_equal "Invalid email or password.", flash[:alert]
  end

  test "signs in a user whose email row is still legacy plaintext" do
    email = store_legacy_plaintext_email(@user)

    post sessions_url, params: { email: email.upcase, password: user_password_test }

    assert_redirected_to root_url
    assert Session.exists?(user_id: @user.id)
  end

  test "rejects a bad password for a user whose email row is still legacy plaintext" do
    email = store_legacy_plaintext_email(@user)

    assert_no_difference "Session.count" do
      post sessions_url, params: { email: email, password: "bad" }
    end

    assert_response :unprocessable_entity
  end

  test "fails to sign in with bad password" do
    post sessions_url, params: { email: @user.email, password: "bad" }
    assert_response :unprocessable_entity
    assert_equal "Invalid email or password.", flash[:alert]
  end

  test "rejects fresh login for a deactivated user even with correct password" do
    # @user (family_admin) has a pre-existing fixture session (sessions.yml),
    # unrelated to this login attempt — clear it so the later assertion
    # actually proves no *new* session was created.
    @user.sessions.destroy_all

    # update_column bypasses the deactivation business rules (e.g. an admin
    # can't self-deactivate while other family members exist) since we're
    # testing the auth-layer guard, not User#deactivate itself.
    @user.update_column(:active, false)

    post sessions_url, params: { email: @user.email, password: user_password_test }

    assert_response :unprocessable_entity
    assert_equal "This account has been deactivated. Please contact an administrator.", flash[:alert]
    assert_not Session.exists?(user_id: @user.id)
  end

  test "an existing session stops working once the user is deactivated" do
    @user.sessions.destroy_all # Clean up the fixture session so the count below is exact
    sign_in @user
    assert Session.exists?(user_id: @user.id)

    @user.update_column(:active, false)

    get root_url
    assert_redirected_to new_session_path
    assert_not Session.exists?(user_id: @user.id), "stale session should be destroyed, not just skipped"
  end

  test "redirects when local login is disabled" do
    AuthConfig.stubs(:local_login_enabled?).returns(false)
    AuthConfig.stubs(:local_admin_override_enabled?).returns(false)

    post sessions_url, params: { email: @user.email, password: user_password_test }

    assert_redirected_to new_session_path
    assert_equal "Local password login is disabled. Please use single sign-on.", flash[:alert]
  end

  test "allows super admin local login when override enabled" do
    super_admin = users(:sure_support_staff)

    AuthConfig.stubs(:local_login_enabled?).returns(false)
    AuthConfig.stubs(:local_admin_override_enabled?).returns(true)

    post sessions_url, params: { email: super_admin.email, password: user_password_test }

    assert_redirected_to root_path
    assert Session.exists?(user_id: super_admin.id)
  end

  test "allows the super admin override for a user whose email row is still legacy plaintext" do
    super_admin = users(:sure_support_staff)
    email = store_legacy_plaintext_email(super_admin)

    AuthConfig.stubs(:local_login_enabled?).returns(false)
    AuthConfig.stubs(:local_admin_override_enabled?).returns(true)

    post sessions_url, params: { email: email, password: user_password_test }

    assert_redirected_to root_path
    assert Session.exists?(user_id: super_admin.id)
  end

  test "shows invalid credentials for super admin when override enabled but password is wrong" do
    super_admin = users(:sure_support_staff)

    AuthConfig.stubs(:local_login_enabled?).returns(false)
    AuthConfig.stubs(:local_admin_override_enabled?).returns(true)

    post sessions_url, params: { email: super_admin.email, password: "bad" }

    assert_response :unprocessable_entity
    assert_equal "Invalid email or password.", flash[:alert]
  end

  test "blocks non-super-admin local login when override enabled" do
    AuthConfig.stubs(:local_login_enabled?).returns(false)
    AuthConfig.stubs(:local_admin_override_enabled?).returns(true)

    post sessions_url, params: { email: @user.email, password: user_password_test }

    assert_redirected_to new_session_path
    assert_equal "Local password login is disabled. Please use single sign-on.", flash[:alert]
  end

  test "hides the sign-up tab when local signup is disabled" do
    AuthConfig.stubs(:local_signup_enabled?).returns(false)
    AuthConfig.stubs(:sso_providers).returns([
      { id: "oidc", strategy: "openid_connect", name: "openid_connect", label: "Sign in with Keycloak", icon: "key" }
    ])

    get new_session_path
    assert_response :success
    assert_no_match(/Create account/, @response.body)
  end

  test "renders multiple SSO provider buttons" do
    AuthConfig.stubs(:local_login_form_visible?).returns(true)
    AuthConfig.stubs(:password_features_enabled?).returns(true)
    AuthConfig.stubs(:sso_providers).returns([
      { id: "oidc", strategy: "openid_connect", name: "openid_connect", label: "Sign in with Keycloak", icon: "key", issuer: "https://test.example.com" },
      { id: "google", strategy: "google_oauth2", name: "google_oauth2", label: "Sign in with Google", icon: "google" }
    ])

    get new_session_path
    assert_response :success

    # Generic OIDC button
    assert_match %r{/auth/openid_connect}, @response.body
    assert_match /Sign in with Keycloak/, @response.body

    # Google-branded button — DS outline button carrying Google's official
    # multi-color "G" mark (one of its brand hexes proves the inline SVG rendered).
    assert_match %r{/auth/google_oauth2}, @response.body
    assert_match /#4285F4/i, @response.body
    assert_match /Sign in with Google/, @response.body
  end

  test "can sign out" do
    sign_in @user
    session_record = @user.sessions.last

    delete session_url(session_record)
    assert_redirected_to new_session_path
    assert_equal "You have signed out successfully.", flash[:notice]

    # Verify session is destroyed
    assert_nil Session.find_by(id: session_record.id)
  end

  test "rejects a deactivated MFA-enabled user before starting the MFA challenge" do
    @user.setup_mfa!
    @user.enable_mfa!
    @user.sessions.destroy_all
    @user.update_column(:active, false)

    post sessions_path, params: { email: @user.email, password: user_password_test }

    assert_response :unprocessable_entity
    assert_equal "This account has been deactivated. Please contact an administrator.", flash[:alert]
    assert_nil session[:mfa_user_id]
    assert_not Session.exists?(user_id: @user.id)
  end

  test "redirects to MFA verification when MFA enabled" do
    @user.setup_mfa!
    @user.enable_mfa!
    @user.sessions.destroy_all # Clean up any existing sessions

    post sessions_path, params: { email: @user.email, password: user_password_test }

    assert_redirected_to verify_mfa_path
    assert_equal @user.id, session[:mfa_user_id]
    assert_not Session.exists?(user_id: @user.id)
  end

  # OIDC Authentication Tests
  test "authenticates with existing OIDC identity" do
    oidc_identity = oidc_identities(:bob_google)

    # Set up OmniAuth mock
    setup_omniauth_mock(
      provider: oidc_identity.provider,
      uid: oidc_identity.uid,
      email: @user.email,
      name: "Bob Dylan",
      first_name: "Bob",
      last_name: "Dylan"
    )

    get "/auth/openid_connect/callback"

    assert_redirected_to root_path
    assert Session.exists?(user_id: @user.id)
  end

  test "rejects existing OIDC identity when provider issuer has changed" do
    oidc_identity = oidc_identities(:bob_google)
    oidc_identity.update!(issuer: "https://old-idp.example")
    AuthConfig.stubs(:sso_providers).returns([
      { name: oidc_identity.provider, issuer: "https://new-idp.example" }
    ])
    @user.sessions.destroy_all

    setup_omniauth_mock(
      provider: oidc_identity.provider,
      uid: oidc_identity.uid,
      email: @user.email,
      name: "Changed by the new issuer",
      issuer: "https://new-idp.example"
    )
    last_authenticated_at = oidc_identity.last_authenticated_at
    identity_info = oidc_identity.info

    assert_difference -> { SsoAuditLog.by_event("login_failed").count }, 1 do
      assert_no_difference -> { SsoAuditLog.by_event("login").count } do
        get "/auth/openid_connect/callback"
      end
    end

    assert_redirected_to new_session_path
    assert_not Session.exists?(user_id: @user.id)
    assert_equal last_authenticated_at, oidc_identity.reload.last_authenticated_at
    assert_equal identity_info, oidc_identity.info
    assert_equal "issuer_mismatch", SsoAuditLog.by_event("login_failed").order(:created_at).last.metadata.fetch("reason")
  end

  test "rejects existing OIDC identity when provider is no longer configured" do
    oidc_identity = oidc_identities(:bob_google)
    oidc_identity.update!(issuer: nil)
    # The callback strategy was registered at boot, but the live provider list
    # no longer includes it after an administrator disables the DB provider.
    AuthConfig.stubs(:sso_providers).returns([])
    @user.sessions.destroy_all

    setup_omniauth_mock(
      provider: oidc_identity.provider,
      uid: oidc_identity.uid,
      email: @user.email,
      name: "Disabled provider login"
    )

    assert_difference -> { SsoAuditLog.by_event("login_failed").count }, 1 do
      assert_no_difference -> { SsoAuditLog.by_event("login").count } do
        get "/auth/openid_connect/callback"
      end
    end

    assert_redirected_to new_session_path
    assert_not Session.exists?(user_id: @user.id)
    assert_equal "provider_not_configured", SsoAuditLog.by_event("login_failed").order(:created_at).last.metadata.fetch("reason")
  end

  test "rejects new OIDC authentication when provider is no longer configured" do
    AuthConfig.stubs(:sso_providers).returns([])
    @user.sessions.destroy_all

    setup_omniauth_mock(
      provider: "openid_connect",
      uid: "unconfigured-uid",
      email: @user.email,
      name: "Unconfigured provider"
    )

    assert_difference -> { SsoAuditLog.by_event("login_failed").count }, 1 do
      assert_no_difference [ "OidcIdentity.count", "Session.count" ] do
        get "/auth/openid_connect/callback"
      end
    end

    assert_redirected_to new_session_path
    assert_nil session[:pending_oidc_auth]
    assert_equal "provider_not_configured", SsoAuditLog.by_event("login_failed").order(:created_at).last.metadata.fetch("reason")
  end

  test "routes a legacy OIDC identity without issuer through password verification" do
    oidc_identity = oidc_identities(:bob_google)
    oidc_identity.update!(issuer: nil)
    AuthConfig.stubs(:sso_providers).returns([
      { name: oidc_identity.provider, strategy: "openid_connect", issuer: "https://test.example.com" }
    ])
    @user.sessions.destroy_all

    setup_omniauth_mock(
      provider: oidc_identity.provider,
      uid: oidc_identity.uid,
      email: @user.email,
      name: "Bob Dylan"
    )

    assert_no_difference "Session.count" do
      assert_no_difference -> { SsoAuditLog.by_event("login").count } do
        get "/auth/openid_connect/callback"
      end
    end

    assert_redirected_to link_oidc_account_path
    assert session[:pending_oidc_legacy_relink]
    assert_equal "https://test.example.com", session[:pending_oidc_auth].fetch("issuer")
  end

  test "an issuerless SSO-only identity requires administrator recovery" do
    identity = oidc_identities(:sso_only_identity)
    identity.update!(issuer: nil)
    identity.user.sessions.destroy_all
    setup_omniauth_mock(
      provider: identity.provider, uid: identity.uid,
      email: identity.user.email, name: identity.user.display_name
    )

    assert_no_difference [ "Session.count", -> { SsoAuditLog.by_event("login").count } ] do
      get "/auth/openid_connect/callback"
    end

    assert_redirected_to link_oidc_account_path
    assert session[:pending_oidc_legacy_relink]
    assert_equal I18n.t("sessions.openid_connect.legacy_issuer_relink_required"), flash[:alert]
    assert_nil identity.reload.issuer
    assert_not identity.user.has_local_password?
  end

  test "a fresh OIDC sign-in clears an abandoned legacy relink" do
    legacy_identity = oidc_identities(:bob_google)
    legacy_identity.update!(issuer: nil)
    @user.sessions.destroy_all
    setup_omniauth_mock(
      provider: legacy_identity.provider, uid: legacy_identity.uid,
      email: @user.email, name: "Bob Dylan"
    )
    get "/auth/openid_connect/callback"
    assert session[:pending_oidc_legacy_relink]

    user = users(:new_email)
    setup_omniauth_mock(
      provider: legacy_identity.provider, uid: "fresh-identity-after-legacy",
      email: user.email, name: "New User"
    )
    get "/auth/openid_connect/callback"

    assert_redirected_to link_oidc_account_path
    assert_nil session[:pending_oidc_legacy_relink]
    assert_equal "fresh-identity-after-legacy", session[:pending_oidc_auth].fetch("uid")

    post create_link_oidc_account_path, params: { email: user.email, password: user_password_test }

    assert_redirected_to root_path
    assert_equal user.id, OidcIdentity.find_by!(uid: "fresh-identity-after-legacy").user_id
    assert_nil legacy_identity.reload.issuer
  end

  test "rejects an SSO identity that an administrator permanently removed" do
    oidc_identity = oidc_identities(:bob_google)
    SsoIdentityBlock.block_all!(OidcIdentity.where(id: oidc_identity.id), identity_label: @user.email)
    @user.sessions.destroy_all

    setup_omniauth_mock(
      provider: oidc_identity.provider,
      uid: oidc_identity.uid,
      email: @user.email,
      name: "Bob Dylan"
    )

    assert_difference -> { SsoAuditLog.by_event("login_failed").count }, 1 do
      get "/auth/openid_connect/callback"
    end

    assert_redirected_to new_session_path
    assert_not Session.exists?(user_id: @user.id)
    assert_equal "removed_identity", SsoAuditLog.by_event("login_failed").order(:created_at).last.metadata.fetch("reason")
  end

  test "rejects OIDC login for a deactivated user" do
    oidc_identity = oidc_identities(:bob_google)
    @user.sessions.destroy_all # Clear the fixture session so the later assertion is exact
    @user.update_column(:active, false)

    setup_omniauth_mock(
      provider: oidc_identity.provider,
      uid: oidc_identity.uid,
      email: @user.email,
      name: "Bob Dylan"
    )

    get "/auth/openid_connect/callback"

    assert_redirected_to new_session_path
    assert_not Session.exists?(user_id: @user.id)
  end

  test "redirects to MFA when user has MFA and uses OIDC" do
    @user.setup_mfa!
    @user.enable_mfa!
    @user.sessions.destroy_all
    oidc_identity = oidc_identities(:bob_google)

    # Set up OmniAuth mock
    setup_omniauth_mock(
      provider: oidc_identity.provider,
      uid: oidc_identity.uid,
      email: @user.email,
      name: "Bob Dylan"
    )

    get "/auth/openid_connect/callback"

    assert_redirected_to verify_mfa_path
    assert_equal @user.id, session[:mfa_user_id]
    assert_not Session.exists?(user_id: @user.id)
  end

  test "redirects to account linking when no OIDC identity exists" do
    # Use an existing user's email who doesn't have OIDC linked yet
    user_without_oidc = users(:new_email)

    # Set up OmniAuth mock
    setup_omniauth_mock(
      provider: "openid_connect",
      uid: "new-uid-99999",
      email: user_without_oidc.email,
      name: "New User"
    )

    get "/auth/openid_connect/callback"

    assert_redirected_to link_oidc_account_path
    assert_equal "https://test.example.com", session[:pending_oidc_auth].fetch("issuer")

    # Follow redirect to verify session data is accessible
    follow_redirect!
    assert_response :success

    # Verify the session has the pending auth data by checking page content
    assert_select "p", text: /To link your openid_connect account/
  end

  test "handles missing auth data gracefully" do
    # Set up mock with invalid/incomplete auth to simulate failure
    OmniAuth.config.mock_auth[:openid_connect] = OmniAuth::AuthHash.new({
      provider: nil,
      uid: nil
    })

    get "/auth/openid_connect/callback"

    assert_redirected_to new_session_path
    assert_equal "Could not authenticate via OpenID Connect.", flash[:alert]
  end

  # ── Mobile SSO: mobile_sso_start ──

  test "mobile_sso_start renders auto-submit form for valid provider" do
    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "google_oauth2", strategy: "google_oauth2", label: "Google" }
    ])

    get "/auth/mobile/google_oauth2", params: {
      device_id: "test-device-123",
      device_name: "Pixel 8",
      device_type: "android",
      os_version: "14",
      app_version: "1.0.0"
    }

    assert_response :success
    assert_match %r{action="/auth/google_oauth2"}, @response.body
    assert_match %r{method="post"}, @response.body
    assert_match /authenticity_token/, @response.body
  end

  test "mobile_sso_start stores device info in session" do
    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "google_oauth2", strategy: "google_oauth2", label: "Google" }
    ])

    get "/auth/mobile/google_oauth2", params: {
      device_id: "test-device-123",
      device_name: "Pixel 8",
      device_type: "android",
      os_version: "14",
      app_version: "1.0.0"
    }

    assert_equal "test-device-123", session[:mobile_sso][:device_id]
    assert_equal "Pixel 8", session[:mobile_sso][:device_name]
    assert_equal "android", session[:mobile_sso][:device_type]
    assert_equal "14", session[:mobile_sso][:os_version]
    assert_equal "1.0.0", session[:mobile_sso][:app_version]
  end

  test "mobile_sso_start redirects with error for invalid provider" do
    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "google_oauth2", strategy: "google_oauth2", label: "Google" }
    ])

    get "/auth/mobile/unknown_provider", params: {
      device_id: "test-device-123",
      device_name: "Pixel 8",
      device_type: "android"
    }

    assert_redirected_to %r{\Asureapp://oauth/callback\?error=invalid_provider}
  end

  test "mobile_sso_start redirects with error when device_id is missing" do
    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "google_oauth2", strategy: "google_oauth2", label: "Google" }
    ])

    get "/auth/mobile/google_oauth2", params: {
      device_name: "Pixel 8",
      device_type: "android"
    }

    assert_redirected_to %r{\Asureapp://oauth/callback\?error=missing_device_info}
  end

  test "mobile_sso_start redirects with error when device_name is missing" do
    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "google_oauth2", strategy: "google_oauth2", label: "Google" }
    ])

    get "/auth/mobile/google_oauth2", params: {
      device_id: "test-device-123",
      device_type: "android"
    }

    assert_redirected_to %r{\Asureapp://oauth/callback\?error=missing_device_info}
  end

  test "mobile_sso_start redirects with error when device_type is missing" do
    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "google_oauth2", strategy: "google_oauth2", label: "Google" }
    ])

    get "/auth/mobile/google_oauth2", params: {
      device_id: "test-device-123",
      device_name: "Pixel 8"
    }

    assert_redirected_to %r{\Asureapp://oauth/callback\?error=missing_device_info}
  end

  # ── Mobile SSO: openid_connect callback with mobile_sso session ──

  test "mobile SSO issues Doorkeeper tokens for linked user" do
    # Test environment uses null_store; swap in a memory store so the
    # authorization code round-trip (write in controller, read in sso_exchange) works.
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new

    oidc_identity = oidc_identities(:bob_google)

    setup_omniauth_mock(
      provider: oidc_identity.provider,
      uid: oidc_identity.uid,
      email: @user.email,
      name: "Bob Dylan",
      first_name: "Bob",
      last_name: "Dylan"
    )

    # Simulate mobile_sso session data (would be set by mobile_sso_start)
    post sessions_path, params: { email: @user.email, password: user_password_test }
    delete session_url(@user.sessions.last)

    # We need to set the session directly via a custom approach:
    # Hit mobile_sso_start first, then trigger the OIDC callback
    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "openid_connect", strategy: "openid_connect", label: "Google" }
    ])

    get "/auth/mobile/openid_connect", params: {
      device_id: "flutter-device-001",
      device_name: "Pixel 8",
      device_type: "android",
      os_version: "14",
      app_version: "1.0.0"
    }

    assert_response :success

    # Now trigger the OIDC callback — session[:mobile_sso] is set from the previous request
    get "/auth/openid_connect/callback"

    assert_response :redirect
    redirect_url = @response.redirect_url

    assert redirect_url.start_with?("sureapp://oauth/callback?"), "Expected redirect to sureapp:// but got #{redirect_url}"

    uri = URI.parse(redirect_url)
    callback_params = Rack::Utils.parse_query(uri.query)

    assert callback_params["code"].present?, "Expected authorization code in callback"

    # Exchange the authorization code for tokens via the API (as the mobile app would)
    post "/api/v1/auth/sso_exchange", params: { code: callback_params["code"] }, as: :json

    assert_response :success
    token_data = JSON.parse(@response.body)

    assert token_data["access_token"].present?, "Expected access_token in response"
    assert token_data["refresh_token"].present?, "Expected refresh_token in response"
    assert_equal "Bearer", token_data["token_type"]
    assert_equal 30.days.to_i, token_data["expires_in"]
    assert_equal @user.id, token_data["user"]["id"]
    assert_equal @user.email, token_data["user"]["email"]
    assert_equal @user.first_name, token_data["user"]["first_name"]
    assert_equal @user.last_name, token_data["user"]["last_name"]
  ensure
    Rails.cache = original_cache
  end

  test "mobile SSO creates a MobileDevice record" do
    oidc_identity = oidc_identities(:bob_google)

    setup_omniauth_mock(
      provider: oidc_identity.provider,
      uid: oidc_identity.uid,
      email: @user.email,
      name: "Bob Dylan"
    )

    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "openid_connect", strategy: "openid_connect", label: "Google" }
    ])

    get "/auth/mobile/openid_connect", params: {
      device_id: "flutter-device-002",
      device_name: "iPhone 15",
      device_type: "ios",
      os_version: "17.2",
      app_version: "1.0.0"
    }

    assert_difference "MobileDevice.count", 1 do
      get "/auth/openid_connect/callback"
    end

    device = @user.mobile_devices.find_by(device_id: "flutter-device-002")
    assert device.present?, "Expected MobileDevice to be created"
    assert_equal "iPhone 15", device.device_name
    assert_equal "ios", device.device_type
    assert_equal "17.2", device.os_version
    assert_equal "1.0.0", device.app_version
  end

  test "mobile SSO uses the shared OAuth application" do
    oidc_identity = oidc_identities(:bob_google)

    setup_omniauth_mock(
      provider: oidc_identity.provider,
      uid: oidc_identity.uid,
      email: @user.email,
      name: "Bob Dylan"
    )

    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "openid_connect", strategy: "openid_connect", label: "Google" }
    ])

    get "/auth/mobile/openid_connect", params: {
      device_id: "flutter-device-003",
      device_name: "Pixel 8",
      device_type: "android"
    }

    assert_no_difference "Doorkeeper::Application.count" do
      get "/auth/openid_connect/callback"
    end

    device = @user.mobile_devices.find_by(device_id: "flutter-device-003")
    assert device.active_tokens.any?, "Expected device to have active tokens via shared app"
  end

  test "mobile SSO revokes previous tokens for existing device" do
    oidc_identity = oidc_identities(:bob_google)

    setup_omniauth_mock(
      provider: oidc_identity.provider,
      uid: oidc_identity.uid,
      email: @user.email,
      name: "Bob Dylan"
    )

    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "openid_connect", strategy: "openid_connect", label: "Google" }
    ])

    # First login — creates device and token
    get "/auth/mobile/openid_connect", params: {
      device_id: "flutter-device-004",
      device_name: "Pixel 8",
      device_type: "android"
    }
    get "/auth/openid_connect/callback"

    device = @user.mobile_devices.find_by(device_id: "flutter-device-004")
    first_token = Doorkeeper::AccessToken.where(
      mobile_device_id: device.id,
      resource_owner_id: @user.id,
      revoked_at: nil
    ).last

    assert first_token.present?, "Expected first access token"

    # Second login with same device — should revoke old token
    setup_omniauth_mock(
      provider: oidc_identity.provider,
      uid: oidc_identity.uid,
      email: @user.email,
      name: "Bob Dylan"
    )

    get "/auth/mobile/openid_connect", params: {
      device_id: "flutter-device-004",
      device_name: "Pixel 8",
      device_type: "android"
    }
    get "/auth/openid_connect/callback"

    first_token.reload
    assert first_token.revoked_at.present?, "Expected first token to be revoked"
  end

  test "mobile SSO rejects a user deactivated between the initial check and token issuance" do
    oidc_identity = oidc_identities(:bob_google)

    setup_omniauth_mock(
      provider: oidc_identity.provider,
      uid: oidc_identity.uid,
      email: @user.email,
      name: "Bob Dylan"
    )

    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "openid_connect", strategy: "openid_connect", label: "Google" }
    ])

    get "/auth/mobile/openid_connect", params: {
      device_id: "flutter-device-011",
      device_name: "Pixel 8",
      device_type: "android"
    }

    # Simulate deactivation landing after openid_connect's initial active?
    # check but before handle_mobile_sso_callback actually mints a token —
    # SsoAuditLog.log_login! runs in that window in the real flow, so hook
    # the deactivation there.
    SsoAuditLog.stubs(:log_login!).with do |**kwargs|
      kwargs[:user].update_column(:active, false)
      true
    end

    assert_no_difference [ "Doorkeeper::AccessToken.count", "MobileDevice.count" ] do
      get "/auth/openid_connect/callback"
    end

    redirect_url = @response.redirect_url
    params = Rack::Utils.parse_query(URI.parse(redirect_url).query)
    assert_equal "account_deactivated", params["error"]
    assert_nil session[:mobile_sso], "Expected mobile_sso session to be cleared"
  end

  test "mobile SSO rejects a user purged between the initial check and token issuance" do
    oidc_identity = oidc_identities(:bob_google)

    setup_omniauth_mock(
      provider: oidc_identity.provider,
      uid: oidc_identity.uid,
      email: @user.email,
      name: "Bob Dylan"
    )

    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "openid_connect", strategy: "openid_connect", label: "Google" }
    ])

    get "/auth/mobile/openid_connect", params: {
      device_id: "flutter-device-012",
      device_name: "Pixel 8",
      device_type: "android"
    }

    # Same window as the deactivation race above, but the row disappears
    # entirely (async purge) instead of merely flipping active: false — the
    # reload fast-path must treat RecordNotFound the same as inactive rather
    # than letting it fall through to StoreLocation's generic 404.
    SsoAuditLog.stubs(:log_login!).with do |**kwargs|
      kwargs[:user].stubs(:reload).raises(ActiveRecord::RecordNotFound)
      true
    end

    assert_no_difference [ "Doorkeeper::AccessToken.count", "MobileDevice.count" ] do
      get "/auth/openid_connect/callback"
    end

    redirect_url = @response.redirect_url
    params = Rack::Utils.parse_query(URI.parse(redirect_url).query)
    assert_equal "account_deactivated", params["error"]
    assert_nil session[:mobile_sso], "Expected mobile_sso session to be cleared"
  end

  test "mobile SSO refuses to issue a token for a deactivated user" do
    oidc_identity = oidc_identities(:bob_google)
    @user.update_column(:active, false)

    setup_omniauth_mock(
      provider: oidc_identity.provider,
      uid: oidc_identity.uid,
      email: @user.email,
      name: "Bob Dylan"
    )

    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "openid_connect", strategy: "openid_connect", label: "Google" }
    ])

    get "/auth/mobile/openid_connect", params: {
      device_id: "flutter-device-010",
      device_name: "Pixel 8",
      device_type: "android"
    }

    assert_no_difference [ "Doorkeeper::AccessToken.count", "MobileDevice.count" ] do
      get "/auth/openid_connect/callback"
    end

    redirect_url = @response.redirect_url
    params = Rack::Utils.parse_query(URI.parse(redirect_url).query)
    assert_equal "account_deactivated", params["error"]
    assert_nil session[:mobile_sso], "Expected mobile_sso session to be cleared"
  end

  test "mobile SSO redirects MFA user with error" do
    @user.setup_mfa!
    @user.enable_mfa!

    oidc_identity = oidc_identities(:bob_google)

    setup_omniauth_mock(
      provider: oidc_identity.provider,
      uid: oidc_identity.uid,
      email: @user.email,
      name: "Bob Dylan"
    )

    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "openid_connect", strategy: "openid_connect", label: "Google" }
    ])

    get "/auth/mobile/openid_connect", params: {
      device_id: "flutter-device-005",
      device_name: "Pixel 8",
      device_type: "android"
    }
    get "/auth/openid_connect/callback"

    assert_response :redirect
    redirect_url = @response.redirect_url

    assert redirect_url.start_with?("sureapp://oauth/callback?"), "Expected redirect to sureapp://"
    params = Rack::Utils.parse_query(URI.parse(redirect_url).query)
    assert_equal "mfa_not_supported", params["error"]
    assert_nil session[:mobile_sso], "Expected mobile_sso session to be cleared"
  end

  test "mobile SSO redirects with error when OIDC identity not linked" do
    user_without_oidc = users(:new_email)

    setup_omniauth_mock(
      provider: "openid_connect",
      uid: "unlinked-uid-99999",
      email: user_without_oidc.email,
      name: "New User"
    )

    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "openid_connect", strategy: "openid_connect", label: "Google" }
    ])

    # Use a real cache store so we can verify the cache entry written by handle_mobile_sso_onboarding
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new

    begin
      get "/auth/mobile/openid_connect", params: {
        device_id: "flutter-device-006",
        device_name: "Pixel 8",
        device_type: "android"
      }
      get "/auth/openid_connect/callback"

      assert_response :redirect
      redirect_url = @response.redirect_url

      assert redirect_url.start_with?("sureapp://oauth/callback?"), "Expected redirect to sureapp://"
      params = Rack::Utils.parse_query(URI.parse(redirect_url).query)
      assert_equal "account_not_linked", params["status"]
      assert params["linking_code"].present?, "Expected linking_code in redirect params"
      assert_nil session[:mobile_sso], "Expected mobile_sso session to be cleared"

      # Verify the cache entry written by handle_mobile_sso_onboarding
      cached = Rails.cache.read("mobile_sso_link:#{params['linking_code']}")
      assert cached.present?, "Expected cache entry for mobile_sso_link:#{params['linking_code']}"
      assert_equal "openid_connect", cached[:provider]
      assert_equal "unlinked-uid-99999", cached[:uid]
      assert_equal user_without_oidc.email, cached[:email]
      assert_equal "New User", cached[:name]
      assert_equal "https://test.example.com", cached[:issuer]
      assert cached.key?(:device_info), "Expected device_info in cached payload"
      assert cached.key?(:allow_account_creation), "Expected allow_account_creation in cached payload"
      assert_equal false, cached[:email_verified]
    ensure
      Rails.cache = original_cache
    end
  end

  test "mobile SSO offers account creation for a verified email" do
    setup_omniauth_mock(
      provider: "openid_connect",
      uid: "verified-mobile-uid",
      email: "verified-mobile@example.com",
      name: "Verified Mobile",
      email_verified: true
    )
    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "openid_connect", strategy: "openid_connect", label: "Google" }
    ])
    AuthConfig.stubs(:jit_link_only?).returns(false)
    AuthConfig.stubs(:allowed_oidc_domain?).returns(true)

    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new

    begin
      get "/auth/mobile/openid_connect", params: {
        device_id: "flutter-device-007", device_name: "Pixel 8", device_type: "android"
      }
      get "/auth/openid_connect/callback"

      params = Rack::Utils.parse_query(URI.parse(@response.redirect_url).query)
      assert_equal "true", params["allow_account_creation"]
      cached = Rails.cache.read("mobile_sso_link:#{params['linking_code']}")
      assert_equal true, cached[:email_verified]
      assert_equal true, cached[:allow_account_creation]
    ensure
      Rails.cache = original_cache
    end
  end

  test "logs a blocked JIT attempt when an unverified email would have been offered account creation" do
    AuthConfig.stubs(:jit_link_only?).returns(false)
    AuthConfig.stubs(:allowed_oidc_domain?).returns(true)
    setup_omniauth_mock(
      provider: "openid_connect", uid: "blocked-uid-1", email: "blocked@example.com",
      name: "Blocked User", email_verified: false
    )

    assert_difference -> { SsoAuditLog.by_event("jit_blocked").count }, 1 do
      get "/auth/openid_connect/callback"
    end

    log = SsoAuditLog.by_event("jit_blocked").recent.first
    assert_equal "email_not_verified", log.metadata["reason"]
    assert_nil log.user
  end

  test "does not log a blocked JIT attempt for a verified email" do
    AuthConfig.stubs(:jit_link_only?).returns(false)
    AuthConfig.stubs(:allowed_oidc_domain?).returns(true)
    setup_omniauth_mock(
      provider: "openid_connect", uid: "blocked-uid-2", email: "fine@example.com",
      name: "Fine User", email_verified: true
    )

    assert_no_difference -> { SsoAuditLog.by_event("jit_blocked").count } do
      get "/auth/openid_connect/callback"
    end
  end

  test "does not log a blocked JIT attempt when the unverified email already has an account" do
    AuthConfig.stubs(:jit_link_only?).returns(false)
    AuthConfig.stubs(:allowed_oidc_domain?).returns(true)
    setup_omniauth_mock(
      provider: "openid_connect", uid: "blocked-uid-3", email: users(:new_email).email,
      name: "Existing User", email_verified: false
    )

    assert_no_difference -> { SsoAuditLog.by_event("jit_blocked").count } do
      get "/auth/openid_connect/callback"
    end
  end

  test "does not log a blocked JIT attempt when the existing account's email row is still legacy plaintext" do
    AuthConfig.stubs(:jit_link_only?).returns(false)
    AuthConfig.stubs(:allowed_oidc_domain?).returns(true)
    email = store_legacy_plaintext_email(users(:new_email))
    setup_omniauth_mock(
      provider: "openid_connect", uid: "blocked-uid-legacy", email: email,
      name: "Legacy User", email_verified: false
    )

    assert_no_difference -> { SsoAuditLog.by_event("jit_blocked").count } do
      get "/auth/openid_connect/callback"
    end
  end

  test "does not log a blocked JIT attempt when account creation would not have been offered" do
    AuthConfig.stubs(:jit_link_only?).returns(true)
    setup_omniauth_mock(
      provider: "openid_connect", uid: "blocked-uid-4", email: "linkonly@example.com",
      name: "Link Only", email_verified: false
    )

    assert_no_difference -> { SsoAuditLog.by_event("jit_blocked").count } do
      get "/auth/openid_connect/callback"
    end
  end

  test "logs a blocked JIT attempt on the mobile flow for an unverified invitee" do
    families(:dylan_family).invitations.create!(
      email: "blocked-mobile@example.com", role: "member", inviter: users(:family_admin)
    )
    setup_omniauth_mock(
      provider: "openid_connect", uid: "blocked-mobile-uid", email: "blocked-mobile@example.com",
      name: "Blocked Mobile", email_verified: false
    )
    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "openid_connect", strategy: "openid_connect", label: "Google" }
    ])

    assert_difference -> { SsoAuditLog.by_event("jit_blocked").count }, 1 do
      get "/auth/mobile/openid_connect", params: {
        device_id: "flutter-device-008", device_name: "Pixel 8", device_type: "android"
      }
      get "/auth/openid_connect/callback"
    end
  end

  test "stores whether the IdP verified the email in the pending OIDC auth" do
    setup_omniauth_mock(
      provider: "openid_connect",
      uid: "verified-uid-1",
      email: "verified@example.com",
      name: "Verified User",
      raw_info: { "email_verified" => "true" }
    )

    get "/auth/openid_connect/callback"

    assert_redirected_to link_oidc_account_path
    assert_equal true, session[:pending_oidc_auth].stringify_keys["email_verified"]
  end

  test "stores an unverified email as unverified in the pending OIDC auth" do
    setup_omniauth_mock(
      provider: "openid_connect",
      uid: "unverified-uid-1",
      email: "unverified@example.com",
      name: "Unverified User",
      email_verified: false
    )

    get "/auth/openid_connect/callback"

    assert_redirected_to link_oidc_account_path
    assert_equal false, session[:pending_oidc_auth].stringify_keys["email_verified"]
  end

  test "mobile SSO does not offer account creation or the invitation for an unverified email" do
    families(:dylan_family).invitations.create!(
      email: "unverified-mobile@example.com", role: "admin", inviter: users(:family_admin)
    )
    setup_omniauth_mock(
      provider: "openid_connect",
      uid: "unverified-mobile-uid",
      email: "unverified-mobile@example.com",
      name: "Unverified Mobile",
      email_verified: false
    )
    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "openid_connect", strategy: "openid_connect", label: "Google" }
    ])

    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new

    begin
      get "/auth/mobile/openid_connect", params: { device_id: "flutter-device-unverified", device_name: "Pixel 8", device_type: "android" }
      get "/auth/openid_connect/callback"

      params = Rack::Utils.parse_query(URI.parse(@response.redirect_url).query)
      assert_equal "account_not_linked", params["status"]
      assert_equal "false", params["allow_account_creation"]
      assert_equal "false", params["has_pending_invitation"]
      assert_equal "email_not_verified", params["reason"]

      cached = Rails.cache.read("mobile_sso_link:#{params['linking_code']}")
      assert_equal false, cached[:allow_account_creation]
      assert_equal false, cached[:email_verified]
    ensure
      Rails.cache = original_cache
    end
  end

  test "mobile SSO does not create a web session" do
    oidc_identity = oidc_identities(:bob_google)

    setup_omniauth_mock(
      provider: oidc_identity.provider,
      uid: oidc_identity.uid,
      email: @user.email,
      name: "Bob Dylan"
    )

    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "openid_connect", strategy: "openid_connect", label: "Google" }
    ])

    @user.sessions.destroy_all

    get "/auth/mobile/openid_connect", params: {
      device_id: "flutter-device-007",
      device_name: "Pixel 8",
      device_type: "android"
    }

    assert_no_difference "Session.count" do
      get "/auth/openid_connect/callback"
    end
  end

  # ── Mobile SSO: failure action ──

  test "failure redirects mobile SSO to app with error" do
    # Simulate mobile_sso session being set
    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "google_oauth2", strategy: "google_oauth2", label: "Google" }
    ])

    get "/auth/mobile/google_oauth2", params: {
      device_id: "flutter-device-008",
      device_name: "Pixel 8",
      device_type: "android"
    }

    # Now simulate a failure callback
    get "/auth/failure", params: { message: "sso_failed", strategy: "google_oauth2" }

    assert_response :redirect
    redirect_url = @response.redirect_url
    assert redirect_url.start_with?("sureapp://oauth/callback?"), "Expected redirect to sureapp://"
    params = Rack::Utils.parse_query(URI.parse(redirect_url).query)
    assert_equal "sso_failed", params["error"]
    assert_nil session[:mobile_sso], "Expected mobile_sso session to be cleared"
  end

  test "failure without mobile SSO session redirects to web login" do
    get "/auth/failure", params: { message: "sso_failed", strategy: "google_oauth2" }

    assert_redirected_to new_session_path
  end

  test "failure sanitizes unknown error reasons" do
    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "google_oauth2", strategy: "google_oauth2", label: "Google" }
    ])

    get "/auth/mobile/google_oauth2", params: {
      device_id: "flutter-device-009",
      device_name: "Pixel 8",
      device_type: "android"
    }

    get "/auth/failure", params: { message: "xss_attempt<script>", strategy: "google_oauth2" }

    redirect_url = @response.redirect_url
    params = Rack::Utils.parse_query(URI.parse(redirect_url).query)
    assert_equal "sso_failed", params["error"], "Unknown reason should be sanitized to sso_failed"
  end

  test "prevents account takeover via email matching" do
    # Clean up any existing sessions
    @user.sessions.destroy_all

    # This test verifies that we can't authenticate just by matching email
    # The user must have an existing OIDC identity with matching provider + uid
    # Set up OmniAuth mock
    setup_omniauth_mock(
      provider: "openid_connect",
      uid: "attacker-uid-12345", # Different UID than user's OIDC identity
      email: @user.email, # Same email as existing user
      name: "Attacker"
    )

    get "/auth/openid_connect/callback"

    # Should NOT create a session, should redirect to account linking
    assert_redirected_to link_oidc_account_path
    assert_not Session.exists?(user_id: @user.id), "Session should not be created for unlinked OIDC identity"

    # Follow redirect to verify we're on the link page (not logged in)
    follow_redirect!
    assert_response :success
  end

  # ── Desktop SSO: browser handoff + PKCE code exchange ──

  test "desktop SSO exchanges a PKCE-bound code for a web session and is single-use" do
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new

    verifier = SecureRandom.hex(32)
    challenge = Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false)
    oidc_identity = oidc_identities(:bob_google)

    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "openid_connect", strategy: "openid_connect", label: "Google" }
    ])
    setup_omniauth_mock(provider: oidc_identity.provider, uid: oidc_identity.uid, email: @user.email, name: "Bob Dylan")

    get "/auth/desktop/openid_connect", params: { code_challenge: challenge }
    assert_response :success

    get "/auth/openid_connect/callback"
    assert_response :redirect
    redirect_url = @response.redirect_url
    assert redirect_url.start_with?("sure://sso/callback?code="), "Expected sure://sso/callback but got #{redirect_url}"
    code = Rack::Utils.parse_query(URI.parse(redirect_url).query)["code"]
    assert code.present?

    assert_difference -> { oidc_identity.user.sessions.count }, 1 do
      post desktop_sso_exchange_path, params: { code: code, code_verifier: verifier }
    end
    assert_redirected_to root_path

    # Single-use: the same code cannot be redeemed again.
    assert_no_difference -> { oidc_identity.user.sessions.count } do
      post desktop_sso_exchange_path, params: { code: code, code_verifier: verifier }
    end
    assert_redirected_to new_session_path
  ensure
    Rails.cache = original_cache
  end

  test "desktop SSO exchange rejects a wrong PKCE verifier" do
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new

    challenge = Base64.urlsafe_encode64(Digest::SHA256.digest("the-real-verifier"), padding: false)
    oidc_identity = oidc_identities(:bob_google)

    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "openid_connect", strategy: "openid_connect", label: "Google" }
    ])
    setup_omniauth_mock(provider: oidc_identity.provider, uid: oidc_identity.uid, email: @user.email, name: "Bob Dylan")

    get "/auth/desktop/openid_connect", params: { code_challenge: challenge }
    get "/auth/openid_connect/callback"
    code = Rack::Utils.parse_query(URI.parse(@response.redirect_url).query)["code"]

    assert_no_difference -> { oidc_identity.user.sessions.count } do
      post desktop_sso_exchange_path, params: { code: code, code_verifier: "an-attacker-guess" }
    end
    assert_redirected_to new_session_path
  ensure
    Rails.cache = original_cache
  end

  test "desktop SSO exchange refuses a code minted before the user was removed" do
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new

    verifier = SecureRandom.hex(32)
    challenge = Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false)
    oidc_identity = oidc_identities(:bob_google)

    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "openid_connect", strategy: "openid_connect", label: "Google" }
    ])
    setup_omniauth_mock(provider: oidc_identity.provider, uid: oidc_identity.uid, email: @user.email, name: "Bob Dylan")

    get "/auth/desktop/openid_connect", params: { code_challenge: challenge }
    get "/auth/openid_connect/callback"
    code = Rack::Utils.parse_query(URI.parse(@response.redirect_url).query)["code"]
    assert code.present?

    # The removal lands after the code was minted. Nothing revoked the session
    # this exchange is about to create, because it does not exist yet.
    oidc_identity.user.update_column(:active, false)

    assert_no_difference -> { oidc_identity.user.sessions.count } do
      post desktop_sso_exchange_path, params: { code: code, code_verifier: verifier }
    end
    assert_redirected_to new_session_path
  ensure
    Rails.cache = original_cache
  end

  test "desktop SSO exchange rejects a deactivated MFA-enabled user before starting the MFA challenge" do
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new

    @user.setup_mfa!
    @user.enable_mfa!
    @user.sessions.destroy_all # Clear the fixture session so the later assertion is exact

    verifier = SecureRandom.hex(32)
    challenge = Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false)
    oidc_identity = oidc_identities(:bob_google)

    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "openid_connect", strategy: "openid_connect", label: "Google" }
    ])
    setup_omniauth_mock(provider: oidc_identity.provider, uid: oidc_identity.uid, email: @user.email, name: "Bob Dylan")

    get "/auth/desktop/openid_connect", params: { code_challenge: challenge }
    get "/auth/openid_connect/callback"
    code = Rack::Utils.parse_query(URI.parse(@response.redirect_url).query)["code"]

    @user.update_column(:active, false)

    post desktop_sso_exchange_path, params: { code: code, code_verifier: verifier }

    assert_redirected_to new_session_path
    assert_nil session[:mfa_user_id]
    assert_not Session.exists?(user_id: @user.id)
  ensure
    Rails.cache = original_cache
  end

  test "desktop SSO exchange refuses a cross-site Origin and leaves the code unclaimed" do
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    code, verifier = mint_desktop_sso_code

    assert_no_difference -> { Session.count } do
      post desktop_sso_exchange_path, params: { code: code, code_verifier: verifier },
                                      headers: { "Origin" => "https://evil.example" }
    end
    assert_redirected_to new_session_path
    assert cookies[:session_token].blank?
    assert Rails.cache.exist?("desktop_sso:#{code}"), "A refused request must not burn the code"
  ensure
    Rails.cache = original_cache
  end

  test "desktop SSO exchange refuses a null Origin" do
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    code, verifier = mint_desktop_sso_code

    assert_no_difference -> { Session.count } do
      post desktop_sso_exchange_path, params: { code: code, code_verifier: verifier },
                                      headers: { "Origin" => "null" }
    end
    assert_redirected_to new_session_path
    assert cookies[:session_token].blank?
  ensure
    Rails.cache = original_cache
  end

  test "desktop SSO exchange refuses a lookalike Origin" do
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    code, verifier = mint_desktop_sso_code

    [ "http://www.example.com.evil.example", "http://www.example.com:8080" ].each do |origin|
      assert_no_difference -> { Session.count }, origin do
        post desktop_sso_exchange_path, params: { code: code, code_verifier: verifier },
                                        headers: { "Origin" => origin }
      end
      assert_redirected_to new_session_path, origin
      assert cookies[:session_token].blank?, origin
    end
  ensure
    Rails.cache = original_cache
  end

  test "desktop SSO exchange accepts the instance's own Origin" do
    original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    code, verifier = mint_desktop_sso_code

    assert_difference -> { Session.count }, 1 do
      post desktop_sso_exchange_path, params: { code: code, code_verifier: verifier },
                                      headers: { "Origin" => "http://www.example.com" }
    end
    assert_redirected_to root_path
    assert cookies[:session_token].present?
  ensure
    Rails.cache = original_cache
  end

  test "desktop_sso_start rejects a missing PKCE code_challenge" do
    Rails.configuration.x.auth.stubs(:sso_providers).returns([
      { name: "openid_connect", strategy: "openid_connect", label: "Google" }
    ])
    get "/auth/desktop/openid_connect"
    assert_redirected_to new_session_path
  end

  test "desktop_sso_start accepts a database provider added after boot" do
    original_sso_providers = Rails.configuration.x.auth.sso_providers
    Rails.configuration.x.auth.sso_providers = [
      { name: "boot_provider", strategy: "openid_connect", label: "Boot provider" }
    ]
    FeatureFlags.stubs(:db_sso_providers?).returns(true)
    ProviderLoader.stubs(:load_providers).returns([
      {
        "name" => "authentik",
        "strategy" => "openid_connect",
        "label" => "Sign in with Authentik",
        "settings" => { "default_role" => "super_admin" }
      }
    ])

    get "/auth/desktop/authentik", params: { code_challenge: "a" * 43 }

    assert_response :success
    assert_match %r{action="/auth/authentik"}, @response.body
  ensure
    Rails.configuration.x.auth.sso_providers = original_sso_providers
  end

  test "a session inactive past the timeout is rejected and destroyed" do
    sign_in @user
    session_record = Session.order(created_at: :desc).first
    session_record.update_column(:updated_at, Session::INACTIVITY_TIMEOUT.ago - 1.day)

    get root_url
    assert_redirected_to new_session_url
    assert_not Session.exists?(session_record.id)
  end

  test "an active session is touched at most once per touch interval" do
    sign_in @user
    session_record = Session.order(created_at: :desc).first
    recent_activity = 5.minutes.ago
    session_record.update_column(:updated_at, recent_activity)

    get root_url
    assert_response :success
    session_record.reload
    assert_in_delta recent_activity, session_record.updated_at, 10.seconds
  end

  # create_session_for refuses a deactivated user, so the OIDC callback cannot
  # mint one either. Nothing covered that, and the identity record survives
  # deactivation, so it is worth pinning down.
  test "a deactivated user cannot sign in again through their SSO identity" do
    oidc_identity = oidc_identities(:bob_google)
    @user.sessions.destroy_all
    @user.update_column(:active, false)
    setup_omniauth_mock(
      provider: oidc_identity.provider,
      uid: oidc_identity.uid,
      email: @user.email,
      name: "Bob Dylan"
    )

    get "/auth/openid_connect/callback"

    assert_redirected_to new_session_path
    assert_not Session.exists?(user_id: @user.id)
  end

  # `?return_to=` is written into the session by StoreLocation on any request,
  # including unauthenticated ones, so it is a pre-auth value a real browser
  # can actually carry into the sign-in POST. Writing to `session` directly
  # from an integration test does NOT reach the next request, so a sentinel
  # seeded that way would make these assertions vacuous.
  test "signing in discards pre-auth session state so a fixated session cannot survive" do
    get new_session_url(return_to: "/transactions")
    assert_equal "/transactions", session[:return_to], "the sentinel must really be in the pre-auth session"

    sign_in @user

    assert_nil session[:return_to], "pre-auth session state must not survive sign-in"
  end

  # Both flags come from the framework: httponly is set where the cookie is
  # written, and samesite from action_dispatch.cookies_same_site_protection,
  # which also gets a `; secure` from ActionDispatch::SSL wherever force_ssl
  # is on. Nothing in this app sets them per-cookie, so this guards against a
  # config change quietly dropping them rather than against a regression here.
  test "the session cookie is HttpOnly and SameSite=Lax" do
    sign_in @user

    # Set-Cookie is an array and Rails' own _sure_session cookie carries the
    # same flags, so a regex over the joined header matches across cookie
    # boundaries and passes even when session_token has neither. Isolate the
    # one cookie under test.
    session_cookie = Array(response.headers["Set-Cookie"])
      .flat_map { |header| header.to_s.split("\n") }
      .find { |cookie| cookie.start_with?("session_token=") }

    assert session_cookie, "the sign-in response must set a session_token cookie"
    assert_match(/;\s*httponly/i, session_cookie)
    assert_match(/;\s*samesite=lax/i, session_cookie)
  end

  test "OIDC logout hints survive the session rotation, also after MFA" do
    @user.setup_mfa!
    @user.enable_mfa!
    @user.sessions.destroy_all
    oidc_identity = oidc_identities(:bob_google)
    setup_omniauth_mock(
      provider: oidc_identity.provider,
      uid: oidc_identity.uid,
      email: @user.email,
      name: "Bob Dylan",
      id_token: "id-token-for-rp-logout"
    )

    get "/auth/openid_connect/callback"
    assert_redirected_to verify_mfa_path

    totp = ROTP::TOTP.new(@user.otp_secret, issuer: "Sure Finances")
    post verify_mfa_path, params: { code: totp.now }
    assert_redirected_to root_path

    assert_equal "id-token-for-rp-logout", session[:id_token_hint]
    assert_equal oidc_identity.provider, session[:sso_login_provider]
    assert_nil session[:mfa_user_id]
  end

  test "signing in with a second provider does not keep the first provider's logout token" do
    @user.sessions.destroy_all
    first = oidc_identities(:bob_google)
    second = @user.oidc_identities.create!(provider: "other_idp", uid: "other-idp-uid-1", issuer: "https://test.example.com")
    AuthConfig.stubs(:sso_providers).returns(
      [ first.provider, second.provider ].map do |name|
        { name: name, strategy: "openid_connect", issuer: "https://test.example.com", label: name }
      end
    )

    setup_omniauth_mock(
      provider: first.provider,
      uid: first.uid,
      email: @user.email,
      name: "Bob Dylan",
      id_token: "id-token-minted-by-the-first-provider"
    )
    get "/auth/openid_connect/callback"
    assert_equal "id-token-minted-by-the-first-provider", session[:id_token_hint]

    # The second provider issues no id_token. Carrying the first one over would
    # hand its token to the second provider's end-session endpoint at logout.
    setup_omniauth_mock(
      provider: second.provider,
      uid: second.uid,
      email: @user.email,
      name: "Bob Dylan"
    )
    get "/auth/openid_connect/callback"

    assert_equal second.provider, session[:sso_login_provider]
    assert_nil session[:id_token_hint], "a stale hint must not be paired with a new provider"
  end

  # Seeding id_token_hint by assigning to `session` from the test would never
  # reach the app. The OIDC callback is the only thing that really sets it, so
  # this drives the real abandoned-OIDC flow: the user starts an SSO sign-in,
  # is parked at the MFA prompt, gives up and signs in with their password.
  test "a local sign-in does not inherit OIDC logout hints left by an abandoned SSO attempt" do
    @user.setup_mfa!
    @user.enable_mfa!
    @user.sessions.destroy_all
    oidc_identity = oidc_identities(:bob_google)
    setup_omniauth_mock(
      provider: oidc_identity.provider,
      uid: oidc_identity.uid,
      email: @user.email,
      name: "Bob Dylan",
      id_token: "id-token-from-the-abandoned-attempt"
    )

    get "/auth/openid_connect/callback"
    assert_redirected_to verify_mfa_path
    assert_equal "id-token-from-the-abandoned-attempt", session[:id_token_hint],
      "the OIDC attempt must really leave its hints behind for this to test anything"

    post sessions_path, params: { email: @user.email, password: user_password_test }
    assert_redirected_to verify_mfa_path

    totp = ROTP::TOTP.new(@user.otp_secret, issuer: "Sure Finances")
    post verify_mfa_path, params: { code: totp.now }
    assert_redirected_to root_path

    assert_nil session[:id_token_hint], "a local sign-in must not inherit SSO logout hints"
    assert_nil session[:sso_login_provider]
  end

  # The end_session_endpoint comes out of the provider's discovery document, so
  # the app does not choose it. Forwarding the ID token to an http:// endpoint
  # would put the user's claims in a cleartext URL.
  test "federated logout is skipped when the provider advertises a cleartext endpoint" do
    oidc_identity = oidc_identities(:bob_google)
    stub_provider(oidc_identity.provider)
    stub_discovery("http://idp.example/logout")

    setup_omniauth_mock(
      provider: oidc_identity.provider, uid: oidc_identity.uid,
      email: @user.email, name: "Bob Dylan", id_token: "an-id-token"
    )
    get "/auth/openid_connect/callback"

    delete session_path(Session.order(:created_at).last)

    assert_no_match(/an-id-token/, response.location.to_s, "the token must not travel over http")
    assert_no_match(%r{^http://idp\.example}, response.location.to_s)
  end

  test "federated logout still runs for an https endpoint" do
    oidc_identity = oidc_identities(:bob_google)
    stub_provider(oidc_identity.provider)
    stub_discovery("https://idp.example/logout")

    setup_omniauth_mock(
      provider: oidc_identity.provider, uid: oidc_identity.uid,
      email: @user.email, name: "Bob Dylan", id_token: "an-id-token"
    )
    get "/auth/openid_connect/callback"

    delete session_path(Session.order(:created_at).last)

    assert_match(%r{^https://idp\.example/logout}, response.location.to_s)
    assert_match(/an-id-token/, response.location.to_s)
  end
end
