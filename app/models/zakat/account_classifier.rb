# Decides how an account counts for Zakat: the user's own setting when there
# is one, otherwise a default from the account type and subtype. The defaults
# are the "How Sure accounts map to rules" table in docs/zakat/RULES.md.
#
# The result says what share of the balance is zakatable. Debts are returned
# as such; how much of a debt may be subtracted depends on the family's debt
# rule (R10) and is decided when the wealth series is built.
class Zakat::AccountClassifier
  # Property held to earn rent or for its land value, rather than lived in.
  RENTAL_PROPERTY_SUBTYPES = %w[investment_property commercial plot agri_land].freeze
  EXEMPT_TREATMENTS = %w[personal_use rental exempt].freeze

  RULE_KEYS = {
    "cash" => :cash,
    "gold_silver" => :gold_silver,
    "jewelry" => :gold_silver,
    "trade_goods" => :trade_goods,
    "investment_full" => :shares,
    "investment_partial" => :shares,
    "retirement_accessible" => :retirement,
    "personal_use" => :personal_use,
    "rental" => :rental,
    "exempt" => :unclassified,
    "debt_short_term" => :debts,
    "debt_long_term" => :debts
  }.freeze

  # kind: :asset, :debt or :exempt. percent is the zakatable share of an
  # asset's balance (0–100), and nil for a debt. source is :user when the
  # user chose the treatment, :auto otherwise. needs_review marks a default
  # the user should confirm (rental property, other assets).
  Result = Data.define(:treatment, :kind, :percent, :rule_key, :source, :needs_review) do
    def counted?
      kind == :debt || percent.positive?
    end
  end

  def initialize(profile: nil)
    @profile = profile
  end

  def classify(account)
    setting = account.zakat_account_setting
    user_choice = setting.present? && setting.treatment != "auto"
    treatment = user_choice ? setting.treatment : default_treatment(account)

    Result.new(
      treatment: treatment.to_sym,
      kind: kind_for(treatment),
      percent: percent_for(treatment, setting),
      rule_key: RULE_KEYS.fetch(treatment),
      source: user_choice ? :user : :auto,
      needs_review: !user_choice && needs_review?(account, treatment)
    )
  end

  def default_treatment(account)
    case account.accountable_type
    when "Depository" then "cash"
    when "Investment" then account.accountable&.tax_treatment == :tax_deferred ? "retirement_accessible" : "investment_full"
    when "Crypto" then "trade_goods"
    when "Property" then RENTAL_PROPERTY_SUBTYPES.include?(account.subtype) ? "rental" : "personal_use"
    when "Vehicle" then "personal_use"
    when "CreditCard", "OtherLiability" then "debt_short_term"
    when "Loan" then "debt_long_term"
    else account.liability? ? "debt_short_term" : "exempt"
    end
  end

  private
    attr_reader :profile

    def kind_for(treatment)
      if ZakatAccountSetting::DEBT_TREATMENTS.include?(treatment)
        :debt
      elsif EXEMPT_TREATMENTS.include?(treatment) || (treatment == "jewelry" && !profile&.jewelry_zakatable?)
        :exempt
      else
        :asset
      end
    end

    def percent_for(treatment, setting)
      case treatment
      when "cash", "gold_silver", "trade_goods", "investment_full" then BigDecimal("100")
      when "investment_partial", "retirement_accessible" then setting&.zakatable_percent || BigDecimal("100")
      when "jewelry" then profile&.jewelry_zakatable? ? BigDecimal("100") : BigDecimal("0")
      when "debt_short_term", "debt_long_term" then nil
      else BigDecimal("0")
      end
    end

    def needs_review?(account, treatment)
      account.accountable_type == "OtherAsset" || treatment == "rental"
    end
end
