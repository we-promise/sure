require "test_helper"

class Oauth::AccessTokenLifetimeTest < ActiveSupport::TestCase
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

  test "a token within the configured lifetime is usable" do
    token = create_token(expires_in: 2.hours)

    travel 119.minutes do
      assert Oauth::AccessTokenLifetime.usable?(token)
    end
  end

  test "a longer-lived token is usable only for the configured lifetime" do
    token = create_token(expires_in: 1.year)

    travel 119.minutes do
      assert Oauth::AccessTokenLifetime.usable?(token)
    end
    travel 2.hours + 1.second do
      assert_not Oauth::AccessTokenLifetime.usable?(token)
    end
  end

  test "a token without an expiry is capped at the configured lifetime" do
    token = create_token(expires_in: nil)

    travel 2.hours + 1.second do
      assert_not Oauth::AccessTokenLifetime.usable?(token)
    end
  end

  test "a revoked or expired token is not usable" do
    revoked = create_token(expires_in: 2.hours)
    revoked.revoke
    expired = create_token(expires_in: 1.minute)

    assert_not Oauth::AccessTokenLifetime.usable?(revoked)
    travel 2.minutes do
      assert_not Oauth::AccessTokenLifetime.usable?(expired)
    end
    assert_not Oauth::AccessTokenLifetime.usable?(nil)
  end

  test "a mobile app token keeps its own 30-day lifetime" do
    device = @user.mobile_devices.create!(
      device_id: "device-#{SecureRandom.hex(4)}", device_name: "Phone", device_type: "ios",
      os_version: "1.0", app_version: "1.0"
    )
    device.issue_token!
    token = Doorkeeper::AccessToken.where(mobile_device_id: device.id).last

    travel 29.days do
      assert Oauth::AccessTokenLifetime.usable?(token)
    end
  end

  test "a token of another application that carries a device ID is capped" do
    device = @user.mobile_devices.create!(
      device_id: "device-#{SecureRandom.hex(4)}", device_name: "Phone", device_type: "ios",
      os_version: "1.0", app_version: "1.0"
    )
    token = create_token(expires_in: 30.days, mobile_device_id: device.id)

    travel 2.hours + 1.second do
      assert_not Oauth::AccessTokenLifetime.usable?(token)
    end
  end

  private
    def create_token(expires_in:, **attributes)
      Doorkeeper::AccessToken.create!( # pipelock:ignore Credential in URL
        application: @application, resource_owner_id: @user.id, scopes: "read_write",
        expires_in: expires_in, **attributes
      )
    end
end
