# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261209100000_remove_legacy_mobile_oauth_applications")

class RemoveLegacyMobileOauthApplicationsMigrationTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    MobileDevice.instance_variable_set(:@shared_oauth_application, nil)
  end

  # Releases before the shared Sure Mobile client created one client per device
  # and issued that device's tokens under it, without a mobile_device_id.
  test "removes the per-device clients of earlier releases with their tokens and grants" do
    legacy_client = legacy_client_for("device-#{SecureRandom.hex(4)}")
    legacy_token = token(legacy_client)
    legacy_grant = Doorkeeper::AccessGrant.create!(
      application: legacy_client,
      resource_owner_id: @user.id,
      redirect_uri: MobileDevice::CALLBACK_URL,
      expires_in: 10.minutes.to_i,
      scopes: "read_write"
    )

    run_migration

    assert_not Doorkeeper::Application.exists?(legacy_client.id)
    assert_not Doorkeeper::AccessToken.exists?(legacy_token.id)
    assert_not Doorkeeper::AccessGrant.exists?(legacy_grant.id)
  end

  test "leaves the shared mobile client and other clients alone" do
    shared_token = token(MobileDevice.shared_oauth_application)
    same_name_elsewhere = Doorkeeper::Application.create!(name: "Mobile App - Claude", redirect_uri: "https://claude.ai/callback", confidential: false)
    other_token = token(same_name_elsewhere)

    run_migration

    assert Doorkeeper::AccessToken.exists?(shared_token.id)
    assert Doorkeeper::AccessToken.exists?(other_token.id)
  end

  private
    # As MobileDevice#create_oauth_application! built it before the shared client.
    def legacy_client_for(device_id)
      Doorkeeper::Application.create!(
        name: "Mobile App - #{device_id}",
        redirect_uri: MobileDevice::CALLBACK_URL,
        scopes: "read_write",
        confidential: false
      )
    end

    def token(application)
      Doorkeeper::AccessToken.create!(
        application: application,
        resource_owner_id: @user.id,
        scopes: "read_write",
        expires_in: 30.days.to_i,
        use_refresh_token: true
      )
    end

    def run_migration
      ActiveRecord::Migration.suppress_messages { RemoveLegacyMobileOauthApplications.new.up }
    end
end
