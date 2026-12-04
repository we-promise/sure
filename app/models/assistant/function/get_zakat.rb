class Assistant::Function::GetZakat < Assistant::Function
  include Assistant::Function::ZakatSupport

  MONTHS_SHOWN = 13

  class << self
    def name
      "get_zakat"
    end

    def description
      <<~INSTRUCTIONS
        Computes the user's zakat from their account balances, metal prices and
        madhab profile: status (due, paid, hawl in progress, below nisab, or
        missing prices), the nisab used, the hawl dates (Hijri anniversary),
        zakat due and outstanding after recorded payments, unpaid past years,
        zakat on harvests and livestock, and warnings.

        With include_lines, every account line shows its treatment, the weight
        applied and the rule_id it followed; use explain_zakat_rule to explain a
        rule_id. Read-only. Amounts are in `currency`. This is a calculation to
        help the user, not a fatwa: point them to a scholar for rulings that are
        flagged as needing verification.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: [],
      properties: {
        as_of: zakat_date_param,
        madhab: zakat_madhab_param("Compute under this madhab's defaults instead of the user's saved profile"),
        include_lines: { type: "boolean", description: "Include per-account lines, hawl events and the monthly breakdown (defaults to true)" }
      }
    )
  end

  def call(params = {})
    profile = zakat_profile_for(params["madhab"])
    dataset = zakat_dataset(params["as_of"])
    result = Zakat::Calculator.new(dataset, profile: profile).result

    payload = result.as_json(detail: params["include_lines"] != false)
    payload[:monthly] = payload[:monthly].last(MONTHS_SHOWN) if payload[:monthly]
    payload[:profile_saved] = ZakatProfile.find_by(user: user).present?
    payload.merge(in_kind: Zakat::InKind.new(user: user, profile: profile, as_of: dataset.as_of).as_json)
  end
end
