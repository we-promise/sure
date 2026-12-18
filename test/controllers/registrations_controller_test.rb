require "test_helper"

class RegistrationsControllerTest < ActionDispatch::IntegrationTest
  test "new" do
    get new_registration_url
    assert_response :success
  end

  test "new redirects to login when self-hosted onboarding is closed" do
    with_self_hosting do
      Setting.onboarding_state = "closed"

      get new_registration_url

      assert_redirected_to new_session_path
    end
  end

  test "create redirects to login without creating a user when self-hosted onboarding is closed" do
    with_self_hosting do
      Setting.onboarding_state = "closed"

      assert_no_difference "User.count" do
        post registration_url, params: { user: {
          email: "closed-onboarding@example.com",
          password: "Password1!" } }
      end

      assert_redirected_to new_session_path
    end
  end

  test "new ignores closed onboarding outside self-hosted mode" do
    Setting.onboarding_state = "closed"

    get new_registration_url

    assert_response :success
  end

  test "new redirects to sign in when local signup is disabled" do
    AuthConfig.stubs(:local_signup_enabled?).returns(false)

    get new_registration_url

    assert_redirected_to new_session_path
    assert_equal "Local account creation is disabled. Please use single sign-on.", flash[:alert]
  end

  test "create does not create a user when local signup is disabled" do
    AuthConfig.stubs(:local_signup_enabled?).returns(false)

    assert_no_difference "User.count" do
      post registration_url, params: { user: {
        email: "sso-only@example.com",
        password: "Password1!" } }
    end

    assert_redirected_to new_session_path
    assert_equal "Local account creation is disabled. Please use single sign-on.", flash[:alert]
  end

  test "a valid invitation does not get around disabled local signup" do
    # The super-admin override covers signing in, not creating accounts.
    AuthConfig.stubs(:local_login_enabled?).returns(false)
    AuthConfig.stubs(:local_admin_override_enabled?).returns(true)
    invitation = invitations(:one)
    assert_includes Invitation.pending, invitation

    assert_no_difference "User.count" do
      post registration_url, params: { user: {
        email: invitation.email,
        password: "Password1!",
        invitation: invitation.token } }
    end

    assert_redirected_to new_session_path
    assert_nil invitation.reload.accepted_at
  end

  test "create redirects to correct URL" do
    post registration_url, params: { user: {
      email: "john@example.com",
      password: "Password1!" } }

    assert_redirected_to root_url
  end

  test "create ignores a name param" do
    assert_difference "User.count", +1 do
      post registration_url, params: { user: {
        name: "John",
        email: "named@example.com",
        password: "Password1!" } }
    end

    assert_redirected_to root_url
  end

  # Signing up is a privilege change like signing in, and goes through the
  # same create_session_for, so the pre-auth session must not survive it.
  test "create discards pre-auth session state" do
    get new_registration_url(return_to: "/transactions")
    assert_equal "/transactions", session[:return_to], "the sentinel must really be in the pre-auth session"

    post registration_url, params: { user: {
      email: "rotation@example.com",
      password: "Password1!" } }

    assert_redirected_to root_url
    assert_nil session[:return_to]
  end

  test "create rolls back registration when session creation fails" do
    RegistrationsController.any_instance.stubs(:create_session_for).returns(false)

    assert_no_difference "User.count" do
      post registration_url, params: { user: {
        email: "session-failure@example.com",
        password: "Password1!" } }
    end

    assert_response :unprocessable_entity
    assert_nil User.find_by(email: "session-failure@example.com")
  end

  test "first user of instance becomes super_admin" do
    # Clear all users to simulate fresh instance
    User.connection.disable_referential_integrity { User.delete_all }

    assert_difference "User.count", +1 do
      post registration_url, params: { user: {
        email: "firstuser@example.com",
        password: "Password1!" } }
    end

    first_user = User.find_by(email: "firstuser@example.com")
    assert first_user.super_admin?, "First user should be super_admin"
  end

  test "subsequent users become admin not super_admin" do
    # Ensure users exist from fixtures
    assert User.exists?

    assert_difference "User.count", +1 do
      post registration_url, params: { user: {
        email: "seconduser@example.com",
        password: "Password1!" } }
    end

    new_user = User.find_by(email: "seconduser@example.com")
    assert new_user.admin?, "Subsequent user should be admin"
    assert_not new_user.super_admin?, "Subsequent user should not be super_admin"
  end

  test "create when hosted requires an invite code" do
    with_env_overrides REQUIRE_INVITE_CODE: "true" do
      assert_no_difference "User.count" do
        post registration_url, params: { user: {
          email: "john@example.com",
          password: "Password1!" } }
        assert_redirected_to new_registration_url

        post registration_url, params: { user: {
          email: "john@example.com",
          password: "Password1!",
          invite_code: "foo" } }
        assert_redirected_to new_registration_url
      end

      assert_difference "User.count", +1 do
        invite_code = InviteCode.generate!
        post registration_url, params: { user: {
          email: "john@example.com",
          password: "Password1!",
          invite_code: invite_code } }
        assert_redirected_to root_url
        assert_not InviteCode.exists?(token: invite_code)
      end
    end
  end

  test "invite code is not consumed when signup fails validation" do
    with_env_overrides REQUIRE_INVITE_CODE: "true" do
      invite_code = InviteCode.generate!

      assert_no_difference "User.count" do
        post registration_url, params: { user: {
          email: "validationfail@example.com",
          password: "weak",
          invite_code: invite_code } }
      end

      assert_response :unprocessable_entity
      assert InviteCode.exists?(token: invite_code)
    end
  end

  test "sign-up names each broken password rule" do
    assert_no_difference "User.count" do
      post registration_url, params: { user: { email: "weakpassword@example.com", password: "abc" } }
    end

    assert_response :unprocessable_entity
    assert_select "p", text: /too short \(minimum is 8 characters\)/
    assert_select "p", text: /uppercase and lowercase/
    assert_select "p", text: /at least one number/
    assert_select "p", text: /at least one special character/
  end

  test "sign-up names the broken password rules in the user's language" do
    assert_no_difference "User.count" do
      post registration_url, params: { user: { email: "weakpassword@example.com", password: "abc" } },
        headers: { "Accept-Language" => "de" }
    end

    assert_response :unprocessable_entity
    assert_select "p", text: /Groß- und Kleinbuchstaben/
    assert_select "p", text: /mindestens eine Ziffer/
    assert_select "p", text: /mindestens ein Sonderzeichen/
  end

  test "sign-up rejects a password longer than 72 bytes" do
    assert_no_difference "User.count" do
      post registration_url, params: { user: { email: "longpassword@example.com", password: "Aa1!" + "a" * 69 } }
    end

    assert_response :unprocessable_entity
    assert_select "p", text: /maximum is 72 bytes/
  end

  test "invalid invite code does not create a user" do
    with_env_overrides REQUIRE_INVITE_CODE: "true" do
      assert_no_difference "User.count" do
        post registration_url, params: { user: {
          email: "valid@example.com",
          password: "Password1!",
          invite_code: "invalid-token-that-does-not-exist" } }
      end

      assert_redirected_to new_registration_url
    end
  end

  test "creating account from guest invitation assigns guest role and intro layout" do
    use_ai_routes
    invitation = invitations(:one)
    invitation.update!(role: "guest", email: "guest-signup@example.com")

    assert_difference "User.count", +1 do
      post registration_url, params: { user: {
        email: invitation.email,
        password: "Password1!",
        invitation: invitation.token
      } }
    end

    created_user = User.find_by(email: invitation.email)
    assert_equal "guest", created_user.role
    assert created_user.ui_layout_intro?
    assert_not created_user.show_sidebar?
    assert_not created_user.show_ai_sidebar?
    assert created_user.ai_enabled?
  end

  test "creating account from invitation shares existing family accounts when family shares by default" do
    invitation = invitations(:one)
    invitation.family.update!(default_account_sharing: "shared")

    post registration_url, params: { user: {
      email: invitation.email,
      password: "Password1!",
      invitation: invitation.token
    } }

    created_user = User.find_by(email: invitation.email)
    assert_not_nil created_user
    assert_equal invitation.family_id, created_user.family_id
    assert_equal invitation.family.accounts.pluck(:id).sort,
      AccountShare.where(user: created_user).pluck(:account_id).sort
  end

  test "creating account in invite-only default family shares existing family accounts" do
    family = families(:dylan_family)
    family.update!(default_account_sharing: "shared")
    Setting.onboarding_state = "invite_only"
    Setting.invite_only_default_family_id = family.id

    assert_difference "User.count", +1 do
      post registration_url, params: { user: {
        email: "default-family-signup@example.com",
        password: "Password1!"
      } }
    end

    created_user = User.find_by(email: "default-family-signup@example.com")
    assert_not_nil created_user
    assert_equal family.id, created_user.family_id
    assert_equal "member", created_user.role
    assert_equal family.accounts.pluck(:id).sort,
      AccountShare.where(user: created_user).pluck(:account_id).sort
    assert AccountShare.where(user: created_user).all?(&:read_write?)
  end

  test "creating account from invitation shares nothing when family sharing is private" do
    invitation = invitations(:one)
    invitation.family.update!(default_account_sharing: "private")

    post registration_url, params: { user: {
      email: invitation.email,
      password: "Password1!",
      invitation: invitation.token
    } }

    created_user = User.find_by(email: invitation.email)
    assert_not_nil created_user
    assert_equal 0, AccountShare.where(user: created_user).count
  end
end
