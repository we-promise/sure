module Zakat::Contract
  VERSION = 1
  ZERO = BigDecimal("0")
  ONE = BigDecimal("1")
  CLASSIFICATIONS = %w[monetary_cash personal_asset rental_asset operating_asset precious_metal trade_asset trading_share long_term_share receivable crypto fund pension bond sukuk agriculture livestock unknown].freeze
  PURPOSES = %w[unknown owned_savings personal_use rental operating trade long_term_income].freeze
  OWNERSHIP = %w[unknown confirmed third_party joint_confirmed].freeze
  CAPACITY = %w[unknown confirmed_eligible confirmed_not_eligible].freeze
  CONTINUITY = %w[unknown confirmed_no_depletion confirmed_depletion].freeze
  LIABILITY_TYPES = %w[CreditCard Loan OtherLiability].freeze
  EXCLUSIONS = { entrusted: :entrusted_amount, prohibited_remaining: :prohibited_remaining_amount, other_approved: :other_approved_exclusion_amount }.freeze
  PURPOSE_CLASSIFICATIONS = {
    "owned_savings" => "monetary_cash", "personal_use" => "personal_asset", "rental" => "rental_asset",
    "operating" => "operating_asset", "trade" => "trade_asset", "long_term_income" => "long_term_share"
  }.freeze

  Evidence = Data.define(:kind, :source_key, :effective_on, :observed_at, :reference)
  FxEvidence = Data.define(:kind, :rate, :quoted_on, :requested_on, :from, :to, :row_id, :source, :validation)
  Item = Data.define(:source_key, :component_key, :source_type, :as_of, :source_observed_on, :source_updated_at,
    :source_amount, :original_currency, :normalized_amount, :ownership_share, :confirmed_owned_exclusions,
    :normalized_owned_exclusions, :classification, :purpose, :ownership_state, :fx, :evidence, :data_state, :issues)
  Liability = Data.define(:source_key, :obligation_key, :as_of, :currency, :ownership_share, :remaining_principal,
    :remaining_attributable_principal, :confirmed_eligible_amount, :normalized_eligible_amount, :policy_id,
    :rule_version, :payment_links, :fx, :evidence, :data_state, :issues)
  Eligibility = Data.define(:capacity, :hawl_start, :lunar_anniversary, :continuity, :evidence, :contradictions, :inventory_complete)
  MetalQuote = Data.define(:metal, :price_per_gram, :currency, :quoted_on, :normalized_price_per_gram, :fx, :evidence, :data_state)
  ThresholdFact = Data.define(:as_of, :basis, :quotes, :issues)
  Coverage = Data.define(:state, :from, :to, :missing_facts, :provenance)
  Endpoint = Data.define(:date, :items, :liabilities, :liability_inventory_confirmed, :threshold_as_of, :capacity, :evidence, :inventory_complete)
  History = Data.define(:start_snapshot, :end_snapshot, :coverage, :confirmations, :contradictions)
  SyncEvidence = Data.define(:authorized_source_key, :latest_sync_id, :latest_state, :latest_started_at,
    :latest_completed_at, :last_successful_sync_id, :last_successful_completed_at)
  SyncState = Data.define(:state, :authorized_accounts, :read_fingerprint, :coherent)
  Warning = Data.define(:code, :severity, :authorized_source_key, :explanation_key)
  AssessmentInput = Data.define(:contract_version, :requested_date, :assessment_date, :observed_at, :timezone,
    :currency, :policy_id, :rule_version, :policy, :eligibility, :threshold_facts, :items, :liabilities,
    :liability_inventory_confirmed, :history, :sync_state, :warnings, :input_revision)
  Breakdown = Data.define(:source_key, :component_key, :as_of, :original_currency, :source_amount,
    :ownership_share, :normalized_component, :exclusions_or_deduction, :included_amount, :classification,
    :treatment, :reason_codes, :rule, :fx, :evidence, :data_state)
  MonetaryGroup = Data.define(:group_id, :policy_id, :rule_version, :currency, :start_date, :end_date, :gross_eligible,
    :eligible_deductions, :net_zakatable, :start_nisab, :end_nisab, :rate, :estimated_amount, :completeness,
    :eligibility_status, :reason_codes)
  AssessmentResult = Data.define(:contract_version, :policy_id, :rule_version, :requested_date, :assessment_date,
    :currency, :observed_at, :input_revision, :completeness, :eligibility_status, :result_kind, :payment_status,
    :supported_subtotal, :supported_subset_estimate, :gross_eligible, :eligible_deductions, :net_zakatable, :nisab, :rate, :estimated_amount,
    :confirmed_due_amount, :anniversary, :coverage, :groups, :breakdown, :warnings, :reason_codes, :sync_state)

  def self.decimal(value)
    case value
    when BigDecimal, Integer then number = value.to_d
    when String
      return unless value.match?(/\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)\z/)
      number = BigDecimal(value)
    end

    number if number&.finite?
  end

  def self.date(value)
    return value if value.instance_of?(Date)
    return unless value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}\z/)

    Date.iso8601(value)
  rescue Date::Error
    nil
  end

  def self.currency?(value)
    value.is_a?(String) && value.match?(/\A[A-Z]{3}\z/) && Money::Currency.all.key?(value.downcase)
  end

  def self.freeze_snapshot(record)
    case record
    when Data then record.to_h.each_value { |value| freeze_snapshot(value) }
    when Array then record.each { |value| freeze_snapshot(value) }
    when Hash
      record.each do |key, value|
        freeze_snapshot(key)
        freeze_snapshot(value)
      end
    end
    record.freeze
  end

  def self.validate_currency(record, attribute, optional: false)
    value = record.public_send(attribute)
    return if optional && value.nil?

    record.errors.add(attribute, :invalid) unless currency?(value)
  end

  def self.validate_decimal(record, attribute, precision:, scale:, min: ZERO, max: nil, positive: false)
    raw = record.read_attribute_before_type_cast(attribute)
    return if raw.nil? || raw == ""

    value = decimal(raw)
    valid = value && value >= min && value < 10**(precision - scale) && value.round(scale) == value
    valid &&= (!max || value <= max) && (!positive || value.positive?)
    record.errors.add(attribute, :invalid) unless valid
  end

  def self.validate_as_of(record)
    value = date(record.read_attribute_before_type_cast(:as_of))
    record.errors.add(:as_of, :invalid) unless value && value <= Date.current
  end

  def self.validate_account_access(record)
    user = record.profile&.user
    return if user && (!Current.user || Current.user == user) && user.accessible_accounts.exists?(id: record.account_id)

    record.errors.add(:account, :invalid)
  end
end
