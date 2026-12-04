# "What if" for zakat: the user's real records under a different madhab, rule
# choices or parameters, optionally plus hypothetical holdings. Nothing is
# saved. Hypothetical holdings are added on the assessment date only, so the
# hawl itself is not re-run for them; the result says so.
class Zakat::Scenario
  Holding = Data.define(:treatment, :amount, :label)

  MAX_HOLDINGS = 10

  attr_reader :dataset, :base_profile, :holdings

  def initialize(dataset:, base_profile:, madhab: nil, overrides: {}, param_overrides: {}, holdings: [])
    @dataset = dataset
    @base_profile = base_profile
    @madhab = madhab.presence || base_profile.madhab
    @overrides = overrides.to_h
    @param_overrides = param_overrides.to_h
    @holdings = parse_holdings(holdings)
  end

  def profile
    @profile ||= begin
      keep = @madhab == base_profile.madhab
      Zakat::Profile.new(
        madhab: @madhab,
        overrides: (keep ? base_profile.overrides : {}).merge(@overrides.transform_keys(&:to_s)),
        param_overrides: (keep ? base_profile.param_overrides : {}).merge(@param_overrides.transform_keys(&:to_s))
      )
    end
  end

  def baseline
    @baseline ||= Zakat::Calculator.new(dataset, profile: base_profile).result
  end

  def result
    @result ||= Zakat::Calculator.new(dataset, profile: profile).result
  end

  def holding_lines
    @holding_lines ||= holdings.map do |holding|
      weight = holding.treatment == "debt" ? debt_weight : Zakat::AccountTreatment.weight_for(holding.treatment, profile)
      signed = holding.treatment == "debt" ? -holding.amount : holding.amount
      { label: holding.label, treatment: holding.treatment, amount: holding.amount.to_f, weight: weight.to_f, zakatable: (signed * weight).round(2).to_f }
    end
  end

  def zakatable_wealth
    [ result.zakatable_wealth + holding_lines.sum { |line| BigDecimal(line[:zakatable].to_s) }, 0 ].max
  end

  def meets_nisab?
    result.nisab.present? && zakatable_wealth >= result.nisab.value
  end

  # Zakat for the scenario on its assessment date. Without hypothetical
  # holdings this is the calculator's own figure.
  def estimated_zakat
    return result.headline_amount if holdings.empty?
    return BigDecimal("0") unless meets_nisab?

    (zakatable_wealth * profile.rate).round(2)
  end

  def changed_rules
    Zakat::Rulebook.instance.topic_keys.filter_map do |topic|
      before = base_profile.setting(topic)
      after = profile.setting(topic)
      next if before == after

      { topic: topic, from: base_profile.rule_for(topic).id, to: profile.rule_for(topic).id, to_title: profile.rule_for(topic).title }
    end
  end

  def as_json(*)
    {
      currency: dataset.currency,
      baseline: summary(baseline, baseline.headline_amount, baseline.zakatable_wealth),
      scenario: summary(result, estimated_zakat, zakatable_wealth).merge(meets_nisab: meets_nisab?),
      difference: (estimated_zakat - baseline.headline_amount).round(2).to_f,
      changed_rules: changed_rules,
      hypothetical_holdings: holding_lines,
      notes: notes
    }
  end

  private
    def summary(result, zakat, wealth)
      {
        madhab: result.profile.madhab,
        status: result.status,
        assessment_date: result.assessment_date,
        zakatable_wealth: wealth.round(2).to_f,
        nisab: result.nisab&.value&.round(2)&.to_f,
        nisab_metal: result.nisab&.metal,
        rate: result.rate.to_f,
        zakat: zakat.round(2).to_f
      }
    end

    # Debts reduce wealth unless the profile deducts none.
    def debt_weight
      profile.setting?(:debts, :none) ? BigDecimal("0") : BigDecimal("1")
    end

    def notes
      notes = []
      notes << "hypothetical_holdings_assessed_on_assessment_date_only" if holdings.any?
      notes << "no_metal_price" if result.nisab.nil?
      notes
    end

    def parse_holdings(raw)
      Array(raw).first(MAX_HOLDINGS).filter_map do |entry|
        entry = entry.to_h.stringify_keys
        treatment = entry["treatment"].to_s
        amount = BigDecimal(entry["amount"].to_s) rescue nil
        next unless Zakat::AccountTreatment::TREATMENTS.include?(treatment) && amount&.positive?

        Holding.new(treatment: treatment, amount: amount, label: entry["label"].to_s.first(80).presence)
      end
    end
end
