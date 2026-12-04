# Fixed figures of the Zakat rules this feature supports. Every rule key maps to
# a section of docs/zakat/RULES.md, which gives the source for each figure.
module Zakat::Rules
  RULES_DOC_PATH = "docs/zakat/RULES.md".freeze

  # R1a: 20 mithqal of gold and 200 dirhams of silver (AAOIFI Shari'ah Standard 35).
  GOLD_NISAB_GRAMS = 85
  SILVER_NISAB_GRAMS = 595
  NISAB_GRAMS = { gold: GOLD_NISAB_GRAMS, silver: SILVER_NISAB_GRAMS }.freeze
  METALS = NISAB_GRAMS.keys.freeze

  # R1/R1c: the hawl is counted in whole days. The mean lunar year (354.367 days)
  # is only used to scale the rate for a solar anniversary.
  LUNAR_YEAR_DAYS = 354
  MEAN_LUNAR_YEAR_DAYS = BigDecimal("354.367")
  MEAN_SOLAR_YEAR_DAYS = BigDecimal("365.2425")

  # R1b: one fortieth on a lunar year, scaled up for the longer solar year.
  LUNAR_RATE = BigDecimal("0.025")
  SOLAR_RATE = LUNAR_RATE * MEAN_SOLAR_YEAR_DAYS / MEAN_LUNAR_YEAR_DAYS

  CALENDARS = %i[lunar solar].freeze
  HAWL_METHODS = %i[majority hanafi].freeze

  # Every option the engine knows, and the ones a caller may use in this
  # release. The solar calendar, Hanafi method and silver nisab are built and
  # tested but stay switched off until they are added to ENABLED_OPTIONS.
  AVAILABLE_OPTIONS = { calendar: CALENDARS, hawl_method: HAWL_METHODS, nisab_metal: METALS }.freeze
  ENABLED_OPTIONS = { calendar: %i[lunar], hawl_method: %i[majority], nisab_metal: %i[gold] }.freeze
  DEFAULT_OPTIONS = { calendar: :lunar, hawl_method: :majority, nisab_metal: :gold }.freeze

  class DisabledOptionError < ArgumentError
    def initialize(option, value)
      super("Zakat #{option.to_s.humanize(capitalize: false)} #{value.inspect} is not enabled in this release")
    end
  end

  RULE_SECTIONS = {
    due: { id: "R1", anchor: "r1-when-zakat-is-due" },
    nisab: { id: "R1a", anchor: "r1a-nisab" },
    rate: { id: "R1b", anchor: "r1b-rate" },
    hawl_method: { id: "R1c", anchor: "r1c-hawl-method-user-choice" },
    cash: { id: "R2", anchor: "r2-cash-and-bank-balances" },
    gold_silver: { id: "R3", anchor: "r3-gold-silver-and-jewellery" },
    trade_goods: { id: "R4", anchor: "r4-trade-goods-and-crypto-held-to-sell" },
    shares: { id: "R5", anchor: "r5-shares-and-funds" },
    retirement: { id: "R6", anchor: "r6-retirement-accounts" },
    rental: { id: "R7", anchor: "r7-rental-and-investment-property" },
    personal_use: { id: "R8", anchor: "r8-personal-use-assets" },
    unclassified: { id: "R9", anchor: "r9-unclassified-assets" },
    debts: { id: "R10", anchor: "r10-debts" },
    wealth_gained: { id: "R11", anchor: "r11-wealth-gained-during-the-year" },
    payments: { id: "R12", anchor: "r12-zakat-already-paid" }
  }.freeze

  class << self
    def enabled_options
      ENABLED_OPTIONS
    end

    def enabled?(option, value)
      enabled_options.fetch(option.to_sym).include?(value.to_sym)
    end

    # Returns the value as a symbol, or raises for an unknown or disabled option.
    def ensure_enabled!(option, value)
      option = option.to_sym
      value = value.to_sym
      available = AVAILABLE_OPTIONS.fetch(option) { raise ArgumentError, "Unknown Zakat option: #{option.inspect}" }
      raise ArgumentError, "Unknown Zakat #{option.to_s.humanize(capitalize: false)}: #{value.inspect}" unless available.include?(value)
      raise DisabledOptionError.new(option, value) unless enabled?(option, value)

      value
    end

    # The school or standard an option follows, for the settings page.
    def basis(option, value)
      I18n.t("zakat.basis.#{option}.#{value}")
    end

    # One sentence per option enabled in this release, naming its school or standard.
    def enabled_basis
      enabled_options.flat_map { |option, values| values.map { |value| basis(option, value) } }
    end

    def nisab_grams(metal)
      NISAB_GRAMS.fetch(metal.to_sym) { raise ArgumentError, "Unknown nisab metal: #{metal.inspect}" }
    end

    def rate_for(calendar)
      case calendar.to_sym
      when :lunar then LUNAR_RATE
      when :solar then SOLAR_RATE
      else raise ArgumentError, "Unknown Zakat calendar: #{calendar.inspect}"
      end
    end

    def calendar_for(calendar)
      case calendar.to_sym
      when :lunar then Zakat::LunarCalendar
      when :solar then Zakat::SolarCalendar
      else raise ArgumentError, "Unknown Zakat calendar: #{calendar.inspect}"
      end
    end

    def rule(key)
      RULE_SECTIONS.fetch(key.to_sym) { raise ArgumentError, "Unknown Zakat rule: #{key.inspect}" }
    end

    def rule_id(key)
      rule(key)[:id]
    end

    def rule_path(key)
      "#{RULES_DOC_PATH}##{rule(key)[:anchor]}"
    end
  end
end
