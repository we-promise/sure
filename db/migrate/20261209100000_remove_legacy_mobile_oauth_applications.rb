# Releases before the shared Sure Mobile client created a client for every
# device, named "Mobile App - <device id>", and issued that device's tokens
# under it. RefactorMobileDeviceOauth dropped the link from the device to its
# client but kept the clients and their tokens, which carry no
# mobile_device_id, so nothing recognises them as the mobile app's: /mcp
# accepts them and signing in again on the device does not revoke them. The
# app now signs in through the shared client, so those clients go, with their
# grants and tokens, and a phone still holding one signs in once more.
class RemoveLegacyMobileOauthApplications < ActiveRecord::Migration[8.1]
  LEGACY_CLIENTS = <<~SQL.squish
    SELECT id FROM oauth_applications
    WHERE name LIKE 'Mobile App - %' AND redirect_uri = 'sureapp://oauth/callback'
  SQL

  def up
    execute "DELETE FROM oauth_access_grants WHERE application_id IN (#{LEGACY_CLIENTS})"
    execute "DELETE FROM oauth_access_tokens WHERE application_id IN (#{LEGACY_CLIENTS})"
    execute "DELETE FROM oauth_applications WHERE id IN (#{LEGACY_CLIENTS})"
  end

  def down
    # The removed clients were no longer used to issue tokens.
  end
end
