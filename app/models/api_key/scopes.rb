# What an API key may do. A key holds either one full-access scope ("read" or
# "read_write") or a list of area scopes such as "transactions:write", where
# write includes read. Area scopes narrow the key, never widen its owner's access.
class ApiKey::Scopes
  FULL_ACCESS = %w[read read_write].freeze

  AREAS = {
    "accounts" => %w[read write],
    "transactions" => %w[read write],
    "categories" => %w[read write],
    "budgets" => %w[read],
    "investments" => %w[read write],
    "reports" => %w[read write],
    "sync" => %w[read write],
    "connections" => %w[read],
    "imports" => %w[read write],
    "exports" => %w[read write],
    "chats" => %w[read write]
  }.freeze

  # Areas whose endpoints reach data from every other area.
  BROAD_AREAS = %w[imports exports chats].freeze

  # Declared by endpoints that only describe the key or the server.
  ANY_AREA = "any"

  # Turns the form's { "transactions" => "write", "budgets" => "none" } into scopes.
  def self.from_permissions(permissions)
    permissions.to_h.filter_map do |area, level|
      "#{area}:#{level}" unless level.blank? || level == "none"
    end
  end

  def initialize(scopes)
    @scopes = Array(scopes)
  end

  def valid?
    return true if scopes.one? && FULL_ACCESS.include?(scopes.first)

    scopes.any? && scopes.all? { |scope| area_scope?(scope) } && levels.size == scopes.size
  end

  def custom?
    scopes.any? && (scopes & FULL_ACCESS).empty?
  end

  # { "transactions" => "write" } for a custom key, empty for a full-access one.
  def levels
    @levels ||= scopes.select { |scope| area_scope?(scope) }.to_h { |scope| scope.split(":", 2) }
  end

  # An area of nil (an endpoint that declares none) is open to full-access keys only.
  def permits?(area, level)
    level = level.to_s
    return scopes.include?("read_write") || (level == "read" && scopes.include?("read")) unless custom?
    return level == "read" && levels.any? if area.to_s == ANY_AREA

    granted = levels[area.to_s]
    granted == "write" || (granted.present? && granted == level)
  end

  private
    attr_reader :scopes

    def area_scope?(scope)
      area, level = scope.to_s.split(":", 2)
      AREAS.fetch(area, []).include?(level)
    end
end
