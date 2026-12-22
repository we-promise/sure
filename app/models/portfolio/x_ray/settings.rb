# A user's X-ray settings, stored under users.preferences["portfolio_x_ray"]
# as { rule_key => { "enabled" => bool, threshold_name => number } }.
#
# Each rule's DEFAULTS are merged under what is stored, and only known rule
# keys, known threshold names and numbers from 0 to 100 are read or written,
# so a stored value of any other shape falls back to the default and an
# update with one leaves the stored value as it was.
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
    rule::DEFAULTS.merge(numeric_thresholds(rule, stored_for(rule)))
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
        stored = previous.slice("enabled").merge(numeric_thresholds(rule, previous))
        change = changes[rule.key]
        if change.is_a?(Hash)
          enabled = change["enabled"]
          stored["enabled"] = ENABLED_VALUES[enabled] if ENABLED_VALUES.key?(enabled)
          stored.merge!(numeric_thresholds(rule, change))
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

    def numeric_thresholds(rule, values)
      values.slice(*rule::DEFAULTS.keys).filter_map do |name, value|
        number = BigDecimal(value.to_s, exception: false)
        [ name, number ] if number&.finite? && number.between?(0, 100)
      end.to_h
    end
end
