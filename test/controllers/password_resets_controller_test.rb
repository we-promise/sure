require "test_helper"

class PasswordResetsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
  end

  test "new" do
    get new_password_reset_path
    assert_response :ok
  end

  test "create" do
    assert_enqueued_emails 1 do
      post password_reset_path, params: { email: @user.email }
      assert_redirected_to new_password_reset_url(step: "pending")
    end
  end

  test "create sends a reset email to a user whose email row is still legacy plaintext" do
    email = store_legacy_plaintext_email(@user)

    assert_enqueued_emails 1 do
      post password_reset_path, params: { email: email }
    end
  end

  test "edit" do
    get edit_password_reset_path(token: @user.generate_token_for(:password_reset))
    assert_response :ok
    assert_select "button[type=submit]", text: "Reset password"
  end

  test "edit redirects when the token is not a string" do
    get edit_password_reset_path, params: { token: [ "abc" ] }
    assert_redirected_to new_password_reset_url
    assert_equal I18n.t("password_resets.update.invalid_token"), flash[:alert]
  end

  test "update redirects when the token is not a string" do
    patch password_reset_path, params: { token: { "a" => "b" }, user: { password: "NewSecure1!", password_confirmation: "NewSecure1!" } }
    assert_redirected_to new_password_reset_url
    assert_not @user.reload.authenticate("NewSecure1!")
  end

  test "update" do
    patch password_reset_path(token: @user.generate_token_for(:password_reset)),
      params: { user: { password: "NewSecure1!", password_confirmation: "NewSecure1!" } }
    assert_redirected_to new_session_url
    assert @user.reload.authenticate("NewSecure1!")
    assert SecurityAuditLog.exists?(user: @user, event_type: "password_changed")
  end

  test "update with an invalid password does not write an audit log" do
    assert_no_difference "SecurityAuditLog.count" do
      patch password_reset_path(token: @user.generate_token_for(:password_reset)),
        params: { user: { password: "short", password_confirmation: "short" } }
    end
    assert_response :unprocessable_entity
  end

  test "update rejects a password that does not meet the sign-up rules" do
    patch password_reset_path(token: @user.generate_token_for(:password_reset)),
      params: { user: { password: "password", password_confirmation: "password" } }

    assert_response :unprocessable_entity
    assert_not @user.reload.authenticate("password")
    assert_select "p.text-destructive", text: /uppercase and lowercase/
    assert_select "p.text-destructive", text: /at least one number/
    assert_select "p.text-destructive", text: /at least one special character/
    assert_select "button[type=submit]", text: "Reset password"
  end

  test "update rejects a password longer than 72 bytes" do
    too_long = "Aa1!" + "a" * 69

    patch password_reset_path(token: @user.generate_token_for(:password_reset)),
      params: { user: { password: too_long, password_confirmation: too_long } }

    assert_response :unprocessable_entity
    assert @user.reload.authenticate(user_password_test)
    assert_select "p.text-destructive", text: /maximum is 72 bytes/
  end

  test "update rejects a mismatched confirmation" do
    assert_no_difference "SecurityAuditLog.count" do
      patch password_reset_path(token: @user.generate_token_for(:password_reset)),
        params: { user: { password: "NewSecure1!", password_confirmation: "Different1!" } }
    end

    assert_response :unprocessable_entity
    assert @user.reload.authenticate(user_password_test)
    assert_select "p.text-destructive", text: /doesn't match Password/
  end

  test "update rejects a blank password and keeps the reset link valid" do
    token = @user.generate_token_for(:password_reset)

    assert_no_difference "SecurityAuditLog.count" do
      patch password_reset_path(token: token),
        params: { user: { password: "", password_confirmation: "" } }
    end

    assert_response :unprocessable_entity
    assert @user.reload.authenticate(user_password_test)
    assert_select "p.text-destructive", text: /can't be blank/
    assert_equal @user, User.find_by_token_for(:password_reset, token)
  end

  test "rolls back the password change when the audit log write fails" do
    SecurityAuditLog.stubs(:log_password_changed!).raises(ActiveRecord::RecordInvalid.new(SecurityAuditLog.new))
    original_digest = @user.password_digest

    patch password_reset_path(token: @user.generate_token_for(:password_reset)),
      params: { user: { password: "NewSecure1!", password_confirmation: "NewSecure1!" } }

    assert_response :unprocessable_entity
    assert_equal original_digest, @user.reload.password_digest
  end

  test "all actions redirect when password features are disabled" do
    AuthConfig.stubs(:password_features_enabled?).returns(false)

    get new_password_reset_path
    assert_redirected_to new_session_path
    assert_equal "Password reset via Sure is disabled. Please reset your password through your identity provider.", flash[:alert]

    post password_reset_path, params: { email: @user.email }
    assert_redirected_to new_session_path
    assert_equal "Password reset via Sure is disabled. Please reset your password through your identity provider.", flash[:alert]

    get edit_password_reset_path(token: @user.generate_token_for(:password_reset))
    assert_redirected_to new_session_path
    assert_equal "Password reset via Sure is disabled. Please reset your password through your identity provider.", flash[:alert]

    patch password_reset_path(token: @user.generate_token_for(:password_reset)),
      params: { user: { password: "password", password_confirmation: "password" } }
    assert_redirected_to new_session_path
    assert_equal "Password reset via Sure is disabled. Please reset your password through your identity provider.", flash[:alert]
  end

  # Security: SSO-only users should not receive password reset emails
  test "create does not send email for SSO-only user" do
    sso_user = users(:sso_only)
    assert sso_user.sso_only?, "Test user should be SSO-only"

    assert_no_enqueued_emails do
      post password_reset_path, params: { email: sso_user.email }
    end

    # Should still redirect to pending to prevent email enumeration
    assert_redirected_to new_password_reset_url(step: "pending")
  end

  test "create sends email for user with local password" do
    assert @user.has_local_password?, "Test user should have local password"

    assert_enqueued_emails 1 do
      post password_reset_path, params: { email: @user.email }
    end

    assert_redirected_to new_password_reset_url(step: "pending")
  end

  # Security: SSO-only users cannot set password via reset
  test "update blocks password setting for SSO-only user" do
    sso_user = users(:sso_only)
    token = sso_user.generate_token_for(:password_reset)

    patch password_reset_path(token: token),
      params: { user: { password: "NewSecure1!", password_confirmation: "NewSecure1!" } }

    assert_redirected_to new_session_path
    assert_equal "Your account uses SSO for authentication. Please contact your administrator to manage your credentials.", flash[:alert]

    # Verify password was not set
    sso_user.reload
    assert_nil sso_user.password_digest, "SSO-only user should still have nil password_digest"
  end

  test "update signs the user out everywhere" do
    sign_in @user
    @user.sessions.create!
    assert_operator @user.sessions.count, :>=, 2

    patch password_reset_path(token: @user.generate_token_for(:password_reset)),
      params: { user: { password: "NewPassword123!", password_confirmation: "NewPassword123!" } }

    assert_redirected_to new_session_path
    assert_equal 0, @user.sessions.reload.count
  end

  test "update revokes the user's OAuth tokens and grants, so a refresh token stops working" do
    oauth_app = Doorkeeper::Application.create!(name: "Sure Mobile", redirect_uri: "https://client.example.com/callback", scopes: "read_write")
    access_token = Doorkeeper::AccessToken.create!(application: oauth_app, resource_owner_id: @user.id, expires_in: 2.hours, scopes: "read_write", use_refresh_token: true)
    refresh_token = access_token.plaintext_refresh_token
    grant = Doorkeeper::AccessGrant.create!(application: oauth_app, resource_owner_id: @user.id, expires_in: 10.minutes, redirect_uri: oauth_app.redirect_uri, scopes: "read_write")

    patch password_reset_path(token: @user.generate_token_for(:password_reset)),
      params: { user: { password: "NewPassword123!", password_confirmation: "NewPassword123!" } }
    assert_redirected_to new_session_path

    assert access_token.reload.revoked?, "the access token must not outlive a password reset"
    assert grant.reload.revoked?, "an unexchanged grant must not be redeemable after a password reset"

    post "/oauth/token", params: { grant_type: "refresh_token", refresh_token: refresh_token, client_id: oauth_app.uid, client_secret: oauth_app.secret }
    assert_response :bad_request
    assert_equal "invalid_grant", JSON.parse(response.body)["error"]
  end

  test "a rejected reset leaves the user's OAuth tokens alone" do
    oauth_app = Doorkeeper::Application.create!(name: "Sure Mobile", redirect_uri: "https://client.example.com/callback", scopes: "read_write")
    access_token = Doorkeeper::AccessToken.create!(application: oauth_app, resource_owner_id: @user.id, expires_in: 2.hours, scopes: "read_write")

    patch password_reset_path(token: @user.generate_token_for(:password_reset)),
      params: { user: { password: "NewPassword123!", password_confirmation: "Mismatch123!" } }

    assert_response :unprocessable_entity
    assert_not access_token.reload.revoked?
  end

  test "create keeps the reset token out of the delivery job" do
    post password_reset_path, params: { email: @user.email }

    job = enqueued_jobs.find { |enqueued| enqueued["job_class"] == "ActionMailer::MailDeliveryJob" }
    assert_equal [ "user" ], job["arguments"].last["params"].keys.reject { |key| key.start_with?("_") }
  end

  test "mobile_redirect opens the app with the token" do
    get mobile_redirect_password_reset_path(token: "a+b/c=&d")

    assert_response :ok
    deep_link = "sureapp://password-reset?token=a%2Bb%2Fc%3D%26d"
    assert_select "head meta[http-equiv=refresh][content=?]", "0; url=#{deep_link}"
    assert_select "a[href=?]", deep_link, text: "Reset your password"
  end

  test "mobile_redirect does not load analytics" do
    config = Rails.configuration.x.posthog
    config.stubs(:api_key).returns("operator-owned-project")
    config.stubs(:host).returns("https://eu.i.posthog.com")
    Rails.env.stubs(:production?).returns(true)

    get new_password_reset_path
    assert_includes response.body, "posthog.init"

    get mobile_redirect_password_reset_path(token: "token")
    assert_not_includes response.body, "posthog.init"
  end

  test "mobile_redirect redirects when password features are disabled" do
    AuthConfig.stubs(:password_features_enabled?).returns(false)

    get mobile_redirect_password_reset_path(token: "token")
    assert_redirected_to new_session_path
  end
end
