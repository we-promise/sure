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

  # The three choices each user makes in Settings → Preferences, and the value
  # used until they do.
  OPTIONS = { calendar: CALENDARS, hawl_method: HAWL_METHODS, nisab_metal: METALS }.freeze
  DEFAULT_OPTIONS = { calendar: :lunar, hawl_method: :majority, nisab_metal: :gold }.freeze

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
    def valid_option?(option, value)
      OPTIONS.fetch(option.to_sym, []).include?(value.to_s.to_sym)
    end

    # Returns the value as a symbol, or raises ArgumentError for an unknown option or value.
    def validate_option!(option, value)
      option = option.to_sym
      values = OPTIONS.fetch(option) { raise ArgumentError, "Unknown Zakat option: #{option.inspect}" }
      raise ArgumentError, "Unknown Zakat #{option.to_s.humanize(capitalize: false)}: #{value.inspect}" unless valid_option?(option, value)

      value.to_sym
    end

    # Fills in defaults and validates every value; unknown keys raise.
    def resolve_options(options = {})
      options = options.to_h.symbolize_keys
      unknown = options.keys - OPTIONS.keys
      raise ArgumentError, "Unknown Zakat options: #{unknown.join(', ')}" if unknown.any?

      DEFAULT_OPTIONS.merge(options).to_h { |option, value| [ option, validate_option!(option, value) ] }
    end

    # The school or standard an option follows, for the settings page.
    def basis(option, value)
      I18n.t("zakat.basis.#{option}.#{value}")
    end

    # One sentence per chosen option, naming its school or standard.
    def basis_for(options)
      resolve_options(options).map { |option, value| basis(option, value) }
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
