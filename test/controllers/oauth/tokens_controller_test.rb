require "test_helper"

class Oauth::TokensControllerTest < ActionDispatch::IntegrationTest
  REDIRECT_URI = "https://client.example.com/callback".freeze

  setup do
    @user = users(:family_member)
    @oauth_app = Doorkeeper::Application.create!(name: "Token endpoint", redirect_uri: REDIRECT_URI, scopes: "read read_write")
  end

  test "refresh issues a successor for the same user, client and scopes" do
    token = issue_token

    post_refresh token.plaintext_refresh_token

    assert_response :success
    successor = Doorkeeper::AccessToken.by_token(response.parsed_body["access_token"])
    assert_equal @user.id, successor.resource_owner_id
    assert_equal @oauth_app.id, successor.application_id
    assert_equal "read_write", successor.scopes.to_s
    assert_not token.reload.revoked?, "the predecessor stays valid until the successor is first used"
  end

  test "using a refreshed token at /mcp retires the token it replaced" do
    @oauth_app.update!(scopes: "mcp:read_write")
    replaced = refresh!(issue_token(scopes: "mcp:read_write").plaintext_refresh_token)
    current = refresh!(replaced["refresh_token"])

    post "/mcp", params: { jsonrpc: "2.0", id: 1, method: "initialize" }.to_json,
      headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{current["access_token"]}" }
    assert_response :success

    assert_retired(replaced)
  end

  test "using a refreshed token at the API retires the token it replaced" do
    replaced = refresh!(issue_token.plaintext_refresh_token)
    current = refresh!(replaced["refresh_token"])

    get "/api/v1/test", headers: { "Authorization" => "Bearer #{current["access_token"]}" }
    assert_response :success

    assert_retired(replaced)
  end

  test "refresh is refused once the user is inactive, even if their tokens were not revoked" do
    token = issue_token
    @user.update_column(:active, false)

    assert_no_difference -> { Doorkeeper::AccessToken.count } do
      post_refresh token.plaintext_refresh_token
    end

    assert_response :bad_request
    assert_equal "invalid_grant", response.parsed_body["error"]
  end

  test "refresh is refused when the token's user no longer exists" do
    token = issue_token(resource_owner_id: SecureRandom.uuid)

    assert_no_difference -> { Doorkeeper::AccessToken.count } do
      post_refresh token.plaintext_refresh_token
    end

    assert_response :bad_request
    assert_equal "invalid_grant", response.parsed_body["error"]
  end

  test "refresh is refused when the token disappears before the user lock is taken" do
    token = issue_token
    Doorkeeper::AccessToken.any_instance.stubs(:reload).raises(ActiveRecord::RecordNotFound)

    assert_no_difference -> { Doorkeeper::AccessToken.count } do
      post_refresh token.plaintext_refresh_token
    end

    assert_response :bad_request
    assert_equal "invalid_grant", response.parsed_body["error"]
  end

  test "an unknown refresh token gets Doorkeeper's own error" do
    post_refresh "not-a-refresh-token"

    assert_response :bad_request
    assert_equal "invalid_grant", response.parsed_body["error"]
  end

  test "an authorization code is exchanged for a token" do
    grant = issue_grant

    post_code grant.plaintext_token

    assert_response :success
    assert_equal @user.id, Doorkeeper::AccessToken.by_token(response.parsed_body["access_token"]).resource_owner_id
    assert grant.reload.revoked?
  end

  test "an authorization code is refused once the user is inactive" do
    grant = issue_grant
    @user.update_column(:active, false)

    assert_no_difference -> { Doorkeeper::AccessToken.count } do
      post_code grant.plaintext_token
    end

    assert_response :bad_request
    assert_equal "invalid_grant", response.parsed_body["error"]
  end

  test "client credentials, which carry no user, are left to Doorkeeper" do
    post "/oauth/token", params: {
      grant_type: "client_credentials",
      client_id: @oauth_app.uid,
      client_secret: @oauth_app.plaintext_secret
    }

    assert_response :success
    assert_nil Doorkeeper::AccessToken.by_token(response.parsed_body["access_token"]).resource_owner_id
  end

  private

    def issue_token(resource_owner_id: @user.id, scopes: "read_write")
      Doorkeeper::AccessToken.create!( # pipelock:ignore
        application: @oauth_app,
        resource_owner_id: resource_owner_id,
        scopes: scopes,
        expires_in: 2.hours,
        use_refresh_token: true
      )
    end

    def issue_grant
      Doorkeeper::AccessGrant.create!(
        application: @oauth_app,
        resource_owner_id: @user.id,
        redirect_uri: REDIRECT_URI,
        scopes: "read_write",
        expires_in: 10.minutes
      )
    end

    def post_refresh(refresh_token)
      post "/oauth/token", params: {
        grant_type: "refresh_token",
        refresh_token: refresh_token,
        client_id: @oauth_app.uid,
        client_secret: @oauth_app.plaintext_secret
      }
    end

    def refresh!(refresh_token)
      post_refresh refresh_token
      assert_response :success
      response.parsed_body
    end

    def assert_retired(token_response)
      assert Doorkeeper::AccessToken.by_token(token_response["access_token"]).revoked?

      post_refresh token_response["refresh_token"]

      assert_response :bad_request
      assert_equal "invalid_grant", response.parsed_body["error"]
    end

    def post_code(code)
      post "/oauth/token", params: {
        grant_type: "authorization_code",
        code: code,
        redirect_uri: REDIRECT_URI,
        client_id: @oauth_app.uid,
        client_secret: @oauth_app.plaintext_secret
      }
    end
end

require "test_helper"

class Oauth::LegacyMcpTokensControllerTest < ActionDispatch::IntegrationTest
  setup do
    started_at = Time.current.utc.change(usec: 0)
    Setting.create!(var: "mcp_legacy_scope_transition", value: true, created_at: started_at)
    @deadline = started_at + 90.days
    @oauth_application = Doorkeeper::Application.create!(
      name: "Migrated MCP Client",
      redirect_uri: "https://claude.ai/callback",
      confidential: false,
      scopes: "mcp:read_write"
    )
    @token = create_token(scopes: "read_write")
  end

  test "expired access tokens retain their scope when refreshed after application migration" do
    travel_to @deadline - 1.day
    @token.update!(created_at: 2.years.ago)
    assert @token.expired?

    refresh

    assert_response :ok
    body = JSON.parse(response.body)
    assert_equal "read_write", body["scope"]
    refreshed = Doorkeeper::AccessToken.by_token(body.fetch("access_token"))
    assert refreshed.accessible?
    assert_equal @oauth_application.id, refreshed.application_id
    assert_equal @token.resource_owner_id, refreshed.resource_owner_id
  end

  test "an implicit refresh cannot retain legacy API access at the cutoff" do
    travel_to @deadline
    assert_no_difference "Doorkeeper::AccessToken.count" do
      refresh
    end
    assert_response :bad_request
    assert_equal "invalid_scope", response.parsed_body["error"]
  end

  test "API refresh enforces the same legacy window as OAuth" do
    [ -1, 0, 1 ].each do |offset|
      travel_to(@deadline + offset.seconds) do
        token = create_token(scopes: "read_write")
        post "/api/v1/auth/refresh", params: { refresh_token: token.plaintext_refresh_token }
        if offset.negative?
          assert_response :success
          assert_equal "read_write", Doorkeeper::AccessToken.by_token(response.parsed_body.fetch("access_token")).scopes.to_s
        else
          assert_response :unauthorized
          assert_not token.reload.revoked?
        end
      end
    end
  end

  test "unrelated public API applications can still refresh after the cutoff" do
    @oauth_application.update!(scopes: "read_write")
    travel_to @deadline + 1.day
    refresh
    assert_response :ok
    assert_equal "read_write", response.parsed_body["scope"]
  end

  test "an explicit refresh cannot retain legacy API access after the cutoff" do
    travel_to @deadline + 1.second
    assert_no_difference "Doorkeeper::AccessToken.count" do
      refresh(scope: "read_write")
    end
    assert_response :bad_request
    assert_equal "invalid_scope", response.parsed_body["error"]
  end

  test "does not override an explicitly requested scope" do
    assert_no_difference "Doorkeeper::AccessToken.count" do
      refresh(scope: "mcp:read_write")
    end

    assert_response :bad_request
    assert_equal "invalid_scope", JSON.parse(response.body)["error"]
  end

  test "does not override an explicitly requested scopes alias" do
    assert_no_difference "Doorkeeper::AccessToken.count" do
      refresh(scopes: "mcp:read_write")
    end

    assert_response :bad_request
    assert_equal "invalid_scope", JSON.parse(response.body)["error"]
  end

  test "rejects refresh credentials belonging to a different client" do
    other_app = Doorkeeper::Application.create!(
      name: "Other MCP Client",
      redirect_uri: "https://other.example/callback",
      confidential: false,
      scopes: "mcp:read_write"
    )

    assert_no_difference "Doorkeeper::AccessToken.count" do
      refresh(client_id: other_app.uid)
    end

    assert_response :bad_request
    assert_equal "invalid_grant", JSON.parse(response.body)["error"]
  end

  test "rejects revoked refresh credentials" do
    @token.revoke

    assert_no_difference "Doorkeeper::AccessToken.count" do
      refresh
    end

    assert_response :bad_request
    assert_equal "invalid_grant", JSON.parse(response.body)["error"]
  end

  test "rejects unknown refresh credentials" do
    assert_no_difference "Doorkeeper::AccessToken.count" do
      refresh(refresh_token: SecureRandom.hex(32))
    end

    assert_response :bad_request
    assert_equal "invalid_grant", JSON.parse(response.body)["error"]
  end

  test "MCP-only tokens keep their scope on refresh" do
    token = create_token(scopes: "mcp:read_write")

    refresh(refresh_token: token.plaintext_refresh_token)

    assert_response :ok
    assert_equal "mcp:read_write", JSON.parse(response.body)["scope"]
  end

  private

    def create_token(scopes:)
      Doorkeeper::AccessToken.create!( # pipelock:ignore
        application: @oauth_application,
        resource_owner_id: users(:family_admin).id,
        scopes: scopes,
        expires_in: 1.year,
        use_refresh_token: true
      )
    end

    def refresh(overrides = {})
      post "/oauth/token", params: {
        grant_type: "refresh_token",
        client_id: @oauth_application.uid,
        refresh_token: @token.plaintext_refresh_token
      }.merge(overrides)
    end
end
