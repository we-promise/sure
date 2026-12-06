require "test_helper"

class Settings::SecuritiesControllerTest < ActionDispatch::IntegrationTest
  setup { sign_in users(:family_admin) }

  test "shows encryption warning when self-hosted and encryption is not configured" do
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    ActiveRecordEncryptionConfig.stubs(:ready?).returns(false)

    get settings_security_url

    assert_response :success
    assert_includes response.body, I18n.t("settings.securities.show.encryption_warning.title")
    assert_select 'a[href=?][target="_blank"][rel="noopener noreferrer"]',
                  "https://github.com/we-promise/sure/blob/main/docs/hosting/docker.md#encrypting-sensitive-data",
                  count: 1
  end

  test "hides encryption warning when encryption is configured" do
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    ActiveRecordEncryptionConfig.stubs(:ready?).returns(true)

    get settings_security_url

    assert_response :success
    assert_not_includes response.body, I18n.t("settings.securities.show.encryption_warning.title")
  end

  test "hides encryption warning when only runtime-generated keys are available" do
    # Regression test for issue #3142: self-hosted installs relying on the
    # SECRET_KEY_BASE auto-generation fallback (explicitly_configured? false,
    # runtime_configured? true) must NOT see the "not configured" warning.
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    ActiveRecordEncryptionConfig.stubs(:explicitly_configured?).returns(false)
    ActiveRecordEncryptionConfig.stubs(:runtime_configured?).returns(true)

    get settings_security_url

    assert_response :success
    assert_not_includes response.body, I18n.t("settings.securities.show.encryption_warning.title")
    assert_select 'a[href=?][target="_blank"][rel="noopener noreferrer"]',
                  "https://github.com/we-promise/sure/blob/main/docs/hosting/docker.md#encrypting-sensitive-data",
                  count: 0
  end

  test "does not show encryption warning in managed mode" do
    Rails.configuration.stubs(:app_mode).returns("managed".inquiry)

    get settings_security_url

    assert_response :success
    assert_not_includes response.body, I18n.t("settings.securities.show.encryption_warning.title")
    assert_select 'a[href=?][target="_blank"][rel="noopener noreferrer"]',
                  "https://github.com/we-promise/sure/blob/main/docs/hosting/docker.md#encrypting-sensitive-data",
                  count: 0
  end

  test "warns when encryption keys are auto-derived from a known compromised secret" do
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    ActiveRecordEncryptionConfig.stubs(:ready?).returns(true)
    ActiveRecordEncryptionConfig.stubs(:explicitly_configured?).returns(false)
    ActiveRecordEncryptionConfig.stubs(:using_known_compromised_secret_key_base?).returns(true)

    get settings_security_url

    assert_response :success
    assert_includes response.body, I18n.t("settings.securities.show.compromised_secret_warning.title")
    assert_includes response.body, "security:rotate_setting_secrets"
  end

  # Explicit keys are not derived from SECRET_KEY_BASE, so the banner's
  # "encryption keys are not actually secret" does not apply to them.
  test "hides compromised secret warning when encryption keys are set explicitly" do
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    ActiveRecordEncryptionConfig.stubs(:ready?).returns(true)
    ActiveRecordEncryptionConfig.stubs(:explicitly_configured?).returns(true)
    ActiveRecordEncryptionConfig.stubs(:using_known_compromised_secret_key_base?).returns(true)

    get settings_security_url

    assert_response :success
    assert_not_includes response.body, I18n.t("settings.securities.show.compromised_secret_warning.title")
  end

  test "hides compromised secret warning when encryption is not configured at all" do
    # The "not configured" warning takes priority; don't show both.
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    ActiveRecordEncryptionConfig.stubs(:ready?).returns(false)
    ActiveRecordEncryptionConfig.stubs(:using_known_compromised_secret_key_base?).returns(true)

    get settings_security_url

    assert_response :success
    assert_not_includes response.body, I18n.t("settings.securities.show.compromised_secret_warning.title")
  end

  test "hides compromised secret warning when keys are not derived from the known value" do
    Rails.configuration.stubs(:app_mode).returns("self_hosted".inquiry)
    ActiveRecordEncryptionConfig.stubs(:ready?).returns(true)
    ActiveRecordEncryptionConfig.stubs(:using_known_compromised_secret_key_base?).returns(false)

    get settings_security_url

    assert_response :success
    assert_not_includes response.body, I18n.t("settings.securities.show.compromised_secret_warning.title")
  end

  test "does not show compromised secret warning in managed mode" do
    Rails.configuration.stubs(:app_mode).returns("managed".inquiry)
    ActiveRecordEncryptionConfig.stubs(:using_known_compromised_secret_key_base?).returns(true)

    get settings_security_url

    assert_response :success
    assert_not_includes response.body, I18n.t("settings.securities.show.compromised_secret_warning.title")
  end

  test "the disable-MFA control asks for the password" do
    user = users(:family_admin)
    user.setup_mfa!
    user.enable_mfa!

    get settings_security_url

    assert_response :success
    assert_select "form[action=?][method=?]", disable_mfa_path, "post" do
      assert_select "input[type=password][name=?]", "password"
    end
    assert_select "form[data-controller='webauthn-registration'] button[type='submit'][disabled][data-webauthn-registration-target='submit']",
                  text: I18n.t("settings.securities.show.webauthn_add")
  end

  test "a user without a local password is told MFA lives with their provider" do
    identity = oidc_identities(:sso_only_identity)
    OmniAuth.config.mock_auth[:openid_connect] = OmniAuth::AuthHash.new(
      provider: identity.provider,
      uid: identity.uid,
      info: { email: identity.user.email, name: identity.user.display_name },
      extra: { raw_info: { iss: identity.issuer } },
      credentials: {}
    )
    get "/auth/openid_connect/callback"

    get settings_security_url

    assert_response :success
    assert_includes response.body, I18n.t("settings.securities.show.mfa_sso_only")
    assert_select "a[href=?]", new_mfa_path, count: 0
  ensure
    OmniAuth.config.mock_auth[:openid_connect] = nil
  end
end
