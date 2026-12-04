class Assistant::Function::GetZakat < Assistant::Function
  class << self
    def name
      "get_zakat"
    end

    def description
      <<~INSTRUCTIONS
        Use this to get the user's own zakat estimate and how it was worked out.

        This is great for answering questions like:
        - How much zakat do I owe, and when is it due?
        - Why is my zakat this amount? Which accounts count and which rules apply?
        - What would it be under the Hanafi or Shafi'i preset?

        The result is an estimate, not a fatwa: say so, cite the rule ids and their
        sources, and suggest asking a qualified scholar about personal cases.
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
        madhab: {
          type: "string",
          enum: Zakat::Profile::MADHABS,
          description: "Preview another preset without saving it (defaults to the user's setting)"
        }
      }
    )
  end

  def call(params = {})
    madhab = params["madhab"].presence_in(Zakat::Profile::MADHABS)
    result = user.zakat_result(madhab: madhab)

    {
      as_of_date: result.as_of,
      madhab: result.madhab,
      status: result.status,
      estimate_only: true,
      zakat_due: result.zakat_due.format,
      optional_early_payment: result.zakat_advance.format,
      paid: result.paid_total.format,
      remaining: result.remaining.format,
      rate: "#{(result.rate * 100).round(3)}%",
      hawl: { start: result.hawl_start, end: result.hawl_end, days_remaining: result.days_remaining },
      nisab: {
        amount: result.nisab&.amount&.format,
        standard: result.nisab&.standard,
        grams: result.nisab&.grams,
        price_date: result.nisab&.price_date,
        price_source: result.nisab&.price_source
      },
      zakatable_base: result.base.format,
      confidence: result.confidence,
      accounts: result.lines.map { |line| line_payload(line) },
      debts: result.deductions.map { |line| line_payload(line) },
      warnings: result.warnings.map { |w| w.code.to_s }.uniq,
      rules: result.rules.map do |rule|
        { id: rule.id, title: rule.title, sources: rule.sources.map { |s| [ s.name, s.ref ].compact.join(", ") } }
      end
    }
  end

  private
    def line_payload(line)
      {
        account: line.account_name,
        category: line.category,
        value: line.value.format,
        zakatable: line.zakatable.format,
        counted: line.counted,
        rule: line.rule_id,
        note: line.note
      }.compact
    end
end
