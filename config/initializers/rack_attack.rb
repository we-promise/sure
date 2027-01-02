# frozen_string_literal: true

class Rack::Attack
  # Enable Rack::Attack only in production and staging (disable in test/development to avoid rate-limit flakiness)
  enabled = Rails.env.production? || Rails.env.staging?
  self.enabled = enabled

  # Throttle requests to the OAuth token endpoint
  throttle("oauth/token", limit: 10, period: 1.minute) do |request|
    request.ip if request.path == "/oauth/token"
  end

  throttle("oauth/register", limit: 10, period: 1.minute) do |request|
    request.ip if request.post? && request.path == "/register"
  end

  # Throttle unauthenticated WebAuthn ceremonies similarly to sign-in
  # endpoints; registration remains behind normal application authentication.
  # Covers both the MFA step-up and passwordless passkey sign-in.
  throttle("mfa/webauthn", limit: 10, period: 1.minute) do |request|
    if request.post? && request.path.in?(%w[
         /mfa/webauthn_options
         /mfa/verify_webauthn
         /sessions/passkey
       ])
      request.ip
    end
  end

  # The passwordless challenge endpoint gets its own, looser budget: browsers
  # that support conditional mediation call it automatically on every login
  # page load, so sharing the limit above would let ordinary page views lock a
  # shared NAT out of MFA. Minting a challenge touches no credential and
  # reveals nothing, and the assertion it produces is still verified under the
  # stricter limit.
  throttle("passkey/options", limit: 30, period: 1.minute) do |request|
    request.ip if request.post? && request.path == "/sessions/passkey_options"
  end

  # Throttle admin endpoints to prevent brute-force attacks
  # More restrictive than general API limits since admin access is sensitive
  throttle("admin/ip", limit: 10, period: 1.minute) do |request|
    request.ip if request.path.start_with?("/admin/")
  end

  # Limit credential checks by both IP and the account being checked.
  # Include signed-in password confirmations (password_challenge and
  # User#authenticate for MFA changes) as well as sign-in and OTP checks.
  #
  # oidc_account/create_link and api/v1/auth/sso_link are password checks
  # gating account linking, not sign-in — easy to miss by grepping routes.rb
  # for "session"/"login"/"password" alone.
  # request.params only exposes query/form parameters — Rack::Attack runs
  # ahead of Rails' JSON parameter parsing, so JSON API clients (the
  # documented format for api/v1/auth/login and .../sso_link) would otherwise
  # bypass the email throttle entirely. Peek at the JSON body without
  # consuming it, so the controller still gets a fresh, unread input stream.
  json_request_email = ->(request) do
    # Rack 3 no longer requires rack.input to be rewindable — bail out
    # without reading if the server's input stream can't be rewound, rather
    # than consuming a body the controller can never get back.
    next nil unless request.media_type == "application/json" && request.body.respond_to?(:rewind)

    body = request.body.read
    request.body.rewind
    payload = JSON.parse(body)
    payload["email"] if payload.is_a?(Hash)
  rescue JSON::ParserError, TypeError
    nil
  end

  # Rails' params prefer the query string over the body, while request.params
  # does the opposite. Read them in Rails' order so the throttle counts the
  # address the controller acts on.
  credential_guess_email = ->(request) {
    email = request.GET["email"].presence || request.POST["email"].presence || json_request_email.call(request)
    email.to_s.downcase.strip.presence
  }

  # None of the routes below are declared `format: false`, so Rails' default
  # `(.:format)` segment means e.g. "/sessions.json" still reaches
  # SessionsController#create even though request.path for that request is
  # "/sessions.json". Exact string equality would silently skip every
  # throttle in this section for a scripted attacker who appends any
  # extension, while User.authenticate_by (etc.) still runs unthrottled.
  # Match the optional format suffix explicitly instead.
  credential_guess_path = ->(request, path) { request.path.match?(/\A#{Regexp.escape(path)}(?:\.[^.\/?]+)?\z/) }

  throttle("logins/ip", limit: 10, period: 1.minute) do |request|
    request.ip if request.post? && credential_guess_path.call(request, "/sessions")
  end

  throttle("logins/email", limit: 10, period: 1.minute) do |request|
    credential_guess_email.call(request) if request.post? && credential_guess_path.call(request, "/sessions")
  end

  # MFA step-up has no email param — the pending user is looked up from
  # session[:mfa_user_id], so that's the discriminator instead.
  throttle("mfa/verify/ip", limit: 10, period: 1.minute) do |request|
    request.ip if request.post? && credential_guess_path.call(request, "/mfa/verify")
  end

  throttle("mfa/verify/user", limit: 10, period: 1.minute) do |request|
    if request.post? && credential_guess_path.call(request, "/mfa/verify")
      request.session[:mfa_user_id]
    end
  end

  throttle("password_resets/ip", limit: 10, period: 1.minute) do |request|
    request.ip if request.post? && credential_guess_path.call(request, "/password_reset")
  end

  throttle("password_resets/email", limit: 10, period: 1.minute) do |request|
    credential_guess_email.call(request) if request.post? && credential_guess_path.call(request, "/password_reset")
  end

  throttle("oidc_account_link/ip", limit: 10, period: 1.minute) do |request|
    request.ip if request.post? && credential_guess_path.call(request, "/oidc_account/create_link")
  end

  throttle("oidc_account_link/email", limit: 10, period: 1.minute) do |request|
    credential_guess_email.call(request) if request.post? && credential_guess_path.call(request, "/oidc_account/create_link")
  end

  throttle("api_login/ip", limit: 10, period: 1.minute) do |request|
    request.ip if request.post? && credential_guess_path.call(request, "/api/v1/auth/login")
  end

  throttle("api_login/email", limit: 10, period: 1.minute) do |request|
    credential_guess_email.call(request) if request.post? && credential_guess_path.call(request, "/api/v1/auth/login")
  end

  throttle("api_sso_link/ip", limit: 10, period: 1.minute) do |request|
    request.ip if request.post? && credential_guess_path.call(request, "/api/v1/auth/sso_link")
  end

  throttle("api_sso_link/email", limit: 10, period: 1.minute) do |request|
    credential_guess_email.call(request) if request.post? && credential_guess_path.call(request, "/api/v1/auth/sso_link")
  end

  # Requesting a reset sends an email. Submitting the new password is a PATCH
  # without an email, so it only counts toward the general API limit.
  throttle("api_password_reset/ip", limit: 10, period: 1.minute) do |request|
    request.ip if request.post? && credential_guess_path.call(request, "/api/v1/auth/password_reset")
  end

  throttle("api_password_reset/email", limit: 10, period: 1.minute) do |request|
    credential_guess_email.call(request) if request.post? && credential_guess_path.call(request, "/api/v1/auth/password_reset")
  end

  # Password and MFA changes check the signed-in user's password. Resolve
  # the same account as Current.user, including during impersonation, once
  # per matching request so all of that user's sessions share a limit.
  signed_in_user_id = ->(request) do
    request.env.fetch("sure.signed_in_user_id") do
      request.env["sure.signed_in_user_id"] = begin
        session_id = ActionDispatch::Request.new(request.env).cookie_jar.signed[:session_token]
        # Ignore expired sessions and inactive owners without refreshing
        # the session's activity timestamp before authentication.
        if session_id.present?
          user_id, impersonation_id = Session.joins(:user).where(id: session_id, users: { active: true })
            .where(updated_at: Session::INACTIVITY_TIMEOUT.ago..)
            .pick(:user_id, :active_impersonator_session_id)
        end
        if impersonation_id
          # Authentication ends impersonation when the target is deactivated.
          user_id = ImpersonationSession.in_progress.joins(:impersonated)
            .where(id: impersonation_id, users: { active: true })
            .pick(:impersonated_id) || user_id
        end
        user_id
      end
    end
  end

  signed_in_user_key = ->(request) do
    user_id = signed_in_user_id.call(request)
    "user:#{user_id}" if user_id
  end

  # Rack::MethodOverride has already applied the forms' PATCH and DELETE.
  password_change_request = ->(request) do
    (request.patch? || request.put?) && credential_guess_path.call(request, "/password")
  end

  # Both actions confirm the same password, so they share both limits.
  mfa_management_request = ->(request) do
    (request.post? && credential_guess_path.call(request, "/mfa")) ||
      (request.delete? && credential_guess_path.call(request, "/mfa/disable"))
  end

  # Requests without a valid session never reach the password check (they're
  # redirected to sign in), so they don't spend the shared per-IP budget.
  throttle("password_change/ip", limit: 10, period: 1.minute) do |request|
    request.ip if password_change_request.call(request) && signed_in_user_id.call(request)
  end

  throttle("password_change/user", limit: 10, period: 1.minute) do |request|
    signed_in_user_key.call(request) if password_change_request.call(request)
  end

  throttle("mfa/manage/ip", limit: 10, period: 1.minute) do |request|
    request.ip if mfa_management_request.call(request) && signed_in_user_id.call(request)
  end

  throttle("mfa/manage/user", limit: 10, period: 1.minute) do |request|
    signed_in_user_key.call(request) if mfa_management_request.call(request)
  end

  # FinanceKit publisher endpoints belong to this section: both the upload and
  # the receipt read authenticate a bearer token against a stored SHA-256
  # digest (FinancekitItem#authenticate_credential?), the same
  # credential-against-stored-value shape as the throttles above. They sit
  # outside Api::V1::BaseController, so its per-key rate limiting never runs.
  # Guessing the token itself is infeasible — 256 bits of SecureRandom — but
  # an accepted upload takes the item row lock and validates up to
  # Financekit::MAX_RECORDS events, so the limit is really about bounding that
  # work per publisher. Discriminate by publisher_id as well as IP, matching
  # the section's throttle-by-both rule.
  financekit_publisher_id = ->(request) do
    request.path.match(
      %r{\A/api/v1/financekit/publishers/([^/]+)/batches(?:/[^/]+)?(?:\.[^./?]+)?\z}
    )&.captures&.first
  end

  throttle("financekit_publisher/ip", limit: 60, period: 1.minute) do |request|
    request.ip if financekit_publisher_id.call(request)
  end

  throttle("financekit_publisher/publisher", limit: 60, period: 1.minute) do |request|
    financekit_publisher_id.call(request)
  end

  # The background jobs console lives under /settings (so its polling GET
  # isn't throttled), but its mutation is destructive and super-admin only —
  # rate limit it independently.
  throttle("background_jobs_console/ip", limit: 30, period: 1.minute) do |request|
    request.ip if request.post? && request.path == "/settings/background_jobs/cancel"
  end

  # Determine limits based on self-hosted mode
  self_hosted = Rails.application.config.app_mode.self_hosted?

  # Throttle API requests per access token
  throttle("api/requests", limit: self_hosted ? 10_000 : 100, period: 1.hour) do |request|
    if request.path.start_with?("/api/")
      # Extract access token from Authorization header
      auth_header = request.get_header("HTTP_AUTHORIZATION")
      if auth_header&.start_with?("Bearer ")
        token = auth_header.delete_prefix("Bearer ").strip # pipelock:ignore
        "api_token:#{Digest::SHA256.hexdigest(token)}"
      else
        # Fall back to IP-based limiting for unauthenticated requests
        "api_ip:#{request.ip}"
      end
    end
  end

  # More permissive throttling for API requests by IP (for development/testing)
  throttle("api/ip", limit: self_hosted ? 20_000 : 200, period: 1.hour) do |request|
    request.ip if request.path.start_with?("/api/")
  end

  # Block requests that appear to be malicious
  blocklist("block malicious requests") do |request|
    # Block requests with suspicious user agents
    suspicious_user_agents = [
      /sqlmap/i,
      /nmap/i,
      /nikto/i,
      /masscan/i
    ]

    user_agent = request.user_agent
    suspicious_user_agents.any? { |pattern| user_agent =~ pattern } if user_agent
  end

  # Configure response for throttled requests
  self.throttled_responder = lambda do |request|
    retry_after = 60
    if mfa_management_request.call(request)
      # Rack::Attack starts a new counter on each period boundary.
      match = request.env.fetch("rack.attack.match_data")
      period = match.fetch(:period)
      rack_wait = period - (match.fetch(:epoch_time) % period)
      # The same submissions may also have exhausted the account's rolling limit.
      account_wait = User.mfa_password_window(signed_in_user_id.call(request)).retry_after
      retry_after = [ rack_wait, account_wait ].compact.max

      if MfaController.html_submission?(ActionDispatch::Request.new(request.env))
        request.env["sure.mfa_retry_after"] = retry_after
        next MfaController.action(:rate_limited).call(request.env)
      end
    end

    [
      429, # status
      {
        "Content-Type" => "application/json",
        "Retry-After" => retry_after.to_s
      },
      [ { error: "Rate limit exceeded. Try again later." }.to_json ]
    ]
  end

  # Configure response for blocked requests
  self.blocklisted_responder = lambda do |request|
    [
      403, # status
      { "Content-Type" => "application/json" },
      [ { error: "Request blocked." }.to_json ]
    ]
  end
end
