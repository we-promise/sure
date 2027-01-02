require "test_helper"

class User::PasswordResetTest < ActiveSupport::TestCase
  NEW_PASSWORD = "NewSecure1!"

  setup do
    @user = users(:family_admin)
    @token = @user.generate_token_for(:password_reset)
  end

  test "changes the password, logs it and signs the user out everywhere" do
    @user.sessions.create!
    application = Doorkeeper::Application.create!(name: "Sure Mobile", redirect_uri: "https://client.example.com/callback", scopes: "read_write")
    access_token = Doorkeeper::AccessToken.create!(application: application, resource_owner_id: @user.id, expires_in: 2.hours, scopes: "read_write")

    assert_difference -> { SecurityAuditLog.where(user: @user, event_type: "password_changed").count }, 1 do
      assert_equal :ok, reset.status
    end

    assert @user.reload.authenticate(NEW_PASSWORD)
    assert_equal 0, @user.sessions.count
    assert access_token.reload.revoked?
  end

  test "a token works only once" do
    assert_equal :ok, reset.status
    assert_equal :invalid_token, reset(password: "Another1!").status
    assert @user.reload.authenticate(NEW_PASSWORD)
  end

  test "rejects a token that another request used first" do
    other_digest = BCrypt::Password.create("Another1!", cost: BCrypt::Engine::MIN_COST).to_s

    # Another process changes the password after the first lookup. The raw
    # connection bypasses Active Record, so this request isn't told about it.
    change_password = lambda do |*|
      User.connection.raw_connection.exec_params("UPDATE users SET password_digest = $1 WHERE id = $2", [ other_digest, @user.id ])
      true
    end
    User.any_instance.stubs(:sso_only?).with(&change_password).returns(false)

    User.cache { assert_equal :invalid_token, reset.status }
    assert_equal other_digest, @user.reload.password_digest
  end

  test "rejects invalid, expired and non-string tokens" do
    [ "invalid", nil, [ @token ] ].each do |token|
      assert_equal :invalid_token, reset(token: token).status
    end

    travel 16.minutes
    assert_equal :invalid_token, reset.status
  end

  test "rejects an SSO-only user" do
    sso_user = users(:sso_only)

    assert_equal :sso_only, reset(token: sso_user.generate_token_for(:password_reset)).status
    assert_nil sso_user.reload.password_digest
  end

  test "rejects a missing or mismatched confirmation" do
    [ nil, "", "Different1!" ].each do |confirmation|
      result = reset(password_confirmation: confirmation)

      assert_equal :invalid, result.status
      assert result.user.errors.of_kind?(:password_confirmation, :confirmation)
    end
    assert_not @user.reload.authenticate(NEW_PASSWORD)
  end

  test "rejects blank, non-string and weak passwords" do
    { "" => :blank, nil => :blank, 12345678 => :blank, "password" => :missing_number }.each do |password, error|
      result = reset(password: password)

      assert_equal :invalid, result.status
      assert result.user.errors.of_kind?(:password, error)
    end
    assert_equal @user, User.find_by_token_for(:password_reset, @token)
  end

  private
    def reset(token: @token, password: NEW_PASSWORD, password_confirmation: password)
      User::PasswordReset.new(
        token: token,
        password: password,
        password_confirmation: password_confirmation,
        request: ActionDispatch::TestRequest.create
      ).call
    end
end
