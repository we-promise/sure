require "test_helper"

class SecurityAuditLogTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @request = ActionDispatch::TestRequest.create
    @request.remote_addr = "203.0.113.5"
    @request.user_agent = "TestAgent/1.0"
  end

  test "rejects an event_type outside the allowlist" do
    log = SecurityAuditLog.new(user: @user, event_type: "not_a_real_event")
    assert_not log.valid?
    assert_includes log.errors[:event_type], "is not included in the list"
  end

  test "log_api_key_created! records the api key id, name, and scopes" do
    api_key = ApiKey.create!(user: @user, name: "Test Key", display_key: "test_key_#{SecureRandom.hex(8)}", scopes: [ "read" ]) # pipelock:ignore

    log = SecurityAuditLog.log_api_key_created!(user: @user, api_key: api_key, request: @request)

    assert_equal "api_key_created", log.event_type
    assert_equal api_key.id, log.metadata["api_key_id"]
    assert_equal "Test Key", log.metadata["name"]
    assert_equal @user.email, log.user_email
    assert_equal "203.0.113.5", log.ip_address
  end

  test "log_mfa_password_failed! records only a distinct actor in metadata" do
    @request.request_parameters = { "password" => "incorrect", "code" => "123456" }
    log = SecurityAuditLog.log_mfa_password_failed!(user: @user, request: @request, actor: @user)

    assert_equal "mfa_password_failed", log.event_type
    assert_equal @user, log.user
    assert_equal "203.0.113.5", log.ip_address
    assert_empty log.metadata

    actor = users(:sure_support_staff)
    log = SecurityAuditLog.log_mfa_password_failed!(user: @user, request: @request, actor: actor)
    assert_equal({ "actor_user_id" => actor.id }, log.metadata)
  end

  test "log_password_changed! does not include the password anywhere" do
    log = SecurityAuditLog.log_password_changed!(user: @user, request: @request)

    assert_equal "password_changed", log.event_type
    assert_equal @user.email, log.user_email
    assert_not_includes log.metadata.to_s, "password"
  end

  test "log_password_changed! records the actor when someone else changed the password" do
    admin = users(:family_admin)
    other_user = users(:family_member)

    log = SecurityAuditLog.log_password_changed!(user: other_user, request: @request, actor: admin)

    assert_equal admin.id, log.metadata["actor_user_id"]
  end

  test "log_password_changed! does not record an actor for self-service changes" do
    log = SecurityAuditLog.log_password_changed!(user: @user, request: @request, actor: @user)

    assert_nil log.metadata["actor_user_id"]
  end

  test "log_webauthn_credential_added! records the credential id and nickname" do
    credential = @user.webauthn_credentials.create!(
      nickname: "YubiKey",
      credential_id: "credential-added-test",
      public_key: "public-key"
    )

    log = SecurityAuditLog.log_webauthn_credential_added!(user: @user, credential: credential, request: @request)

    assert_equal "webauthn_credential_added", log.event_type
    assert_equal credential.id, log.metadata["credential_id"]
    assert_equal "YubiKey", log.metadata["nickname"]
    assert_equal @user.email, log.user_email
  end

  test "log_webauthn_credential_removed! records the credential id and nickname" do
    credential = @user.webauthn_credentials.create!(
      nickname: "YubiKey",
      credential_id: "credential-removed-test",
      public_key: "public-key"
    )

    log = SecurityAuditLog.log_webauthn_credential_removed!(user: @user, credential: credential, request: @request)

    assert_equal "webauthn_credential_removed", log.event_type
    assert_equal credential.id, log.metadata["credential_id"]
    assert_equal "YubiKey", log.metadata["nickname"]
  end

  # Encrypted-at-rest coverage lives in EncryptionVerificationTest, which
  # skips unless encryption is actually configured — encryption_ready? is
  # false in this test env (no ACTIVE_RECORD_ENCRYPTION_* vars), so a bare
  # assertion here would pass whether or not `encrypts` actually ran.

  test "survives its user being deleted, preserving the user's email" do
    disposable_user = User.create!(
      email: "disposable-audit-test@example.com",
      password: "SomeSecurePassword12345!",
      first_name: "Disposable",
      last_name: "User",
      family: families(:dylan_family)
    )
    log = SecurityAuditLog.log_mfa_enabled!(user: disposable_user, request: @request)

    disposable_user.destroy!

    log.reload
    assert_nil log.user_id
    assert_equal "disposable-audit-test@example.com", log.user_email
  end
end
