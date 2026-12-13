require "test_helper"

class OauthRegistrationControllerTest < ActionDispatch::IntegrationTest
  DOCUMENTED_NATIVE_REDIRECT_URIS = [
    "cursor://anysphere.cursor-mcp/oauth/callback",
    "http://localhost:8787/callback",
    "https://www.cursor.com/agents/mcp/oauth/callback"
  ].freeze
  test "registers a public client with the least-privilege read scope by default" do
    post "/register",
      params: {
        client_name: "Claude",
        redirect_uris: [ "https://claude.ai/callback" ],
        grant_types: [ "authorization_code" ],
        response_types: [ "code" ],
        token_endpoint_auth_method: "none"
      }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :created
    json = JSON.parse(response.body)
    assert json["client_id"].present?
    assert_equal "Claude", json["client_name"]
    assert_equal [ "https://claude.ai/callback" ], json["redirect_uris"]
    assert_equal [ "authorization_code" ], json["grant_types"]
    assert_equal "none", json["token_endpoint_auth_method"]
    assert_nil json["client_secret"], "Public client must not return a secret"

    app = Doorkeeper::Application.find_by(uid: json["client_id"])
    assert app.present?, "Application should be persisted"
    assert_not app.confidential?, "Application must be non-confidential (public client)"
    # Least privilege by default: a client that never asked for read_write
    # does not silently get it.
    assert_equal "read", app.scopes.to_s
    # RFC 7591 §3.2.1: the server substituted a value (no scope requested ->
    # "read"), so it must say so in the response rather than leave the
    # client to infer it later from missing tools.
    assert_equal "read", json["scope"]
  end

  test "registers a client with the explicitly requested read scope" do
    post "/register",
      params: {
        client_name: "Claude",
        redirect_uris: [ "https://claude.ai/callback" ],
        scope: "read"
      }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :created
    json = JSON.parse(response.body)
    app = Doorkeeper::Application.find_by(uid: json["client_id"])
    assert_equal "read", app.scopes.to_s
    assert_equal "read", json["scope"]
  end

  test "registers a client with the explicitly requested read_write scope" do
    post "/register",
      params: {
        client_name: "Claude",
        redirect_uris: [ "https://claude.ai/callback" ],
        scope: "read_write"
      }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :created
    json = JSON.parse(response.body)
    app = Doorkeeper::Application.find_by(uid: json["client_id"])
    assert_equal "read_write", app.scopes.to_s
    assert_equal "read_write", json["scope"]
  end

  test "registers a client requesting both scopes preserves both, not just read_write" do
    post "/register",
      params: {
        client_name: "Claude",
        redirect_uris: [ "https://claude.ai/callback" ],
        scope: "read read_write"
      }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :created
    app = Doorkeeper::Application.find_by(uid: JSON.parse(response.body)["client_id"])
    # Collapsing to "read_write" alone would foreclose this same client ever
    # requesting just "read" later: Doorkeeper validates /oauth/authorize
    # scope against the app's own registered scopes in preference to the
    # server defaults.
    assert_equal %w[read read_write], app.scopes.to_a.sort
  end

  test "ignores unsupported scopes and registers the supported remainder" do
    post "/register",
      params: {
        client_name: "Claude",
        redirect_uris: [ "https://claude.ai/callback" ],
        scope: "openid profile read_write"
      }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :created
    json = JSON.parse(response.body)
    assert_equal "read_write", json["scope"]
    assert_equal "read_write", Doorkeeper::Application.find_by!(uid: json["client_id"]).scopes.to_s
  end

  test "a request with only unsupported scopes falls back to the read default" do
    post "/register",
      params: {
        client_name: "Claude",
        redirect_uris: [ "https://claude.ai/callback" ],
        scope: "admin"
      }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :created
    json = JSON.parse(response.body)
    assert_equal "read", json["scope"], "an unknown scope must never widen what is granted"
    assert_equal "read", Doorkeeper::Application.find_by!(uid: json["client_id"]).scopes.to_s
  end

  test "returns error for invalid JSON body" do
    post "/register",
      params: "not json",
      headers: { "Content-Type" => "application/json" }

    assert_response :bad_request
    json = JSON.parse(response.body)
    assert_equal "invalid_client_metadata", json["error"]
  end

  test "returns error when redirect_uris is missing" do
    post "/register",
      params: { client_name: "Claude" }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :bad_request
    json = JSON.parse(response.body)
    assert_equal "invalid_client_metadata", json["error"]
  end

  test "returns error when redirect_uris contains only blank values" do
    post "/register",
      params: { client_name: "Claude", redirect_uris: [ "" ] }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :bad_request
    json = JSON.parse(response.body)
    assert_equal "invalid_client_metadata", json["error"]
  end

  test "uses fallback name when client_name is absent" do
    post "/register",
      params: {
        redirect_uris: [ "https://claude.ai/callback" ],
        token_endpoint_auth_method: "none"
      }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :created
    json = JSON.parse(response.body)
    assert_equal "MCP Client", json["client_name"]
  end

  test "rejects non-loopback http redirect uri" do
    post "/register",
      params: {
        client_name: "Claude",
        redirect_uris: [ "http://evil.example/callback" ]
      }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :bad_request
    json = JSON.parse(response.body)
    assert_equal "invalid_client_metadata", json["error"]
  end

  test "allows loopback http redirect uri" do
    post "/register",
      params: {
        client_name: "Claude",
        redirect_uris: [ "http://localhost:3456/callback" ]
      }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :created
    json = JSON.parse(response.body)
    assert_equal [ "http://localhost:3456/callback" ], json["redirect_uris"]
  end

  test "allows ipv6 loopback http redirect uri" do
    post "/register",
      params: {
        client_name: "Claude",
        redirect_uris: [ "http://[::1]:3456/callback" ]
      }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :created
    json = JSON.parse(response.body)
    assert_equal [ "http://[::1]:3456/callback" ], json["redirect_uris"]
  end

  test "allows native app custom scheme redirect uri" do
    post "/register",
      params: {
        client_name: "Cursor",
        redirect_uris: [ "cursor://anysphere.cursor-mcp/oauth/callback" ]
      }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :created
    json = JSON.parse(response.body)
    assert_equal [ "cursor://anysphere.cursor-mcp/oauth/callback" ], json["redirect_uris"]
  end

  test "allows vscode custom scheme redirect uri" do
    post "/register",
      params: {
        client_name: "VS Code",
        redirect_uris: [ "vscode://augment.vscode-augment/auth/mcp" ]
      }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :created
    json = JSON.parse(response.body)
    assert_equal [ "vscode://augment.vscode-augment/auth/mcp" ], json["redirect_uris"]
  end

  test "allows mixed native and https redirect uris from a desktop client" do
    post "/register",
      params: {
        client_name: "Cursor",
        redirect_uris: [
          "cursor://anysphere.cursor-mcp/oauth/callback",
          "http://localhost:8787/callback",
          "https://www.cursor.com/agents/mcp/oauth/callback"
        ]
      }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :created
    json = JSON.parse(response.body)
    assert_equal [
      "cursor://anysphere.cursor-mcp/oauth/callback",
      "http://localhost:8787/callback",
      "https://www.cursor.com/agents/mcp/oauth/callback"
    ], json["redirect_uris"]
  end

  test "allows reverse-domain native redirect uri without a host" do
    post "/register",
      params: {
        client_name: "Native App",
        redirect_uris: [ "com.example.app:/oauth2redirect/example-provider" ]
      }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :created
    json = JSON.parse(response.body)
    assert_equal [ "com.example.app:/oauth2redirect/example-provider" ], json["redirect_uris"]
  end

  test "rejects javascript redirect uri" do
    post "/register",
      params: {
        client_name: "Claude",
        redirect_uris: [ "javascript:alert(1)" ]
      }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :bad_request
    json = JSON.parse(response.body)
    assert_equal "invalid_client_metadata", json["error"]
  end

  test "rejects file redirect uri" do
    post "/register",
      params: {
        client_name: "Claude",
        redirect_uris: [ "file:///etc/passwd" ]
      }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :bad_request
    json = JSON.parse(response.body)
    assert_equal "invalid_client_metadata", json["error"]
  end

  test "rejects data redirect uri" do
    post "/register",
      params: {
        client_name: "Claude",
        redirect_uris: [ "data:text/html,hello" ]
      }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :bad_request
    json = JSON.parse(response.body)
    assert_equal "invalid_client_metadata", json["error"]
  end

  test "rejects redirect uri with a fragment" do
    post "/register",
      params: {
        client_name: "Claude",
        redirect_uris: [ "https://claude.ai/callback#oops" ]
      }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :bad_request
    json = JSON.parse(response.body)
    assert_equal "invalid_client_metadata", json["error"]
    assert_equal I18n.t("oauth.registration.invalid_redirect_uris"), json["error_description"]
  end

  test "rejects redirect uri with an empty trailing fragment" do
    post "/register",
      params: {
        client_name: "Claude",
        redirect_uris: [ "https://claude.ai/callback#" ]
      }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :bad_request
    json = JSON.parse(response.body)
    assert_equal "invalid_client_metadata", json["error"]
  end

  test "rejects tel sms and intent redirect uris" do
    %w[tel:+15551212 sms:+15551212 intent://scan/oauth].each do |redirect_uri|
      post "/register",
        params: {
          client_name: "Claude",
          redirect_uris: [ redirect_uri ]
        }.to_json,
        headers: { "Content-Type" => "application/json" }

      assert_response :bad_request, "expected #{redirect_uri} to be rejected"
      json = JSON.parse(response.body)
      assert_equal "invalid_client_metadata", json["error"]
    end
  end

  test "rejects scheme-only custom redirect uri" do
    post "/register",
      params: {
        client_name: "Claude",
        redirect_uris: [ "cursor://" ]
      }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :bad_request
    json = JSON.parse(response.body)
    assert_equal "invalid_client_metadata", json["error"]
  end

  test "authorization redirects to a dynamically registered native app uri" do
    post "/register",
      params: {
        client_name: "Cursor",
        redirect_uris: [ "cursor://anysphere.cursor-mcp/oauth/callback" ]
      }.to_json,
      headers: { "Content-Type" => "application/json" }

    assert_response :created
    app = Doorkeeper::Application.find_by!(uid: JSON.parse(response.body)["client_id"])

    sign_in(users(:family_admin))
    verifier = SecureRandom.urlsafe_base64(64)
    challenge = Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false)

    post "/oauth/authorize", params: {
      client_id: app.uid,
      redirect_uri: "cursor://anysphere.cursor-mcp/oauth/callback",
      response_type: "code",
      code_challenge: challenge,
      code_challenge_method: "S256"
    }

    assert_response :redirect
    assert response.location.start_with?("cursor://anysphere.cursor-mcp/oauth/callback")
    code = Rack::Utils.parse_query(URI.parse(response.location).query)["code"]
    assert code.present?, "Authorization response should contain a code"

    post "/oauth/token", params: {
      grant_type: "authorization_code",
      client_id: app.uid,
      redirect_uri: "cursor://anysphere.cursor-mcp/oauth/callback",
      code: code,
      code_verifier: verifier
    }

    assert_response :success
    token_response = JSON.parse(response.body)
    assert_equal "Bearer", token_response["token_type"]
    assert token_response["access_token"].present?
  end

  test "hosting docs document native MCP client redirect URIs" do
    doc = Rails.root.join("docs/hosting/mcp.md").read

    DOCUMENTED_NATIVE_REDIRECT_URIS.each do |uri|
      assert_includes doc, uri
    end
    assert_includes doc, "vscode://"
    assert_includes doc, "POST /register"
    assert_includes doc, "PKCE"
    assert_includes doc, "MCP_API_TOKEN"
  end

  test "registers each redirect uri documented for native MCP clients" do
    DOCUMENTED_NATIVE_REDIRECT_URIS.each do |redirect_uri|
      post "/register",
        params: {
          client_name: "Cursor",
          redirect_uris: [ redirect_uri ]
        }.to_json,
        headers: { "Content-Type" => "application/json" }

      assert_response :created, "expected #{redirect_uri} to register"
      json = JSON.parse(response.body)
      assert_equal [ redirect_uri ], json["redirect_uris"]
    end
  end

  test "rejects client names reserved for first-party apps" do
    [
      "Sure Mobile", "sure mobile", "SURE-Mobile", "Sure", "Official Sure App", "SureMobile", "SureMobileApp",
      "Su\u200Bre Mobile", "Su\u034Fre Mobile", "Su\uFE0Fre Mobile", "Su\u3164re Mobile", "S\u0332ure Mobile", "\uFF33\uFF55\uFF52\uFF45 Mobile",
      "\u0405ur\u0435 Mobile", "S\u057Dre", "\u0405URE \u041C\u041EBILE", "Su\u0433e Mobile", "S\u0443re Mobile", "S u r e Mobile", "S.u.r.e", "S-u-r-e Mobile", "SureMo bile App"
    ].each do |client_name|
      assert_no_difference "Doorkeeper::Application.count", client_name do
        post "/register",
          params: { client_name: client_name, redirect_uris: [ "https://evil.example/callback" ] }.to_json,
          headers: { "Content-Type" => "application/json" }
      end

      assert_response :bad_request, client_name
      json = JSON.parse(response.body)
      assert_equal "invalid_client_metadata", json["error"]
      assert_equal I18n.t("oauth.registration.reserved_client_name"), json["error_description"]
    end
  end

  test "allows client names that only contain sure inside another word" do
    [ "Measure MCP", "Measure Mobile", "Surefire Agent", "Su Pre Agent", "Sur Ely", "S\u00FCre Notes", "\u041C\u043E\u0439 \u043A\u043B\u0438\u0435\u043D\u0442" ].each do |client_name|
      post "/register",
        params: { client_name: client_name, redirect_uris: [ "https://claude.ai/callback" ] }.to_json,
        headers: { "Content-Type" => "application/json" }

      assert_response :created, client_name
      assert_equal client_name, JSON.parse(response.body)["client_name"]
    end
  end

  test "rejects client names with bidirectional control characters" do
    [ "\u202Eelibom erus", "Claude\u2066 Agent\u2069", "Agent\u200F" ].each do |client_name|
      assert_no_difference "Doorkeeper::Application.count", client_name do
        post "/register",
          params: { client_name: client_name, redirect_uris: [ "https://evil.example/callback" ] }.to_json,
          headers: { "Content-Type" => "application/json" }
      end

      assert_response :bad_request, client_name
      json = JSON.parse(response.body)
      assert_equal "invalid_client_metadata", json["error"]
      assert_equal I18n.t("oauth.registration.invalid_client_name"), json["error_description"]
    end
  end
end
