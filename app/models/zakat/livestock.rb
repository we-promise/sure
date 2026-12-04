# Livestock zakat by the schedule in Abu Bakr's letter (Bukhari 1454) for
# sheep/goats and camels, and the Mu'adh hadith (Tirmidhi 623) for cattle.
# Due in kind, on the head count, after a full hawl. Herds held for trade are
# valued like trade goods instead; free-grazing and working-animal conditions
# follow the profile.
class Zakat::Livestock
  # [minimum count, what is due]
  CAMEL_BRACKETS = [
    [ 5, { sheep: 1 } ], [ 10, { sheep: 2 } ], [ 15, { sheep: 3 } ], [ 20, { sheep: 4 } ],
    [ 25, { bint_makhad: 1 } ], [ 36, { bint_labun: 1 } ], [ 46, { hiqqa: 1 } ],
    [ 61, { jadhaa: 1 } ], [ 76, { bint_labun: 2 } ], [ 91, { hiqqa: 2 } ]
  ].freeze

  Assessment = Data.define(:herd_id, :species, :purpose, :head_count, :owned_heads, :due, :zakatable,
                           :reason, :rule_ids, :value_per_head, :currency, :cash_value, :hawl_complete) do
    def as_json(*)
      to_h.merge(owned_heads: owned_heads.to_f, value_per_head: value_per_head&.to_f, cash_value: cash_value&.to_f)
    end
  end

  class << self
    def sheep_due(count)
      return 0 if count < 40
      return 1 if count <= 120
      return 2 if count <= 200
      return 3 if count < 400

      count / 100
    end

    # A one-year calf (tabi') per 30 and a two-year cow (musinna) per 40,
    # choosing the combination that covers the count.
    def cattle_due(count)
      return {} if count < 30

      best = nil
      (0..(count / 40)).each do |musinna|
        rest = count - musinna * 40
        tabi = rest / 30
        covered = musinna * 40 + tabi * 30
        candidate = { tabi: tabi, musinna: musinna }.reject { |_, v| v.zero? }
        best = [ covered, candidate ] if best.nil? || covered > best.first
      end
      best.last
    end

    # Above 120 the majority use one bint labun per 40 and one hiqqa per 50
    # (Hanafi practice restarts the count; that variant is documented as
    # unsupported and the majority schedule is applied).
    def camel_due(count)
      return {} if count < 5
      if count <= 120
        return CAMEL_BRACKETS.reverse.find { |min, _| count >= min }.last
      end

      best = nil
      (0..(count / 50)).each do |hiqqa|
        rest = count - hiqqa * 50
        bint_labun = rest / 40
        covered = hiqqa * 50 + bint_labun * 40
        candidate = { hiqqa: hiqqa, bint_labun: bint_labun }.reject { |_, v| v.zero? }
        best = [ covered, candidate ] if best.nil? || covered > best.first
      end
      best.last
    end
  end

  attr_reader :profile, :as_of

  def initialize(profile:, as_of: Date.current)
    @profile = profile
    @as_of = as_of
  end

  def assess(herd)
    owned = (BigDecimal(herd.head_count.to_s) * BigDecimal(herd.ownership_percent.to_s) / 100).floor
    hawl_complete = profile.hawl_due_on(herd.held_since) <= as_of
    rules = [ profile.rule_for(:livestock_schedule).id ]

    if herd.purpose == "trade"
      value = herd.price_per_head && BigDecimal(herd.price_per_head.to_s) * owned
      return build(herd, owned, {}, value.present?, "trade_goods", [ "STK-TRADE" ], value, hawl_complete)
    end

    if %w[fed working].include?(herd.purpose) && profile.setting?(:livestock_grazing, :required)
      return build(herd, owned, {}, false, "not_grazing", rules + [ profile.rule_for(:livestock_grazing).id ], nil, hawl_complete)
    end

    due = case herd.species
    when "sheep_goat" then (n = self.class.sheep_due(owned)).positive? ? { sheep: n } : {}
    when "cattle" then self.class.cattle_due(owned)
    when "camel" then self.class.camel_due(owned)
    else {}
    end

    reason = if due.empty? then "below_nisab"
    elsif !hawl_complete then "hawl_in_progress"
    else "due"
    end

    rules << profile.rule_for(:livestock_grazing).id
    cash = due.any? && herd.price_per_head && profile.setting?(:pay_value, :allowed) ? estimate_value(herd, due) : nil
    rules << profile.rule_for(:pay_value).id if cash

    build(herd, owned, due, due.any?, reason, rules, cash, hawl_complete)
  end

  private
    def build(herd, owned, due, zakatable, reason, rule_ids, cash_value, hawl_complete)
      Assessment.new(
        herd_id: herd.id, species: herd.species, purpose: herd.purpose, head_count: herd.head_count,
        owned_heads: owned, due: due, zakatable: zakatable, reason: reason, rule_ids: rule_ids.uniq,
        value_per_head: herd.price_per_head, currency: herd.currency,
        cash_value: reason == "trade_goods" ? cash_value && (cash_value * profile.rate).round(2) : cash_value&.round(2),
        hawl_complete: hawl_complete
      )
    end

    # Rough cash value of the animals due, priced at the herd's average head.
    def estimate_value(herd, due)
      BigDecimal(herd.price_per_head.to_s) * due.values.sum
    end
end
