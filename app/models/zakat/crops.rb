# Crop zakat: due at harvest with no hawl, 10% when rain-fed, 5% when irrigated
# at cost, 7.5% when both are used equally. Harvests of the same crop in one
# Hijri year are combined for nisab. Which crops are zakatable, whether olives
# count, the nisab in kg and whether costs are deducted all follow the profile.
# Olive zakat may be paid from the pressed oil.
class Zakat::Crops
  RATES = { "rain" => BigDecimal("0.10"), "irrigated" => BigDecimal("0.05"), "mixed" => BigDecimal("0.075") }.freeze
  NISAB_KG = { "awsuq_653" => BigDecimal("653"), "awsuq_612" => BigDecimal("612"), "none" => BigDecimal("0") }.freeze

  STAPLES = %w[wheat barley rice corn lentils chickpeas dates raisins].freeze
  MEASURED_STORED = (STAPLES + %w[sesame almonds]).freeze
  MALIKI_OILS = %w[olives sesame].freeze

  Assessment = Data.define(:harvest_id, :crop, :harvested_on, :quantity_kg, :owned_kg, :season_kg, :nisab_kg,
                           :rate, :due_kg, :due_oil_kg, :zakatable, :reason, :rule_ids, :cash_value, :currency) do
    def as_json(*)
      to_h.transform_values { |v| v.is_a?(BigDecimal) ? v.to_f : v }
    end
  end

  attr_reader :profile

  def initialize(profile:)
    @profile = profile
  end

  def assess_all(harvests)
    seasons = harvests.group_by { |h| [ h.crop, Zakat::Hijri.from_date(h.harvested_on).year ] }
    harvests.map do |harvest|
      season = seasons[[ harvest.crop, Zakat::Hijri.from_date(harvest.harvested_on).year ]]
      assess(harvest, season_kg: season.sum { |h| owned_kg(h) })
    end
  end

  def assess(harvest, season_kg: owned_kg(harvest))
    owned = owned_kg(harvest)
    rules = [ profile.rule_for(:crops_scope).id ]
    rules << profile.rule_for(:olives).id if harvest.crop == "olives"

    unless zakatable_crop?(harvest.crop)
      return build(harvest, owned, season_kg, BigDecimal("0"), BigDecimal("0"), false, "not_zakatable_in_madhab", rules)
    end

    nisab = NISAB_KG.fetch(profile.setting(:crops_nisab))
    rules << profile.rule_for(:crops_nisab).id
    rate = RATES.fetch(harvest.irrigation)
    rules << profile.rule_for(:crops_rate).id

    if season_kg < nisab
      return build(harvest, owned, season_kg, nisab, rate, false, "below_nisab", rules)
    end

    build(harvest, owned, season_kg, nisab, rate, true, "due", rules)
  end

  def zakatable_crop?(crop)
    return profile.setting?(:olives, :zakatable) if crop == "olives"

    case profile.setting(:crops_scope)
    when "all_produce", "grown_for_yield" then true
    when "staple_plus_oils" then STAPLES.include?(crop) || MALIKI_OILS.include?(crop)
    when "staple_storable" then STAPLES.include?(crop)
    when "measured_stored" then MEASURED_STORED.include?(crop)
    else false
    end
  end

  private
    def owned_kg(harvest)
      BigDecimal(harvest.quantity_kg.to_s) * BigDecimal(harvest.ownership_percent.to_s) / 100
    end

    def build(harvest, owned, season_kg, nisab, rate, zakatable, reason, rules)
      due_kg = zakatable ? (owned * rate).round(3) : BigDecimal("0")
      due_oil = if zakatable && harvest.crop == "olives" && harvest.output_kg.present?
        (BigDecimal(harvest.output_kg.to_s) * BigDecimal(harvest.ownership_percent.to_s) / 100 * rate).round(3)
      end

      cash = cash_value(harvest, due_kg, due_oil, rules) if zakatable

      Zakat::Crops::Assessment.new(
        harvest_id: harvest.id, crop: harvest.crop, harvested_on: harvest.harvested_on,
        quantity_kg: BigDecimal(harvest.quantity_kg.to_s), owned_kg: owned.round(3), season_kg: season_kg.round(3),
        nisab_kg: nisab, rate: rate, due_kg: due_kg, due_oil_kg: due_oil, zakatable: zakatable, reason: reason,
        rule_ids: rules.uniq, cash_value: cash, currency: harvest.currency
      )
    end

    # Value of the share due, when the user gave a price and the profile allows
    # paying value. Costs other than irrigation are deducted only when the
    # profile says so, in proportion to the rate.
    def cash_value(harvest, due_kg, due_oil, rules)
      return nil unless harvest.price_per_kg.present? && profile.setting?(:pay_value, :allowed)

      rules << profile.rule_for(:pay_value).id
      quantity = due_oil || due_kg
      value = quantity * BigDecimal(harvest.price_per_kg.to_s)
      if harvest.costs_amount.present? && profile.setting?(:crops_costs, :deducted)
        rules << profile.rule_for(:crops_costs).id
        share = BigDecimal(harvest.ownership_percent.to_s) / 100
        value -= BigDecimal(harvest.costs_amount.to_s) * share * RATES.fetch(harvest.irrigation)
      end
      [ value, 0 ].max.round(2)
    end
end
