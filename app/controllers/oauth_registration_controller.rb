class OauthRegistrationController < ApplicationController
  include OauthBase

  VALID_SCOPES = OauthBase.mcp_scopes
  # Least privilege by default: a client that does not ask for read_write does
  # not get it. A client that wants MCP writes must say so explicitly.
  DEFAULT_SCOPE = "read"

  skip_authentication
  skip_before_action :verify_authenticity_token
  skip_before_action :require_onboarding_and_upgrade, raise: false
  skip_before_action :set_default_chat, raise: false
  skip_before_action :detect_os, raise: false

  rescue_from ActionDispatch::Http::Parameters::ParseError do
    render json: {
      error: "invalid_client_metadata",
      error_description: "Invalid JSON"
    }, status: :bad_request
  end

  # Registers a public OAuth client from MCP dynamic client registration.
  def create
    body = JSON.parse(request.raw_post)

    redirect_uris = Oauth::ClientMetadataValidator.normalize_redirect_uris(body["redirect_uris"])
    client_name = body["client_name"].presence || "MCP Client"

    if (error = Oauth::ClientMetadataValidator.error_for(redirect_uris: redirect_uris, client_name: client_name))
      render json: {
        error: "invalid_client_metadata",
        error_description: registration_error_description(error)
      }, status: :bad_request
      return
    end

    scope = resolve_requested_scope(body["scope"])

    app = Doorkeeper::Application.new(
      name: client_name,
      redirect_uri: redirect_uris.join("\n"),
      confidential: false,
      scopes: scope
    )

    if app.save
      render json: {
        client_id: app.uid,
        client_name: app.name,
        redirect_uris: app.redirect_uri.split("\n"),
        grant_types: [ "authorization_code" ],
        # RFC 7591 §3.2.1: when the server substitutes a metadata value —
        # here, the requested scope defaulted, narrowed, or reordered — it
        # MUST return the value actually registered, so a client can tell
        # "no scope sent, got read" from "sent read_write, got read_write"
        # instead of finding out later as missing tools.
        scope: app.scopes.to_s,
        token_endpoint_auth_method: "none"
      }, status: :created
    else
      render json: {
        error: "invalid_client_metadata",
        error_description: app.errors.full_messages.join(", ")
      }, status: :bad_request
    end
  rescue JSON::ParserError
    render json: {
      error: "invalid_client_metadata",
      error_description: "Invalid JSON"
    }, status: :bad_request
  end

  private

    # RFC 7591 §2's "scope" is a space-delimited string ("read read_write"),
    # but tolerate an array too rather than reject it outright. Blank/absent
    # falls back to DEFAULT_SCOPE.
    #
    # Scopes outside VALID_SCOPES are dropped, not rejected (RFC 7591 §3.2.1
    # lets the server substitute what it registers): real clients send generic
    # scopes such as "openid", "profile" or "mcp", and rejecting them would
    # leave the user no way to connect at all. Dropping can only narrow what is
    # granted — never widen it — and a client that wanted more than it got can
    # see the scope actually registered in the response body. If nothing valid
    # is left, the client gets DEFAULT_SCOPE.
    #
    # Preserves exactly what was requested (deduped) rather than collapsing
    # to "read_write" whenever it's present: Doorkeeper's ScopeChecker
    # validates a later /oauth/authorize?scope=... request against the
    # app's OWN registered scopes in preference to the server defaults, so a
    # client that registered with only "read_write" stored can never
    # subsequently request just "read" for that app. Keeping "read" in the
    # stored set when the client asked for it avoids foreclosing that.
    def resolve_requested_scope(raw)
      return DEFAULT_SCOPE if raw.blank?

      requested = Array(raw).join(" ").split.uniq
      ignored = requested - VALID_SCOPES
      Rails.logger.info "[MCP] Ignored unsupported scope(s) at client registration: #{ignored.join(', ')}" if ignored.any?

      (requested & VALID_SCOPES).join(" ").presence || DEFAULT_SCOPE
    end

    def registration_error_description(error)
      case error
      when :redirect_uris_required
        "redirect_uris is required"
      else
        t("oauth.registration.#{error}")
      end
    end
end
