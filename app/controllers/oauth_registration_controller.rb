class OauthRegistrationController < ApplicationController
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

    app = Doorkeeper::Application.new(
      name: client_name,
      redirect_uri: redirect_uris.join("\n"),
      confidential: false,
      # Dynamic client registration is public, so issue an MCP-only scope
      # rather than the global API read_write scope. McpController accepts this
      # scope, while /api/v1 keeps rejecting it for normal JSON API access.
      scopes: "mcp:read_write"
    )

    if app.save
      render json: {
        client_id: app.uid,
        client_name: app.name,
        redirect_uris: app.redirect_uri.split("\n"),
        grant_types: [ "authorization_code", "refresh_token" ],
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

    def registration_error_description(error)
      case error
      when :redirect_uris_required
        "redirect_uris is required"
      else
        t("oauth.registration.#{error}")
      end
    end
end
