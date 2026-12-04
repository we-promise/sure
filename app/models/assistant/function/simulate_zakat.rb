class Assistant::Function::SimulateZakat < Assistant::Function
  include Assistant::Function::ZakatSupport

  class << self
    def name
      "simulate_zakat"
    end

    def description
      <<~INSTRUCTIONS
        Answers "what if" questions about zakat without saving anything: the
        user's real records under another madhab, other rule choices
        (overrides: topic => option, see explain_zakat_rule for options) or
        parameters, optionally plus hypothetical holdings such as "if I bought
        2,000 of gold" or "if I paid off a 5,000 debt" (a debt holding is money
        the user would owe). Returns baseline and scenario side by side, the
        difference and the rules that changed. Hypothetical holdings are
        counted on the assessment date only; say so when you use them.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    rulebook = Zakat::Rulebook.instance
    build_schema(
      required: [],
      properties: {
        as_of: zakat_date_param,
        madhab: zakat_madhab_param("Madhab for the scenario (defaults to the user's saved profile)"),
        overrides: {
          type: "object",
          description: "Rule choices for the scenario, keyed by topic. Allowed options per topic: " +
            rulebook.topic_keys.map { |t| "#{t}: #{rulebook.options_for(t).join('|')}" }.join("; "),
          additionalProperties: { type: "string" }
        },
        params: {
          type: "object",
          description: "Numeric parameters: #{Zakat::Profile::NUMERIC_PARAMS.join(', ')}",
          additionalProperties: { type: "number" }
        },
        holdings: {
          type: "array",
          maxItems: Zakat::Scenario::MAX_HOLDINGS,
          description: "Hypothetical holdings in the user's primary currency",
          items: {
            type: "object",
            properties: {
              treatment: { type: "string", enum: Zakat::AccountTreatment::TREATMENTS },
              amount: { type: "number", exclusiveMinimum: 0 },
              label: { type: "string" }
            },
            required: %w[treatment amount]
          }
        }
      }
    )
  end

  def call(params = {})
    params_overrides = (params["params"] || {}).to_h.slice(*Zakat::Profile::NUMERIC_PARAMS)

    Zakat::Scenario.new(
      dataset: zakat_dataset(params["as_of"]),
      base_profile: saved_zakat_profile,
      madhab: params["madhab"].presence_in(Zakat::Profile::MADHABS),
      overrides: params["overrides"] || {},
      param_overrides: params_overrides,
      holdings: params["holdings"] || []
    ).as_json
  end
end
