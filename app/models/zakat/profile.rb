# A resolved set of zakat rulings: a madhab's defaults from
# config/zakat/profiles.yml with the user's overrides applied. The engine asks
# the profile, never the YAML, which answer to use for each topic.
class Zakat::Profile
  MADHABS = %w[hanafi maliki shafii hanbali contemporary].freeze
  DEFAULT_MADHAB = "contemporary".freeze

  LUNAR_YEAR_DAYS = 354
  SOLAR_YEAR_DAYS = 365
  LUNAR_RATE = BigDecimal("0.025")
  SOLAR_RATE = BigDecimal("0.025775")
  TROY_OUNCE_GRAMS = BigDecimal("31.1034768")

  NUMERIC_PARAMS = %w[gold_grams silver_grams long_term_equity_percent retirement_accessible_percent].freeze

  attr_reader :madhab, :overrides, :param_overrides

  class << self
    def for(user)
      record = ZakatProfile.find_by(user: user)
      return new(madhab: DEFAULT_MADHAB) unless record

      new(madhab: record.madhab, overrides: record.overrides, param_overrides: record.param_overrides)
    end
  end

  def initialize(madhab:, overrides: {}, param_overrides: {}, rulebook: Zakat::Rulebook.instance)
    @rulebook = rulebook
    @madhab = madhab.to_s
    raise Zakat::Rulebook::Error, "Unknown madhab #{madhab}" unless MADHABS.include?(@madhab)

    @overrides = sanitize_overrides(overrides)
    @param_overrides = sanitize_params(param_overrides)
  end

  # A copy of this profile under another madhab, keeping the user's overrides.
  # Used by the lens, which shows the same data under every school.
  def with_madhab(other, keep_overrides: false)
    self.class.new(
      madhab: other,
      overrides: keep_overrides ? overrides : {},
      param_overrides: keep_overrides ? param_overrides : {},
      rulebook: rulebook
    )
  end

  def label(locale = "en")
    rulebook.madhab_label(madhab, locale)
  end

  def setting(topic)
    overrides[topic.to_s] || definition.fetch("settings").fetch(topic.to_s)
  end

  def setting?(topic, option)
    setting(topic) == option.to_s
  end

  def rule_for(topic)
    rulebook.rule_for(topic, setting(topic))
  end

  def custom?(topic)
    overrides.key?(topic.to_s) && overrides[topic.to_s] != definition.fetch("settings")[topic.to_s]
  end

  def needs_verification?(topic)
    !custom?(topic) && (Array(definition["needs_verification"]).include?(topic.to_s) || !rule_for(topic).verified?)
  end

  def param(key)
    key = key.to_s
    raw = param_overrides.key?(key) ? param_overrides[key] : definition.fetch("params").fetch(key)
    BigDecimal(raw.to_s)
  end

  def nisab_metals
    case setting(:nisab_basis)
    when "gold" then %w[gold]
    when "silver" then %w[silver]
    else %w[gold silver]
    end
  end

  def nisab_grams(metal)
    param("#{metal}_grams")
  end

  def hawl_days
    setting?(:calendar, :solar) ? SOLAR_YEAR_DAYS : LUNAR_YEAR_DAYS
  end

  # A lunar hawl ends on the same Hijri date a year later (354 or 355 days);
  # a solar one on the same Gregorian date.
  def hawl_due_on(started_on)
    setting?(:calendar, :solar) ? started_on.next_year : Zakat::Hijri.add_years(started_on, 1)
  end

  def rate
    setting?(:calendar, :solar) ? SOLAR_RATE : LUNAR_RATE
  end

  def hawl_resets_on_dip?
    setting?(:hawl_method, :full_year_reset)
  end

  def settings
    rulebook.topic_keys.to_h { |topic| [ topic, setting(topic) ] }
  end

  # Stable fingerprint for caching and snapshots: changes whenever any answer
  # or parameter the calculation depends on changes.
  def cache_key
    Digest::SHA256.hexdigest([ madhab, settings.sort, NUMERIC_PARAMS.map { |p| param(p).to_s } ].to_json)[0, 16]
  end

  def as_json(*)
    {
      madhab: madhab,
      label: label,
      settings: rulebook.topic_keys.to_h do |topic|
        [ topic, { option: setting(topic), rule_id: rule_for(topic).id, custom: custom?(topic), needs_verification: needs_verification?(topic) } ]
      end,
      params: NUMERIC_PARAMS.to_h { |p| [ p, param(p).to_f ] },
      hawl_days: hawl_days,
      rate: rate.to_f
    }
  end

  private
    attr_reader :rulebook

    def definition
      @definition ||= rulebook.profile_definition(madhab)
    end

    def sanitize_overrides(raw)
      (raw || {}).to_h.each_with_object({}) do |(topic, option), result|
        topic = topic.to_s
        option = option.to_s
        next unless rulebook.topic_keys.include?(topic)
        next unless rulebook.options_for(topic).include?(option)

        result[topic] = option
      end
    end

    def sanitize_params(raw)
      (raw || {}).to_h.each_with_object({}) do |(key, value), result|
        key = key.to_s
        next unless NUMERIC_PARAMS.include?(key)
        next if value.blank?

        number = BigDecimal(value.to_s, exception: false)
        next unless number && number >= 0
        next if key.end_with?("_percent") && number > 100

        result[key] = number.to_s
      end
    end
end
