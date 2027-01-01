# Doorkeeper copies expires_in on refresh. Shorten existing access without
# revoking refresh tokens during the legacy MCP scope transition.
class CapOauthAccessTokenLifetimes < ActiveRecord::Migration[8.1]
  NEW_LIFETIME = 2.hours.to_i

  def up
    execute <<~SQL
      UPDATE oauth_access_tokens AS token
      SET expires_in = #{NEW_LIFETIME}
      WHERE revoked_at IS NULL
        AND (expires_in IS NULL OR expires_in > #{NEW_LIFETIME})
        AND NOT EXISTS (
          SELECT 1 FROM oauth_applications AS app
          WHERE app.id = token.application_id
            AND token.mobile_device_id IS NOT NULL
            AND app.name = 'Sure Mobile'
            AND app.redirect_uri = 'sureapp://oauth/callback'
        )
    SQL
  end

  def down
    # The original lifetimes cannot be reconstructed.
    raise ActiveRecord::IrreversibleMigration
  end
end
