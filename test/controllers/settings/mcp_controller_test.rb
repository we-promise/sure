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

  test "Back and Next follow the menu through the AI settings" do
    @user.update!(role: :super_admin)
    pages = [ settings_ai_features_path, settings_ai_documents_path, settings_mcp_path, settings_ai_server_path ]
    get settings_mcp_path
    assert_equal pages, css_select("nav a").map { _1["href"] }.uniq & pages

    pages.each_cons(2) do |page, following|
      get page
      assert_select "a[href=?]", following, text: /Next/
    end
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

  # Everyone manages their own connections, so there's no admin gate: a member needs to be able to
  # disconnect their own app.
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

  test "a member finds it in the menu, and what each connection can do" do
    sign_in users(:family_member)
    connect(users(:family_member), scopes: "read_write")

    get settings_mcp_path

    assert_select "nav a[href=?]", settings_mcp_path, text: "Connected agents"
    assert_select "li", text: /Claude.*Can read and change everything you can/m
    assert_select "details[open]", count: 0
    assert_select "a[href=?]", settings_ai_features_path(anchor: "chat"), count: 0
  end

  test "a guest sees it only with a connection to revoke" do
    guest = users(:intro_user)
    sign_in guest
    get settings_mcp_path
    assert_redirected_to accounts_path
    get settings_profile_path
    assert_select "nav a[href=?]", settings_mcp_path, count: 0

    token = connect(guest, scopes: "read_write")
    get settings_mcp_path
    assert_response :success
    delete revoke_token_settings_mcp_path(token_id: token.id)
    assert token.reload.revoked?
    assert_redirected_to accounts_path
    assert_equal I18n.t("settings.mcp.revoke.revoked"), flash[:notice]
  end

  private
    def connect(user, scopes:)
      app = Doorkeeper::Application.create!(name: "Claude", redirect_uri: "https://claude.ai/callback", confidential: false)
      Doorkeeper::AccessToken.create!(application: app, resource_owner_id: user.id, scopes:, expires_in: 1.year) # pipelock:ignore
    end
end
