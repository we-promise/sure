require "test_helper"
require Rails.root.join("db/migrate/20270101123755_cap_oauth_access_token_lifetimes")

class CapOauthAccessTokenLifetimesMigrationTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @application = Doorkeeper::Application.create!(
      name: "Example Client", redirect_uri: "https://client.example.com/callback", scopes: "read_write"
    )
  end

  test "caps long and unlimited access from the original issue time and preserves refresh" do
    tokens = [ 1.year, nil ].map { |lifetime| create_token(expires_in: lifetime) }
    refresh_tokens = tokens.map(&:refresh_token)

    travel 3.hours do
      2.times { run_migration }
      tokens.each_with_index do |token, index|
        assert_equal 2.hours.to_i, token.reload.expires_in
        assert token.expired?
        assert_not token.revoked?
        assert_equal refresh_tokens[index], token.refresh_token
      end
    end
  end

  test "never extends shorter lifetimes or modifies revoked tokens" do
    short = create_token(expires_in: 30.minutes)
    current = create_token(expires_in: 2.hours)
    revoked = create_token(expires_in: 1.year)
    revoked.revoke

    run_migration

    assert_equal 30.minutes.to_i, short.reload.expires_in
    assert_equal 2.hours.to_i, current.reload.expires_in
    assert_not current.revoked?
    assert_equal 1.year.to_i, revoked.reload.expires_in
    assert revoked.revoked?
  end

  test "only device-bound mobile clients keep the mobile lifetime" do
    device = @user.mobile_devices.create!(device_id: SecureRandom.uuid, device_name: "Phone", device_type: "ios")
    mobile = Doorkeeper::Application.create!(name: "Sure Mobile", redirect_uri: "sureapp://oauth/callback")
    bound = create_token(application: mobile, mobile_device_id: device.id)
    unbound = create_token(application: mobile)
    other = create_token(mobile_device_id: device.id)

    run_migration

    assert_equal 30.days.to_i, bound.reload.expires_in
    assert_equal 2.hours.to_i, unbound.reload.expires_in
    assert_equal 2.hours.to_i, other.reload.expires_in
  end

  private
    def create_token(**attributes)
      Doorkeeper::AccessToken.create!(
        { application: @application, resource_owner_id: @user.id, scopes: "read_write",
          expires_in: 30.days, use_refresh_token: true }.merge(attributes)
      )
    end

    def run_migration
      ActiveRecord::Migration.suppress_messages { CapOauthAccessTokenLifetimes.new.up }
    end
end
