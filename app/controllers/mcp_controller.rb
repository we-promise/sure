class McpController < ApplicationController
  include OauthBase

  PROTOCOL_VERSION = "2025-06-18"
  SUPPORTED_PROTOCOL_VERSIONS = [ "2025-03-26", PROTOCOL_VERSION ].freeze
  MCP_SESSION_TTL = 1.day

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
      render_jsonrpc_error(body&.dig("id"), -32600, "Invalid Request")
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

    # An explicit null id is not a notification or a usable request id.
    if request_id.nil?
      render_jsonrpc_error(nil, -32600, "Invalid Request")
      return
    end

    result = dispatch_jsonrpc(request_id, body["method"], body["params"])
    return if performed?

    render json: { jsonrpc: "2.0", id: request_id, result: result }
  end

  # MCP's Streamable HTTP transport also uses GET (SSE stream) and DELETE
  # (session termination) on this endpoint. Sure serves neither, so answer
  # 405 Method Not Allowed: an unrouted 404 makes clients treat the session
  # as dropped. A supplied session id that is no longer in the cache is
  # answered 404 instead, so the client knows to initialize a new session.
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
      # JSON-RPC 2.0 allows "params" to be an Array (positional) as well as an
      # Object; nothing Sure implements takes positional params, but every
      # downstream #dig call below assumes Hash semantics. Array#dig raises
      # TypeError on a String key, which would otherwise 500 a spec-legal
      # "params": [] instead of degrading to "no named params given".
      params = {} unless params.is_a?(Hash)

      return unless prepare_mcp_request_context(request_id, method, params)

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
      @mcp_session_id = SecureRandom.uuid
      write_mcp_session(@mcp_session_id, mcp_read_only? ? :read_only : :read_write)

      {
        protocolVersion: @mcp_protocol_version,
        capabilities: { tools: {} },
        serverInfo: { name: "sure", version: "1.0" },
        sessionId: @mcp_session_id
      }
    end

    def handle_tools_list
      tools = mcp_function_classes.map do |fn_class|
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

      # Scoped to mcp_function_classes, which already applies both the preview
      # gate and the read-only allowlist — a write tool hidden from tools/list
      # by either filter is equally unreachable here. A read-only caller who
      # knows a write tool's exact name gets the same "Unknown tool" response
      # as a name that does not exist; there is no separate "forbidden" path
      # that would confirm the tool exists.
      fn_class = mcp_function_classes.find { |fc| fc.name == name }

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
        result = Current.set(stored_exchange_rates_only: mcp_read_only?) do
          fn_class.new(mcp_user).call(arguments)
        end
      end

      tool_error = result.delete("tool_error") if result.is_a?(Hash)
      envelope = { content: [ { type: "text", text: result.to_json } ] }
      envelope[:isError] = true if tool_error
      envelope
    rescue ExchangeRate::MissingStoredRate => e
      details = { from_currency: e.from_currency, to_currency: e.to_currency, date: e.date.iso8601 }
      error = details.merge(error: "missing_exchange_rate", message: t("mcp.errors.missing_exchange_rate", **details))
      { content: [ { type: "text", text: error.to_json } ], isError: true }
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
      access_mode = doorkeeper_mcp_access_mode(access_token.scopes)
      return :insufficient_scope unless access_mode

      setup_mcp_session(user)
      @mcp_access_mode = access_mode
      :authorized
    end

    def doorkeeper_mcp_access_mode(scopes)
      return :read_write if scopes.include?(MCP_WRITE_SCOPE)
      return :read_only if scopes.include?(MCP_READ_SCOPE)
      return :read_write if scopes.include?("read_write") && Oauth::LegacyMcpScope.active?

      nil
    end

    # MCP_API_TOKEN_SCOPE lets a self-hosted install pin the static bearer
    # token to the same read/read_write levels OAuth uses, instead of a
    # separate second token. Unset keeps the historical default: full access,
    # so existing installs see no change. An explicit but unrecognized value
    # fails the authentication rather than silently granting read_write —
    # a typo here must never widen access.
    def authenticate_via_env_token(token)
      expected = ENV["MCP_API_TOKEN"]
      return false unless expected.present?
      return false unless ActiveSupport::SecurityUtils.secure_compare(
        OpenSSL::Digest::SHA256.hexdigest(token),
        OpenSSL::Digest::SHA256.hexdigest(expected)
      )

      scope = ENV["MCP_API_TOKEN_SCOPE"].presence || "read_write"
      unless MCP_STATIC_TOKEN_SCOPES.include?(scope)
        Rails.logger.warn "[MCP] MCP_API_TOKEN_SCOPE=#{scope.inspect} is invalid (must be \"read\" or \"read_write\") — check environment configuration"
        return false
      end

      user = User.find_by_email_with_legacy_fallback(ENV["MCP_USER_EMAIL"])

      unless user&.active?
        Rails.logger.warn "[MCP] MCP_USER_EMAIL does not match an active user — check environment configuration"
        return false
      end

      setup_mcp_session(user)
      @mcp_access_mode = scope == "read_write" ? :read_write : :read_only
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

    # A global kill-switch: when set, every connection is limited to read-only
    # tools regardless of how it authenticated (OAuth scope or the static
    # MCP_API_TOKEN_SCOPE). @mcp_access_mode alone covers the per-credential case.
    def mcp_read_only?
      ActiveModel::Type::Boolean.new.cast(ENV["MCP_READ_ONLY"]) || @mcp_access_mode == :read_only
    end

    # Single source of truth for both tools/list and tools/call: filtering only
    # tools/list would hide write tools from discovery while leaving them
    # callable by a client that already knows (or guesses) their name.
    #
    # Each class answers its own Assistant::Function.read_only? (false unless
    # explicitly overridden — see that base class), so classifying a tool is a
    # one-line change on the class itself rather than a list to keep in sync
    # here. A preview tool is still gated first by Assistant.function_classes:
    # being read-only never makes a tool reachable for a user without preview
    # features on.
    def mcp_function_classes
      classes = Assistant.function_classes(mcp_user)
      return classes unless mcp_read_only?

      classes.select(&:read_only?)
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

    # Backward-compatible with cache entries written before this patch, which
    # stored the bare user id (every credential was read_write back then, so
    # that is exactly what a legacy entry means — not an ambiguity to resolve
    # in the caller's favor). A session never grants more access than the
    # credential that created it: if the session was minted read-only, it stays
    # read-only for its full lifetime even if this request's own token is
    # read-write.
    def valid_mcp_session?(session_id)
      cached = Rails.cache.read(mcp_session_cache_key(session_id))

      user_id, session_access_mode =
        case cached
        when Hash
          mode = cached[:access_mode] || cached["access_mode"]
          [ cached[:user_id] || cached["user_id"], mode == "read_write" ? :read_write : :read_only ]
        when String, Integer
          # Pre-patch entries stored the bare id (a UUID string on this
          # schema); every credential was read_write back then.
          [ cached, :read_write ]
        end

      return false unless user_id.present? && user_id == mcp_user&.id

      @mcp_access_mode = :read_only if session_access_mode == :read_only
      # Sliding expiry renews the session's original cap, not this request's scope.
      write_mcp_session(session_id, session_access_mode)
      true
    end

    def negotiated_protocol_version(params)
      requested_version = params&.dig("protocolVersion").presence || PROTOCOL_VERSION
      return requested_version if SUPPORTED_PROTOCOL_VERSIONS.include?(requested_version)

      PROTOCOL_VERSION
    end

    def write_mcp_session(session_id, access_mode)
      Rails.cache.write(
        mcp_session_cache_key(session_id),
        { user_id: mcp_user.id, access_mode: access_mode.to_s },
        expires_in: MCP_SESSION_TTL
      )
    end

    def mcp_session_cache_key(session_id)
      "mcp:session:#{session_id}"
    end

    def mcp_request_header(name)
      request.headers[name] || request.get_header("HTTP_#{name.upcase.tr('-', '_')}")
    end

    # scope="mcp:read" tells a client what to request first: the minimum needed to
    # get in the door at all. Least privilege by default, guided by the server
    # rather than left to whatever the client happens to default to.
    def render_mcp_unauthorized
      response.set_header(
        "WWW-Authenticate",
        # The resource-scoped metadata document, not the root one: its
        # "resource" field is "<base>/mcp", matching the identifier a client
        # constructs this exact URL from (RFC 9728 §3.3) — pointing at the
        # root path here would advertise a document whose "resource" doesn't
        # match, which spec-strict clients (e.g. the official TypeScript SDK)
        # reject outright.
        "Bearer resource_metadata=\"#{configured_base_url}/.well-known/oauth-protected-resource/mcp\", scope=\"#{MCP_READ_SCOPE}\""
      )
      render json: { error: "unauthorized" }, status: :unauthorized
    end

    def render_mcp_insufficient_scope
      response.set_header(
        "WWW-Authenticate",
        "Bearer resource_metadata=\"#{configured_base_url}/.well-known/oauth-protected-resource/mcp\", error=\"insufficient_scope\", scope=\"#{MCP_READ_SCOPE}\""
      )
      render json: {
        error: "insufficient_scope",
        error_description: t("mcp.errors.mcp_access_required"),
        scope: MCP_READ_SCOPE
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
