require "test_helper"

class Settings::McpControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    sign_in @user
    MobileDevice.instance_variable_set(:@shared_oauth_application, nil)
  end

  test "shows MCP settings page" do
    get settings_mcp_path
    assert_response :success
  end

  test "shows connected tokens" do
    app = Doorkeeper::Application.create!(
      name: "Claude",
      redirect_uri: "https://claude.ai/callback",
      confidential: false
    )
    Doorkeeper::AccessToken.create!(
      application: app,
      resource_owner_id: @user.id,
      scopes: "read",
      expires_in: 1.year
    )

    get settings_mcp_path
    assert_response :success
    assert_select "li", text: /Claude/
  end

  test "revokes a token" do
    app = Doorkeeper::Application.create!(
      name: "Claude",
      redirect_uri: "https://claude.ai/callback",
      confidential: false
    )
    token = Doorkeeper::AccessToken.create!( # pipelock:ignore
      application: app,
      resource_owner_id: @user.id,
      scopes: "read",
      expires_in: 1.year
    )

    delete revoke_token_settings_mcp_path(token_id: token.id)

    assert_redirected_to settings_mcp_path
    assert token.reload.revoked_at.present?
  end

  test "revoking a replaced token disconnects only that user's client, including pending grants" do
    app = Doorkeeper::Application.create!(name: "Client", redirect_uri: "https://client.example/callback")
    other = Doorkeeper::Application.create!(name: "Other", redirect_uri: "https://other.example/callback")
    old = Doorkeeper::AccessToken.create!(application: app, resource_owner_id: @user.id)
    old.revoke
    replacement = Doorkeeper::AccessToken.create!(application: app, resource_owner_id: @user.id)
    grant = Doorkeeper::AccessGrant.create!(
      application: app, resource_owner_id: @user.id, expires_in: 600, redirect_uri: app.redirect_uri
    )
    unrelated = Doorkeeper::AccessToken.create!(application: other, resource_owner_id: @user.id)
    member = Doorkeeper::AccessToken.create!(application: app, resource_owner_id: users(:family_member).id)

    delete revoke_token_settings_mcp_path(token_id: old.id)

    assert replacement.reload.revoked?
    assert grant.reload.revoked?
    assert_not unrelated.reload.revoked?
    assert_not member.reload.revoked?
  end

  test "revoking an unbound token leaves device sessions for the same application alone" do
    device = @user.mobile_devices.create!(device_id: SecureRandom.uuid, device_name: "Phone", device_type: "ios")
    app = MobileDevice.shared_oauth_application
    unbound = Doorkeeper::AccessToken.create!(application: app, resource_owner_id: @user.id)
    bound = Doorkeeper::AccessToken.create!(application: app, resource_owner_id: @user.id, mobile_device_id: device.id)

    delete revoke_token_settings_mcp_path(token_id: unbound.id)

    assert unbound.reload.revoked?
    assert_not bound.reload.revoked?
  end

  test "does not show mobile device tokens" do
    mobile_device = MobileDevice.create!(
      user: @user,
      device_id: "test-device-#{SecureRandom.hex(4)}",
      device_name: "Test Phone",
      device_type: "ios"
    )
    app = Doorkeeper::Application.create!(
      name: "Sure Mobile",
      redirect_uri: "sureapp://oauth/callback",
      confidential: false
    )
    Doorkeeper::AccessToken.create!(
      application: app,
      resource_owner_id: @user.id,
      mobile_device_id: mobile_device.id,
      scopes: "read",
      expires_in: 1.year
    )

    get settings_mcp_path
    assert_response :success
    assert_select "li", text: /Sure Mobile/, count: 0
  end

  # A token Doorkeeper's refresh grant issued from a mobile app token has no
  # device, so signing in again on the phone does not revoke it. Its Revoke
  # button here is the way to end it.
  test "lists a mobile app token without a device so it can be revoked" do
    Doorkeeper::AccessToken.create!(
      application: MobileDevice.shared_oauth_application,
      resource_owner_id: @user.id,
      scopes: "read_write",
      expires_in: 1.year
    )

    get settings_mcp_path
    assert_response :success
    assert_select "li", text: /Sure Mobile/, count: 1
  end

  test "cannot revoke another user's token" do
    other_user = users(:family_member)
    app = Doorkeeper::Application.create!(
      name: "Claude",
      redirect_uri: "https://claude.ai/callback",
      confidential: false
    )
    token = Doorkeeper::AccessToken.create!( # pipelock:ignore
      application: app,
      resource_owner_id: other_user.id,
      scopes: "read",
      expires_in: 1.year
    )

    delete revoke_token_settings_mcp_path(token_id: token.id)

    assert_redirected_to settings_mcp_path
    assert_nil token.reload.revoked_at
  end

  # MCP token management is user-scoped self-management: both actions are already
  # scoped to Current.user, and any signed-in user (not just admins) can authorize
  # an MCP client and own a live token. Gating this controller would leave members
  # unable to disconnect their own clients. Do NOT add an admin gate here.
  test "non-admin member can view MCP settings" do
    sign_in users(:family_member)
    get settings_mcp_path
    assert_response :success
  end

  test "non-admin member can revoke their own MCP token" do
    member = users(:family_member)
    app = Doorkeeper::Application.create!(
      name: "Claude",
      redirect_uri: "https://claude.ai/callback",
      confidential: false
    )
    token = Doorkeeper::AccessToken.create!( # pipelock:ignore
      application: app,
      resource_owner_id: member.id,
      scopes: "read",
      expires_in: 1.year
    )

    sign_in member
    delete revoke_token_settings_mcp_path(token_id: token.id)

    assert_redirected_to settings_mcp_path
    assert token.reload.revoked_at.present?
  end
end
