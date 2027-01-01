# A user's X-ray settings, stored under users.preferences["portfolio_x_ray"]
# as { rule_key => { "enabled" => bool, threshold_name => number, id_name => uuid } }.
#
# Each rule's DEFAULTS are merged under what is stored, and only known rule
# keys, known threshold names with numbers from 0 to 100 and known ID_SETTINGS
# with uuids are read or written, so a stored value of any other shape falls
# back to the default and an update with one leaves the stored value as it
# was. A blank id clears the stored one.
class Portfolio::XRay::Settings
  ENABLED_VALUES = {
    true => true, false => false, 1 => true, 0 => false,
    "true" => true, "false" => false, "1" => true, "0" => false
  }.freeze

  attr_reader :user

  def initialize(user)
    @user = user
  end

  def enabled?(rule)
    stored_for(rule)["enabled"] != false
  end

  def thresholds_for(rule)
    rule::DEFAULTS.merge(valid_values(rule, stored_for(rule)))
  end

  # Whether every threshold in `changes` is one #update! would keep, and none
  # would leave a range with its minimum above its maximum.
  def accepts?(changes)
    rules.all? do |rule|
      given = rule_settings(changes, rule).slice(*rule::DEFAULTS.keys)
      kept = numeric_thresholds(rule, given)
      limits = thresholds_for(rule).merge(kept)

      kept.size == given.size && limits.none? { |name, limit| name.end_with?("_min") && limit > limits[name.sub(/min\z/, "max")] }
    end
  end

  # Stores `changes` and returns true, or returns false and stores nothing when
  # the settings, re-read under the row lock, do not accept them.
  def save(changes)
    user.with_lock { accepts?(changes) && update!(changes) }
  end

  # `changes` is { rule_key => { "enabled" => ..., threshold_name => ... } },
  # merged into what is stored rule by rule.
  def update!(changes)
    changes = changes.to_unsafe_h if changes.respond_to?(:to_unsafe_h)
    return false unless changes.is_a?(Hash)

    changes = changes.deep_stringify_keys

    user.update_portfolio_x_ray_preferences do |current|
      rules.each_with_object({}) do |rule, settings|
        previous = rule_settings(current, rule)
        stored = previous.slice("enabled").merge(valid_values(rule, previous))
        change = changes[rule.key]
        if change.is_a?(Hash)
          enabled = change["enabled"]
          stored["enabled"] = ENABLED_VALUES[enabled] if ENABLED_VALUES.key?(enabled)
          stored.merge!(valid_values(rule, change))
          rule::ID_SETTINGS.each { |name| stored.delete(name) if change.key?(name) && change[name].to_s.blank? }
        end
        stored.transform_values! { |value| value.is_a?(BigDecimal) ? value.to_f : value }
        settings[rule.key] = stored if stored.any?
      end
    end
  end

  private
    def rules
      Portfolio::XRay::RULES
    end

    def stored_for(rule)
      rule_settings(user.portfolio_x_ray_preferences, rule)
    end

    def rule_settings(all, rule)
      stored = all[rule.key]
      stored.is_a?(Hash) ? stored : {}
    end

    def valid_values(rule, values)
      numeric_thresholds(rule, values).merge(ids(rule, values))
    end

    def ids(rule, values)
      id_type = Goal.type_for_attribute(:id)
      values.slice(*rule::ID_SETTINGS).transform_values { |value| id_type.cast(value) }.compact
    end

    def numeric_thresholds(rule, values)
      values.slice(*rule::DEFAULTS.keys).filter_map do |name, value|
        number = BigDecimal(value.to_s, exception: false)
        [ name, number ] if number&.finite? && number.between?(0, 100)
      end.to_h
    end
end
