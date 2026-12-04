# Picks the zakat category of an account. A user's own setting wins; otherwise
# the default follows the account type and subtype. nil means "unclassified":
# such an account is left out of the total and flagged, never guessed.
module Zakat::Classifier
  GOLD_SUBTYPES = %w[gold gold_etf gold_mf sgb].freeze
  RETIREMENT_SUBTYPES = %w[
    pension retirement nps apy epf ppf super smsf
    401k roth_401k 403b 457b tsp ira roth_ira sep_ira simple_ira sipp workplace_pension_uk
    rrsp lira rrif lif lrif prif rlif dpsp prpp pillar_3a riester
  ].freeze
  RESIDENCE_SUBTYPES = %w[single_family_home apartment condominium townhouse second_home].freeze
  LAND_SUBTYPES = %w[plot commercial agri_land multi_family_home].freeze

  module_function

  def category_for(account, setting = nil)
    return setting.category if setting&.category.present?

    default_category(account, trade_intent: setting&.trade_intent_at_acquisition)
  end

  def default_category(account, trade_intent: false)
    subtype = account.subtype.to_s

    case account.accountable_type
    when "Depository" then "cash"
    when "Crypto" then "crypto"
    when "Investment" then investment_category(subtype, trade_intent)
    when "Property" then property_category(subtype, trade_intent)
    when "Vehicle" then "personal_use"
    when "CreditCard", "OtherLiability" then "debt_current"
    when "Loan" then "debt_long_term"
    end
  end

  def investment_category(subtype, trade_intent)
    return "gold_savings" if GOLD_SUBTYPES.include?(subtype)
    return "retirement" if retirement_subtype?(subtype)

    trade_intent ? "investment_trading" : "investment_long_term"
  end

  def property_category(subtype, trade_intent)
    return "rental" if subtype == "investment_property"
    return "residence" if RESIDENCE_SUBTYPES.include?(subtype)
    return "trade_goods" if trade_intent

    LAND_SUBTYPES.include?(subtype) ? "long_term_property" : "residence"
  end

  def retirement_subtype?(subtype)
    return true if RETIREMENT_SUBTYPES.include?(subtype)

    defined?(Investment::SUBTYPES) && Investment::SUBTYPES.dig(subtype, :tax_treatment) == :tax_deferred
  end

  def debt?(category)
    %w[debt_current debt_long_term].include?(category)
  end
end
