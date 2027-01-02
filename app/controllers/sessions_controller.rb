class SessionsController < ApplicationController
  extend SslConfigurable

  before_action :set_session, only: :destroy
  skip_authentication only: %i[index new create openid_connect failure post_logout mobile_sso_start desktop_sso_start desktop_exchange]
  # The desktop exchange is a cross-context POST from the app's webview that
  # can't carry a CSRF token; the single-use, PKCE-bound one-time code is the
  # protection instead (same model as the OAuth callback).
  skip_forgery_protection only: :desktop_exchange

  layout "auth"

  # Handle GET /sessions (usually from browser back button)
  def index
    redirect_to new_session_path
  end

  def new
    # Clear any stale mobile/desktop SSO session flag from an abandoned flow
    session.delete(:mobile_sso)
    session.delete(:desktop_sso)

    begin
      demo = Rails.application.config_for(:demo)
      @prefill_demo_credentials = demo_host_match?(demo)
      if @prefill_demo_credentials
        @email = params[:email].presence || demo["email"]
        @password = params[:password].presence || demo["password"]
      else
        @email = params[:email]
        @password = params[:password]
      end
    rescue RuntimeError, Errno::ENOENT, Psych::SyntaxError
      # Demo config file missing or malformed - disable demo credential prefilling
      @prefill_demo_credentials = false
      @email = params[:email]
      @password = params[:password]
    end
  end

  def create
    # Clear any stale mobile SSO session flag from an abandoned mobile flow
    session.delete(:mobile_sso)

    user = nil

    if AuthConfig.local_login_enabled?
      user = User.authenticate_by_email(email: params[:email], password: params[:password])
    else
      # Local login is disabled. Only allow attempts when an emergency super-admin
      # override is enabled and the email belongs to a super-admin.
      if AuthConfig.local_admin_override_enabled?
        candidate = User.find_by_email_with_legacy_fallback(params[:email])
        unless candidate&.super_admin?
          redirect_to new_session_path, alert: t("sessions.create.local_login_disabled")
          return
        end

        user = User.authenticate_by_email(email: params[:email], password: params[:password])
      else
        redirect_to new_session_path, alert: t("sessions.create.local_login_disabled")
        return
      end
    end

    if user
      # Check before starting the MFA challenge, not just after — otherwise a
      # deactivated user's correct password still sets session[:mfa_user_id],
      # and completing MFA later (e.g. after being reactivated) would finish
      # a login whose first factor was accepted while inactive.
      unless user.active?
        flash.now[:alert] = t(".account_deactivated")
        render :new, status: :unprocessable_entity
        return
      end

      if user.otp_required?
        log_super_admin_override_login(user)
        begin_mfa_handoff(user, password_fingerprint: user.password_fingerprint)
        redirect_to verify_mfa_path
      else
        log_super_admin_override_login(user)
        @session = create_session_for(user, password_fingerprint: user.password_fingerprint)

        if @session
          redirect_to root_path
        else
          redirect_to new_session_path, alert: t("sessions.create.account_deactivated")
        end
      end
    else
      flash.now[:alert] = t(".invalid_credentials")
      render :new, status: :unprocessable_entity
    end
  end

  def destroy
    user = Current.user
    id_token = session[:id_token_hint]
    login_provider = session[:sso_login_provider]

    # Find the identity for the provider used during login, with fallback to first if session data lost
    oidc_identity = if login_provider.present?
      user.oidc_identities.find_by(provider: login_provider)
    else
      user.oidc_identities.first
    end

    # Destroy local session
    @session.destroy
    session.delete(:id_token_hint)
    session.delete(:sso_login_provider)

    # Check if we should redirect to IdP for federated logout
    if oidc_identity && id_token.present?
      idp_logout_url = build_idp_logout_url(oidc_identity, id_token)

      if idp_logout_url
        SsoAuditLog.log_logout_idp!(user: user, provider: oidc_identity.provider, request: request)
        redirect_to idp_logout_url, allow_other_host: true
        return
      end
    end

    # Standard local logout
    SsoAuditLog.log_logout!(user: user, request: request)
    redirect_to new_session_path, notice: t(".logout_successful")
  end

  # Handle redirect back from IdP after federated logout
  def post_logout
    redirect_to new_session_path, notice: t(".logout_successful")
  end

  # Start the mobile OIDC flow using the currently enabled provider route.
  def mobile_sso_start
    provider = params[:provider].to_s
    configured_providers = AuthConfig.sso_providers.map { |p| p[:name].to_s }

    unless configured_providers.include?(provider)
      mobile_sso_redirect(error: "invalid_provider", message: "SSO provider not configured")
      return
    end

    device_params = params.permit(:device_id, :device_name, :device_type, :os_version, :app_version)
    unless device_params[:device_id].present? && device_params[:device_name].present? && device_params[:device_type].present?
      mobile_sso_redirect(error: "missing_device_info", message: "Device information is required")
      return
    end

    session[:mobile_sso] = {
      device_id: device_params[:device_id],
      device_name: device_params[:device_name],
      device_type: device_params[:device_type],
      os_version: device_params[:os_version],
      app_version: device_params[:app_version]
    }

    # Render auto-submitting form to POST to OmniAuth (required by omniauth-rails_csrf_protection)
    @provider = provider
    render layout: false
  end

  # Entry point for desktop-app SSO, opened in the system browser so passkeys
  # work. Stashes the desktop PKCE challenge, then hands off to OmniAuth exactly
  # like the mobile flow (reusing its auto-submitting form).
  def desktop_sso_start
    provider = params[:provider].to_s
    configured_providers = AuthConfig.sso_providers.map { |p| p[:name].to_s }

    unless configured_providers.include?(provider)
      redirect_to new_session_path, alert: t("sessions.openid_connect.failed")
      return
    end

    code_challenge = params[:code_challenge].to_s
    # Require a well-formed PKCE (S256) challenge — a 43-char base64url SHA-256
    # digest — so the one-time code returned via the custom URL scheme can only
    # be redeemed by the app instance that started the flow (it alone holds the
    # verifier). Validate the format before copying it into session state.
    unless code_challenge.match?(/\A[A-Za-z0-9_-]{43}\z/)
      redirect_to new_session_path, alert: t("sessions.openid_connect.failed")
      return
    end

    session[:desktop_sso] = { code_challenge: code_challenge }
    @provider = provider
    render :mobile_sso_start, layout: false
  end

  # Exchanges the single-use, PKCE-bound code (delivered to the desktop app via
  # sure://sso/callback) for a real web session in the app's own webview.
  def desktop_exchange
    # CSRF protection is skipped here because the desktop webview can't carry a
    # token, so refuse a cross-site POST by its Origin instead, using Rails' own
    # rule: a missing Origin is allowed, any other value must be this instance.
    # Checked before the code is claimed so a refused request doesn't burn it.
    unless request.origin.nil? || request.origin == request.base_url
      redirect_to new_session_path, alert: t("sessions.openid_connect.failed")
      return
    end

    code = params[:code].to_s
    code_verifier = params[:code_verifier].to_s

    cache_key = "desktop_sso:#{code}"
    data = Rails.cache.read(cache_key)
    # Atomically claim the code: only the request whose delete actually removes
    # the entry may proceed, so two concurrent exchanges can't both succeed
    # (delete returns false for the loser). Redis/MemoryStore both report this.
    claimed = Rails.cache.delete(cache_key)

    if code.blank? || code_verifier.blank? || data.blank? || !claimed
      redirect_to new_session_path, alert: t("sessions.openid_connect.failed")
      return
    end

    data = data.with_indifferent_access
    expected_challenge = Base64.urlsafe_encode64(Digest::SHA256.digest(code_verifier), padding: false)

    unless ActiveSupport::SecurityUtils.secure_compare(expected_challenge, data[:code_challenge].to_s)
      redirect_to new_session_path, alert: t("sessions.openid_connect.failed")
      return
    end

    user = User.find_by(id: data[:user_id])
    # This code is minted during the OIDC callback and redeemed up to two minutes
    # later, so an administrator can permanently remove the user inside that
    # window. User#revoke_all_credentials! cannot reach a session that does not
    # exist yet, and this path never re-consults the SSO identity (the code
    # carries only a user id), so re-check the account here before minting one.
    unless user&.active?
      redirect_to new_session_path, alert: t("sessions.openid_connect.failed")
      return
    end

    if user.otp_required?
      begin_mfa_handoff(user)
      redirect_to verify_mfa_path
    else
      @session = create_session_for(user)
      unless @session
        redirect_to new_session_path, alert: t("sessions.openid_connect.failed")
        return
      end
      redirect_to root_path
    end
  end

  # Validate live provider and issuer settings before completing web or mobile login.
  def openid_connect
    auth = request.env["omniauth.auth"]

    # Nil safety: ensure auth and required fields are present
    unless auth&.provider && auth&.uid
      redirect_to new_session_path, alert: t("sessions.openid_connect.failed")
      return
    end

    if SsoIdentityBlock.blocked?(provider: auth.provider, uid: auth.uid)
      reject_sso_login(auth.provider, reason: "removed_identity")
      return
    end

    provider_config = OidcIdentity.provider_config_for(auth.provider)
    unless provider_config
      reject_sso_login(auth.provider, reason: "provider_not_configured")
      return
    end

    begin
      verified_issuer = OidcIdentity.verified_issuer_for!(auth, provider_config)
    rescue OidcIdentity::IssuerMismatch
      reject_sso_login(auth.provider, reason: "issuer_mismatch")
      return
    end

    # Security fix: Look up by provider + uid, not just email
    oidc_identity = OidcIdentity.find_by(provider: auth.provider, uid: auth.uid)

    if oidc_identity
      if OidcIdentity.oidc_provider_config?(provider_config, auth.provider) && oidc_identity.issuer.blank?
        require_legacy_oidc_relink(auth, verified_issuer)
        return
      end

      unless oidc_identity.issuer_matches_config?(provider_config)
        reject_sso_login(auth.provider, reason: "issuer_mismatch")
        return
      end

      # Existing OIDC identity found - authenticate the user
      user = oidc_identity.user

      # Check before recording authentication/audit success — a deactivated
      # user's credentials being valid shouldn't show up in the audit trail
      # as a successful login when access is actually being denied.
      unless user.active?
        Rails.logger.warn("[AUTH] Rejected OIDC login for deactivated user_id=#{user.id}")

        if session[:mobile_sso].present?
          session.delete(:mobile_sso)
          mobile_sso_redirect(error: "account_deactivated", message: t("sessions.create.account_deactivated"))
        elsif session[:desktop_sso].present?
          session.delete(:desktop_sso)
          redirect_to "sure://sso/callback?error=account_deactivated", allow_other_host: true
        else
          redirect_to new_session_path, alert: t("sessions.create.account_deactivated")
        end
        return
      end

      oidc_identity.record_authentication!
      oidc_identity.sync_user_attributes!(auth)

      # Log successful SSO login
      SsoAuditLog.log_login!(user: user, provider: auth.provider, request: request)

      # Mobile SSO: issue Doorkeeper tokens and redirect to app
      if session[:mobile_sso].present?
        if user.otp_required?
          session.delete(:mobile_sso)
          mobile_sso_redirect(error: "mfa_not_supported", message: "MFA users should sign in with email and password")
        else
          handle_mobile_sso_callback(user)
        end
        return
      end

      # Desktop SSO: hand a single-use, PKCE-bound code back to the desktop app,
      # which exchanges it for a normal web session. MFA is enforced later, at
      # exchange time (the desktop webview can complete MFA), so it is supported.
      if session[:desktop_sso].present?
        handle_desktop_sso_callback(user)
        return
      end

      # Store id_token and provider for RP-initiated logout. The two move
      # together: a callback that returns no id_token has to clear the
      # previous one. Updating the provider while keeping a stale hint makes
      # #destroy send the token minted by an earlier provider to this
      # provider's end-session endpoint (CWE-200).
      id_token = auth.credentials&.id_token
      session[:id_token_hint] = id_token.presence
      session[:sso_login_provider] = auth.provider

      # MFA check: If user has MFA enabled, require verification
      if user.otp_required?
        begin_mfa_handoff(user, from_oidc: true)
        redirect_to verify_mfa_path
      else
        @session = create_session_for(user, preserve_oidc_handoff: true)
        unless @session
          redirect_to new_session_path, alert: t("sessions.openid_connect.failed")
          return
        end
        redirect_to root_path
      end
    else
      # Mobile SSO with no linked identity - cache pending auth and redirect
      # back to the app with a linking code so the user can link or create an account
      if session[:mobile_sso].present?
        handle_mobile_sso_onboarding(auth, issuer: verified_issuer)
        return
      end

      # Desktop SSO with no linked identity: send the app back to the login
      # screen with an error. Linking/JIT creation still happens through the
      # normal web flow; the desktop handoff only resumes already-linked users.
      if session[:desktop_sso].present?
        session.delete(:desktop_sso)
        redirect_to "sure://sso/callback?error=account_not_linked", allow_other_host: true
        return
      end

      # No existing OIDC identity - need to link to account.
      # Preserve the verified issuer across the local-password step.
      pending_auth = pending_oidc_auth(auth, verified_issuer)
      log_unverified_jit_block(auth, pending_auth["email_verified"])
      session[:pending_oidc_auth] = pending_auth
      session.delete(:pending_oidc_legacy_relink)
      redirect_to link_oidc_account_path
    end
  end

  # Normalize provider failures and return to the matching web or mobile login flow.
  def failure
    # Sanitize reason to known values only
    known_reasons = %w[sso_provider_unavailable sso_invalid_response sso_failed]
    sanitized_reason = known_reasons.include?(params[:message]) ? params[:message] : "sso_failed"

    # Log failed SSO attempt
    SsoAuditLog.log_login_failed!(
      provider: params[:strategy],
      request: request,
      reason: sanitized_reason
    )

    # Mobile SSO: redirect back to the app with error instead of web login page
    if session[:mobile_sso].present?
      session.delete(:mobile_sso)
      mobile_sso_redirect(error: sanitized_reason, message: t("sessions.failure.sso_failed"))
      return
    end

    # Desktop SSO: send the error back to the app via the custom scheme so it
    # stops waiting, instead of stranding the flow on the web login page.
    if session[:desktop_sso].present?
      session.delete(:desktop_sso)
      redirect_to "sure://sso/callback?error=#{sanitized_reason}", allow_other_host: true
      return
    end

    message = case sanitized_reason
    when "sso_provider_unavailable"
      t("sessions.failure.sso_provider_unavailable")
    when "sso_invalid_response"
      t("sessions.failure.sso_invalid_response")
    else
      t("sessions.failure.sso_failed")
    end

    redirect_to new_session_path, alert: message
  end

  private
    # Store the provider identity and trusted issuer for deferred account linking.
    def pending_oidc_auth(auth, issuer)
      {
        "provider" => auth.provider,
        "uid" => auth.uid,
        "email" => auth.info&.email,
        "email_verified" => SsoEmailVerification.verified?(auth),
        "name" => auth.info&.name,
        "first_name" => auth.info&.first_name,
        "last_name" => auth.info&.last_name,
        "issuer" => issuer
      }
    end

    # Require explicit relinking when a legacy identity has no trusted issuer.
    def require_legacy_oidc_relink(auth, issuer)
      SsoAuditLog.log_login_failed!(
        provider: auth.provider,
        request: request,
        reason: "issuer_unverified"
      )

      if session.delete(:mobile_sso).present?
        mobile_sso_redirect(
          error: "issuer_relink_required",
          message: t("sessions.openid_connect.legacy_issuer_relink_required")
        )
      elsif session.delete(:desktop_sso).present?
        redirect_to "sure://sso/callback?error=issuer_relink_required", allow_other_host: true
      else
        session[:pending_oidc_auth] = pending_oidc_auth(auth, issuer)
        session[:pending_oidc_legacy_relink] = true
        redirect_to link_oidc_account_path, alert: t("sessions.openid_connect.legacy_issuer_relink_required")
      end
    end

    # Reject the login and record its provider-specific diagnostic reason.
    def reject_sso_login(provider, reason:)
      SsoAuditLog.log_login_failed!(
        provider: provider,
        request: request,
        reason: reason
      )

      if session.delete(:mobile_sso).present?
        mobile_sso_redirect(error: "sso_failed", message: t("sessions.failure.sso_failed"))
      elsif session.delete(:desktop_sso).present?
        redirect_to "sure://sso/callback?error=sso_failed", allow_other_host: true
      else
        redirect_to new_session_path, alert: t("sessions.openid_connect.failed")
      end
    end

    # Issue mobile credentials behind a short-lived, single-use exchange code.
    def handle_mobile_sso_callback(user)
      # openid_connect already checked user.active? before dispatching here,
      # but record_authentication!/sync_user_attributes!/audit logging run in
      # between — reload right before actually minting a token to narrow that
      # window, same reasoning as Authentication#create_session_for. Treats a
      # concurrently purged user (reload raises RecordNotFound) the same as
      # inactive instead of letting it fall through to a generic 404.
      unless user_reloadable_and_active?(user)
        Rails.logger.warn("[AUTH] Rejected mobile SSO token issuance for deactivated user_id=#{user.id}")
        session.delete(:mobile_sso)
        mobile_sso_redirect(error: "account_deactivated", message: t("sessions.create.account_deactivated"))
        return
      end

      device_info = session.delete(:mobile_sso)

      unless device_info.present?
        mobile_sso_redirect(error: "missing_session", message: "Mobile SSO session expired")
        return
      end

      begin
        device = MobileDevice.upsert_device!(user, device_info.symbolize_keys)
      rescue ActiveRecord::RecordInvalid => e
        Rails.logger.warn("[Mobile SSO] Device save failed: #{e.record.errors.full_messages.join(', ')}")
        mobile_sso_redirect(error: "device_error", message: "Unable to register device")
        return
      end

      begin
        token_response = device.issue_token!
      rescue User::InactiveError
        Rails.logger.warn("[AUTH] Rejected mobile SSO token issuance for deactivated user_id=#{user.id}")
        mobile_sso_redirect(error: "account_deactivated", message: t("sessions.create.account_deactivated"))
        return
      end

      # Store tokens behind a one-time authorization code instead of passing in URL
      authorization_code = SecureRandom.urlsafe_base64(32)
      Rails.cache.write(
        "mobile_sso:#{authorization_code}",
        token_response.merge(
          user_id: user.id,
          user_email: user.email,
          user_first_name: user.first_name,
          user_last_name: user.last_name,
          user_ui_layout: user.ui_layout,
          user_ai_enabled: user.ai_enabled?
        ),
        expires_in: 5.minutes
      )

      mobile_sso_redirect(code: authorization_code)
    end

    # Hand the desktop app a short-lived authorization code bound to its PKCE challenge.
    def handle_desktop_sso_callback(user)
      context = (session.delete(:desktop_sso) || {}).with_indifferent_access
      code_challenge = context[:code_challenge]

      if code_challenge.blank?
        redirect_to "sure://sso/callback?error=missing_session", allow_other_host: true
        return
      end

      # One-time authorization code, bound to the PKCE challenge, exchanged by
      # the desktop webview for a session. Short TTL + single-use + PKCE.
      code = SecureRandom.urlsafe_base64(32)
      Rails.cache.write(
        "desktop_sso:#{code}",
        { "user_id" => user.id, "code_challenge" => code_challenge },
        expires_in: 2.minutes
      )

      redirect_to "sure://sso/callback?code=#{code}", allow_other_host: true
    end

    # Start mobile account onboarding with the authenticated provider and issuer.
    def handle_mobile_sso_onboarding(auth, issuer:)
      device_info = session.delete(:mobile_sso)
      email = auth.info&.email
      # JIT creation and invitation redemption trust the IdP's email, so they
      # require it to be verified. Linking an existing account does not.
      email_verified = SsoEmailVerification.verified?(auth)
      log_unverified_jit_block(auth, email_verified)

      has_pending_invitation = email_verified && Invitation.pending.exists?(email: email)
      allow_creation = email_verified &&
        (has_pending_invitation || (!AuthConfig.jit_link_only? && AuthConfig.allowed_oidc_domain?(email)))

      linking_code = SecureRandom.urlsafe_base64(32)
      Rails.cache.write(
        "mobile_sso_link:#{linking_code}",
        {
          provider: auth.provider,
          uid: auth.uid,
          email: email,
          email_verified: email_verified,
          first_name: auth.info&.first_name,
          last_name: auth.info&.last_name,
          name: auth.info&.name,
          issuer: issuer,
          device_info: device_info,
          allow_account_creation: allow_creation
        },
        expires_in: 10.minutes
      )

      onboarding = {
        status: "account_not_linked",
        linking_code: linking_code,
        email: email,
        first_name: auth.info&.first_name,
        last_name: auth.info&.last_name,
        allow_account_creation: allow_creation,
        has_pending_invitation: has_pending_invitation
      }
      # Tells the app why it can only offer linking, under the same condition as
      # the web link page.
      onboarding[:reason] = "email_not_verified" if email.present? && !email_verified

      mobile_sso_redirect(onboarding)
    end

    # Record a sign-in that would have been offered account creation or an
    # invitation if the IdP had verified the email. Users who already have an
    # account can still link it, so they are not a blocked attempt.
    def log_unverified_jit_block(auth, email_verified)
      email = auth.info&.email
      return if email.blank? || email_verified
      return if User.find_by_email_with_legacy_fallback(email)
      return unless Invitation.pending.exists?(email: email) ||
        (!AuthConfig.jit_link_only? && AuthConfig.allowed_oidc_domain?(email))

      SsoAuditLog.log_jit_blocked!(provider: auth.provider, request: request, reason: "email_not_verified")
    end

    # Return a mobile SSO result through the application callback URI.
    def mobile_sso_redirect(params = {})
      redirect_to "sureapp://oauth/callback?#{params.to_query}", allow_other_host: true
    end

    # A concurrent purge between the initial check and this fast-path
    # re-check raises RecordNotFound on reload; treat it the same as
    # inactive instead of letting it fall through to StoreLocation's
    # generic not-found handler.
    def user_reloadable_and_active?(user)
      user.reload.active?
    rescue ActiveRecord::RecordNotFound
      false
    end

    # Scope session management to the currently authenticated user.
    def set_session
      @session = Current.user.sessions.find(params[:id])
    end

    # Record use of the emergency local-login override for a super administrator.
    def log_super_admin_override_login(user)
      # Only log when local login is globally disabled but an emergency
      # super-admin override is enabled.
      return if AuthConfig.local_login_enabled?
      return unless AuthConfig.local_admin_override_enabled?
      return unless user&.super_admin?

      Rails.logger.info("[AUTH] Super admin override login: user_id=#{user.id} email=#{user.email}")
    end

    def demo_host_match?(demo)
      return false unless demo.present? && demo["hosts"].present?

      demo["hosts"].include?(request.host)
    end

    # Resolve the linked provider logout endpoint and build its logout redirect.
    def build_idp_logout_url(oidc_identity, id_token)
      # Find the provider configuration using unified loader (supports both YAML and DB providers)
      provider_config = ProviderLoader.load_providers.find do |p|
        p[:name] == oidc_identity.provider
      end

      return nil unless provider_config

      # For OIDC providers, fetch end_session_endpoint from discovery
      if provider_config[:strategy] == "openid_connect" && provider_config[:issuer].present?
        begin
          discovery_url = discovery_url_for(provider_config[:issuer])
          response = Faraday.new(ssl: self.class.faraday_ssl_options).get(discovery_url) do |req|
            req.options.timeout = 5
            req.options.open_timeout = 3
          end

          return nil unless response.success?

          discovery = JSON.parse(response.body)
          end_session_endpoint = discovery["end_session_endpoint"]

          return nil unless end_session_endpoint.present?

          # The endpoint comes out of the provider's discovery document, so the
          # app does not choose it. Forwarding the ID token to a cleartext
          # endpoint would put the user's claims in a plain URL (CWE-319), so
          # fall back to a local logout instead.
          endpoint_uri = begin
            URI.parse(end_session_endpoint)
          rescue URI::InvalidURIError
            nil
          end

          unless endpoint_uri&.scheme == "https" && endpoint_uri.host.present?
            Rails.logger.warn("[SSO] Ignoring non-HTTPS end_session_endpoint for #{oidc_identity.provider}")
            return nil
          end

          # Build the logout URL with post_logout_redirect_uri
          post_logout_redirect = "#{request.base_url}/auth/logout/callback"
          params = {
            id_token_hint: id_token,
            post_logout_redirect_uri: post_logout_redirect
          }

          "#{end_session_endpoint}?#{params.to_query}"
        rescue Faraday::Error, JSON::ParserError, StandardError => e
          Rails.logger.warn("[SSO] Failed to fetch OIDC discovery for logout: #{e.message}")
          nil
        end
      else
        nil
      end
    end

    # Build the standard discovery URL while preserving an issuer trailing slash.
    def discovery_url_for(issuer)
      if issuer.end_with?("/")
        "#{issuer}.well-known/openid-configuration"
      else
        "#{issuer}/.well-known/openid-configuration"
      end
    end
end
