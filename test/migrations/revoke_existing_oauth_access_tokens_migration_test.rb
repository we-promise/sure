# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261209060000_revoke_existing_oauth_access_tokens")

class RevokeExistingOauthAccessTokensMigrationTest < ActiveSupport::TestCase
  teardown do
    MobileDevice.instance_variable_set(:@shared_oauth_application, nil)
  end

  setup do
    MobileDevice.instance_variable_set(:@shared_oauth_application, nil)
    @user = users(:family_admin)
    @application = Doorkeeper::Application.create!(
      name: "Example Client", redirect_uri: "https://client.example.com/callback", scopes: "read_write"
    )
  end

  test "revokes tokens issued with the old 1-year lifetime" do
    token = create_token(expires_in: 1.year)

    run_migration

    assert token.reload.revoked?
  end

  test "revokes tokens without an expiry" do
    token = create_token(expires_in: nil)

    run_migration

    assert token.reload.revoked?
  end

  # During a rolling upgrade a replica running the new release can issue a
  # 2-hour token before the migration runs; that client keeps its access.
  test "keeps tokens issued with the new lifetime" do
    token = create_token(expires_in: 2.hours)

    run_migration

    assert_not token.reload.revoked?
  end

  test "keeps mobile app tokens" do
    device = @user.mobile_devices.create!(
      device_id: "device-#{SecureRandom.hex(4)}", device_name: "Phone", device_type: "ios",
      os_version: "1.0", app_version: "1.0"
    )
    device.issue_token!
    token = Doorkeeper::AccessToken.find_by!(mobile_device_id: device.id)

    run_migration

    assert_not token.reload.revoked?
  end

  # Releases before mobile_device_id existed issued 30-day tokens to a
  # per-device application without a device ID; those sessions sign in again.
  test "revokes mobile sessions from releases without a device ID" do
    legacy_app = Doorkeeper::Application.create!(
      name: "Mobile App - legacy", redirect_uri: "sureapp://oauth/callback", scopes: "read_write"
    )
    token = Doorkeeper::AccessToken.create!( # pipelock:ignore Credential in URL
      application: legacy_app, resource_owner_id: @user.id, scopes: "read_write",
      expires_in: 30.days, use_refresh_token: true
    )

    run_migration

    assert token.reload.revoked?
  end

  test "can run twice" do
    kept = create_token(expires_in: 2.hours)
    revoked = create_token(expires_in: 1.year)

    run_migration
    revoked_at = revoked.reload.revoked_at
    run_migration

    assert_not kept.reload.revoked?
    assert_equal revoked_at, revoked.reload.revoked_at
  end

  private
    def create_token(expires_in:)
      Doorkeeper::AccessToken.create!( # pipelock:ignore Credential in URL
        application: @application, resource_owner_id: @user.id, scopes: "read_write", expires_in: expires_in
      )
    end

    def run_migration
      ActiveRecord::Migration.suppress_messages { RevokeExistingOauthAccessTokens.new.up }
    end
end
