class McpController < ApplicationController
  include OauthBase

  PROTOCOL_VERSION = "2025-06-18"
  SUPPORTED_PROTOCOL_VERSIONS = [ "2025-03-26", PROTOCOL_VERSION ].freeze
  MCP_SESSION_TTL = 1.day
  SESSION_VERIFIER = :mcp_session
  REQUIRED_SCOPE = "mcp:read_write"

  # Skip session-based auth and CSRF — this is a token-authenticated API
  skip_authentication
  skip_before_action :verify_authenticity_token
  skip_before_action :require_onboarding_and_upgrade
  skip_before_action :set_default_chat
  skip_before_action :detect_os

  before_action :authenticate_mcp_token!
  localize_after_authentication
  after_action :set_mcp_response_headers

  def handle
    body = parse_request_body
    return if performed?

    unless valid_jsonrpc?(body)
      render_jsonrpc_error(body.is_a?(Hash) ? body["id"] : nil, -32600, "Invalid Request")
      return
    end

    request_id = body["id"]

    # JSON-RPC notifications omit the id field, so there's nothing to answer. MCP's Streamable
    # HTTP transport says a server that accepts one returns 202 Accepted with no body; proxies
    # such as Pipelock's MCP reverse proxy reject any other status, which ends the handshake.
    unless body.key?("id")
      session_id = mcp_request_header("Mcp-Session-Id").presence
      return head(:not_found) if session_id && !valid_mcp_session?(session_id)

      return head(:accepted)
    end

    result = dispatch_jsonrpc(request_id, body["method"], body["params"])
    return if performed?

    render json: { jsonrpc: "2.0", id: request_id, result: result }
  end

  # MCP's Streamable HTTP transport also uses GET (SSE stream) and DELETE
  # (session termination) on this endpoint. Sure serves neither, so answer
  # 405 Method Not Allowed: an unrouted 404 makes clients treat the session
  # as dropped. A supplied session id that does not belong to the authenticated
  # user is answered 404 instead, so the client knows to initialize a new session.
  def method_not_allowed
    session_id = mcp_request_header("Mcp-Session-Id").presence
    return head :not_found if session_id && !valid_mcp_session?(session_id)

    response.set_header("Allow", "POST")
    head :method_not_allowed
  end

  private

    def parse_request_body
      JSON.parse(request.raw_post)
    rescue JSON::ParserError
      render_jsonrpc_error(nil, -32700, "Parse error")
      nil
    end

    def valid_jsonrpc?(body)
      body.is_a?(Hash) && body["jsonrpc"] == "2.0" && body["method"].present?
    end

    def dispatch_jsonrpc(request_id, method, params)
      return unless prepare_mcp_request_context(request_id, method, params)

      unless params.nil? || params.is_a?(Hash)
        render_jsonrpc_error(request_id, -32602, t("mcp.errors.invalid_params"))
        return nil
      end

      case method
      when "initialize"
        handle_initialize(params)
      when "ping"
        {}
      when "tools/list"
        handle_tools_list
      when "tools/call"
        handle_tools_call(request_id, params)
      else
        render_jsonrpc_error(request_id, -32601, "Method not found: #{method}")
        nil
      end
    end

    def handle_initialize(params)
      @mcp_protocol_version = negotiated_protocol_version(params)
      @mcp_session_id = generate_mcp_session_id(mcp_user.id)
      # Mirror the signed id into the legacy cache entry so workers still on the
      # old code can validate it during a rolling deploy or after a rollback.
      # New workers verify the signature, so a cache failure must not break the
      # handshake — this write is best effort.
      mirror_legacy_session_id(@mcp_session_id)

      {
        protocolVersion: @mcp_protocol_version,
        capabilities: { tools: {} },
        serverInfo: { name: "sure", version: "1.0" },
        sessionId: @mcp_session_id
      }
    end

    def handle_tools_list
      tools = Assistant.function_classes(mcp_user).map do |fn_class|
        fn_instance = fn_class.new(mcp_user)
        {
          name: fn_instance.name,
          description: fn_instance.description,
          inputSchema: fn_instance.params_schema
        }
      end

      { tools: tools }
    end

    def handle_tools_call(request_id, params)
      name = params&.dig("name")
      arguments = params&.dig("arguments") || {}

      # Scoped to the authenticated user so a tool hidden from tools/list is not
      # callable by guessing its name — a non-preview caller gets the same
      # "Unknown tool" response as for a name that does not exist.
      fn_class = Assistant.function_classes(mcp_user).find { |fc| fc.name == name }

      unless fn_class
        render_jsonrpc_error(request_id, -32602, "Unknown tool: #{name}")
        return nil
      end

      Usage.capture("mcp_call_served_daily")

      # A tool with an AI feature runs in the worker. One with no route keeps
      # its own fallback (search_family_files' metadata search) on this thread.
      if fn_class.ai_feature && Ai.available?(fn_class.ai_feature, family: mcp_user.family, user: mcp_user)
        result = Ai::ToolJob.run(fn_class, mcp_user, arguments)
      else
        result = fn_class.new(mcp_user).call(arguments)
      end

      tool_error = result.delete("tool_error") if result.is_a?(Hash)
      envelope = { content: [ { type: "text", text: result.to_json } ] }
      envelope[:isError] = true if tool_error
      envelope
    rescue => e
      Rails.logger.error "MCP tools/call error: #{e.class}: #{e.message}"

      # Whatever the tool raised, its message was written for a log, not for an
      # external client: a RecordNotFound carries the access-control SQL, and a
      # PG range error carries the column definition. The full text stays in the
      # log above, where an operator can read it.
      { content: [ { type: "text", text: { error: "The tool failed to run", tool: name }.to_json } ], isError: true }
    end

    def authenticate_mcp_token!
      auth_header = request.authorization.to_s
      token = auth_header[/\ABearer\s+(.+)\z/i, 1]&.strip&.presence # pipelock:ignore

      oauth_result = authenticate_via_doorkeeper(token) if token.present?
      return if oauth_result == :authorized
      return if token.present? && authenticate_via_env_token(token)

      if oauth_result == :insufficient_scope
        render_mcp_insufficient_scope
      else
        render_mcp_unauthorized
      end
    end

    def authenticate_via_doorkeeper(token)
      access_token = Doorkeeper::AccessToken.by_token(token)
      # Presenting a refreshed token proves the client received it, so retire
      # the refresh token it replaced, as doorkeeper_authorize! would.
      access_token&.revoke_previous_refresh_token!
      return :unauthorized unless access_token&.accessible?
      # Mobile tokens are API-only, even if their scopes permit MCP.
      return :unauthorized if MobileDevice.oauth_access_tokens.exists?(access_token.id)

      user = User.find_by(id: access_token.resource_owner_id)
      return :unauthorized unless user&.active?
      return :insufficient_scope unless mcp_scope_allowed?(access_token)

      setup_mcp_session(user)
      :authorized
    end

    def mcp_scope_allowed?(access_token)
      return true if access_token.scopes.include?(REQUIRED_SCOPE)

      access_token.scopes.include?("read_write") && Oauth::LegacyMcpScope.active?
    end

    def authenticate_via_env_token(token)
      expected = ENV["MCP_API_TOKEN"]
      return false unless expected.present?
      return false unless ActiveSupport::SecurityUtils.secure_compare(
        OpenSSL::Digest::SHA256.hexdigest(token),
        OpenSSL::Digest::SHA256.hexdigest(expected)
      )

      user = User.find_by_email_with_legacy_fallback(ENV["MCP_USER_EMAIL"])

      unless user&.active?
        Rails.logger.warn "[MCP] MCP_USER_EMAIL does not match an active user — check environment configuration"
        return false
      end

      setup_mcp_session(user)
      true
    end

    def setup_mcp_session(user)
      @mcp_user = user
      # Build a fresh session to avoid inheriting impersonation state from
      # existing sessions (Current.user resolves via active_impersonator_session
      # first, which could leak another user's data into MCP tool calls).
      Current.session = user.sessions.build(
        user_agent: request.user_agent,
        ip_address: request.ip
      )
    end

    def mcp_user
      @mcp_user
    end

    def prepare_mcp_request_context(request_id, method, params)
      return true if method == "initialize"

      @mcp_protocol_version = mcp_request_header("Mcp-Protocol-Version").presence || PROTOCOL_VERSION

      unless SUPPORTED_PROTOCOL_VERSIONS.include?(@mcp_protocol_version)
        render_jsonrpc_error(
          request_id,
          -32600,
          t("mcp.errors.unsupported_protocol_version", version: @mcp_protocol_version),
          status: :bad_request
        )
        return false
      end

      session_id = mcp_request_header("Mcp-Session-Id").presence
      return true unless session_id

      unless valid_mcp_session?(session_id)
        render_jsonrpc_error(request_id, -32600, t("mcp.errors.invalid_session_id"), status: :not_found)
        return false
      end

      @mcp_session_id = session_id
      true
    end

    def negotiated_protocol_version(params)
      requested_version = params&.dig("protocolVersion").presence || PROTOCOL_VERSION
      return requested_version if SUPPORTED_PROTOCOL_VERSIONS.include?(requested_version)

      PROTOCOL_VERSION
    end

    # Session ids are signed and carry the user id instead of living in Rails.cache.
    # Every request still authenticates the bearer token, so the id only needs to
    # bind a session to a user - not to a process, worker, or cache lifetime.
    def valid_mcp_session?(session_id)
      session = mcp_session_verifier.verified(session_id)
      if session.is_a?(Hash) && session["uid"].present?
        return false unless session["uid"] == mcp_user.id

        # Refresh the legacy cache copy on use, so workers still on the old code
        # keep accepting an active session for the whole mixed-version window.
        mirror_legacy_session_id(session_id)
        return true
      end

      # Sessions issued before this change were UUIDs stored in Rails.cache. Keep
      # accepting them with the same sliding expiry so connected clients are not
      # abruptly disconnected by an upgrade.
      return false unless Rails.cache.read(mcp_session_cache_key(session_id)) == mcp_user.id

      write_mcp_session(session_id)
      true
    end

    def write_mcp_session(session_id)
      Rails.cache.write(mcp_session_cache_key(session_id), mcp_user.id, expires_in: MCP_SESSION_TTL)
    end

    def mcp_session_cache_key(session_id)
      "mcp:session:#{session_id}"
    end

    def generate_mcp_session_id(user_id)
      mcp_session_verifier.generate({ "sid" => SecureRandom.hex(16), "uid" => user_id })
    end

    def mcp_session_verifier
      Rails.application.message_verifier(SESSION_VERIFIER)
    end

    def mirror_legacy_session_id(session_id)
      write_mcp_session(session_id)
    rescue => e
      Rails.logger.warn "[MCP] Could not mirror session id to cache: #{e.class}: #{e.message}"
    end

    def mcp_request_header(name)
      request.headers[name] || request.get_header("HTTP_#{name.upcase.tr('-', '_')}")
    end

    def render_mcp_unauthorized
      response.set_header(
        "WWW-Authenticate",
        "Bearer resource_metadata=\"#{configured_base_url}/.well-known/oauth-protected-resource/mcp\", scope=\"#{REQUIRED_SCOPE}\""
      )
      render json: { error: "unauthorized" }, status: :unauthorized
    end

    def render_mcp_insufficient_scope
      response.set_header(
        "WWW-Authenticate",
        "Bearer resource_metadata=\"#{configured_base_url}/.well-known/oauth-protected-resource/mcp\", error=\"insufficient_scope\", scope=\"#{REQUIRED_SCOPE}\""
      )
      render json: {
        error: "insufficient_scope",
        error_description: t("mcp.errors.insufficient_scope"),
        scope: REQUIRED_SCOPE
      }, status: :forbidden
    end

    def render_jsonrpc_error(id, code, message, status: :ok, data: nil)
      error = { code: code, message: message }
      error[:data] = data if data

      render json: {
        jsonrpc: "2.0",
        id: id,
        error: error
      }, status: status
    end

    def set_mcp_response_headers
      response.set_header("Mcp-Protocol-Version", @mcp_protocol_version || PROTOCOL_VERSION)
      response.set_header("Mcp-Session-Id", @mcp_session_id) if @mcp_session_id.present?
    end
end
