class Oauth::LegacyMcpScope
  # A fresh schema load has no upgrade marker and needs no legacy access.
  def self.active?
    started_at = Setting.where(var: "mcp_legacy_scope_transition").pick(:created_at)
    started_at.present? && Time.current < started_at.utc + 90.days
  end

  # Old public read_write registrations have no reliable provenance. Their
  # API permissions remain unchanged; only access to /mcp expires for them.
  def self.restricted_refresh?(token)
    return false unless token.scopes.include?("read_write")

    app = token.application
    app.present? && !app.confidential? && app.scopes.to_s == "mcp:read_write"
  end

  def self.expired_refresh?(token)
    restricted_refresh?(token) && !active?
  end
end
