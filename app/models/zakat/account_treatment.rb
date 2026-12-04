# Decides how an account counts toward zakat: which treatment applies (the
# user's choice, else a default from the account's type and subtype), which
# rule governs it, and what share of its value is zakatable under a profile.
class Zakat::AccountTreatment
  TREATMENTS = %w[
    cash investment_gold long_term_equity trading_equity retirement crypto
    receivable property_for_sale jewelry exempt debt
  ].freeze

  # Which rule-catalog topic answers each treatment.
  TOPICS = {
    "cash" => :cash,
    "investment_gold" => :investment_gold,
    "long_term_equity" => :shares_long_term,
    "trading_equity" => :shares_trading,
    "retirement" => :retirement,
    "crypto" => :crypto,
    "receivable" => :receivables,
    "property_for_sale" => :property,
    "jewelry" => :jewelry,
    "exempt" => :personal_use,
    "debt" => :debts
  }.freeze

  RETIREMENT_SUBTYPES = %w[
    401k roth_401k 403b 457b tsp ira roth_ira sep_ira simple_ira 529_plan hsa
    lisa sipp workplace_pension_uk rrsp lira rrif lif lrif prif rlif dpsp prpp resp rdsp
    super smsf pillar_3a riester pension retirement nps apy epf ppf ssy
  ].freeze
  GOLD_SUBTYPES = %w[gold gold_etf gold_mf sgb].freeze
  INVESTMENT_PROPERTY_SUBTYPES = %w[investment_property plot commercial agri_land].freeze

  attr_reader :account, :setting

  def initialize(account, setting: nil)
    @account = account
    @setting = setting
  end

  def treatment
    setting&.treatment.presence || default_treatment
  end

  def default?
    setting&.treatment.blank?
  end

  # A default we could not infer with confidence; the user should confirm it.
  def needs_review?
    default? && default_needs_review?
  end

  def topic
    TOPICS.fetch(treatment)
  end

  def rule(profile)
    profile.rule_for(topic)
  end

  def debt?
    treatment == "debt"
  end

  # The holdings of a long-term investment account are weighted; any cash it
  # holds is plain cash.
  def splits_cash?
    treatment == "long_term_equity"
  end

  # Share of the account's value (0..1) that is zakatable under the profile.
  # An explicit percentage set by the user wins for any asset treatment.
  def weight(profile)
    return BigDecimal("0") if debt?
    return percent(setting.zakatable_percent, nil) if custom_weight?

    self.class.weight_for(treatment, profile)
  end

  # Profile-default weight for a treatment. The assistant's what-if tool uses it
  # too, so a hypothetical holding is weighed exactly like a real account.
  def self.weight_for(treatment, profile)
    case treatment.to_s
    when "cash", "investment_gold", "trading_equity", "crypto", "receivable", "property_for_sale"
      BigDecimal("1")
    when "long_term_equity"
      if profile.setting?(:shares_long_term, :market_value)
        BigDecimal("1")
      else
        BigDecimal(profile.param(:long_term_equity_percent).to_s) / 100
      end
    when "retirement"
      case profile.setting(:retirement)
      when "full" then BigDecimal("1")
      when "exempt_until_received" then BigDecimal("0")
      else BigDecimal(profile.param(:retirement_accessible_percent).to_s) / 100
      end
    when "jewelry"
      profile.setting?(:jewelry, :zakatable) ? BigDecimal("1") : BigDecimal("0")
    else
      BigDecimal("0")
    end
  end

  # The user's share of the account (0..1). The owner counts it in full; a user
  # it is shared with counts none of it unless they say otherwise, so the same
  # money is never assessed twice inside one family.
  def ownership(user)
    if setting&.ownership_percent.present?
      BigDecimal(setting.ownership_percent.to_s) / 100
    elsif account.owner_id.nil? || account.owner_id == user.id
      BigDecimal("1")
    else
      BigDecimal("0")
    end
  end

  def default_ownership?
    setting&.ownership_percent.blank?
  end

  def annual_due_amount
    setting&.annual_due_amount
  end

  def custom_weight?
    setting&.zakatable_percent.present?
  end

  private
    def percent(override, fallback)
      value = override.present? ? BigDecimal(override.to_s) : fallback
      value / 100
    end

    def subtype
      account.subtype.to_s
    end

    def default_treatment
      return "debt" if account.classification == "liability"

      case account.accountable_type
      when "Depository"
        subtype == "hsa" ? "retirement" : "cash"
      when "Investment"
        if GOLD_SUBTYPES.include?(subtype) then "investment_gold"
        elsif RETIREMENT_SUBTYPES.include?(subtype) then "retirement"
        else "long_term_equity"
        end
      when "Crypto"
        "crypto"
      else
        # Property, Vehicle, OtherAsset: personal-use by default. Investment
        # property and other assets may well be zakatable, so they are flagged.
        "exempt"
      end
    end

    def default_needs_review?
      case account.accountable_type
      when "Property" then INVESTMENT_PROPERTY_SUBTYPES.include?(subtype)
      when "OtherAsset" then true
      when "Investment" then subtype.blank? || %w[other angel trust].include?(subtype)
      when "Loan" then annual_due_amount.blank?
      when "OtherLiability" then true
      else false
      end
    end
end
