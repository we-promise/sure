class Assistant::Function::SearchZakatRules < Assistant::Function
  class << self
    def name
      "search_zakat_rules"
    end

    def description
      <<~INSTRUCTIONS
        Use this for any general question about zakat rulings: nisab, the hawl, the rate,
        jewelry, debts, shares, property, retirement, early payment, the Hanafi and
        Shafi'i differences, and so on.

        Answer only from the rules this returns. Cite each rule id and its sources, with
        links when given. If no rule covers the question, say the app's sources do not
        cover it and give the official fatwa bodies this returns, with their links and
        phone numbers. Do not add rulings of your own.
        For the user's own amount, use get_zakat instead.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: [ "query" ],
      properties: {
        query: { type: "string", description: "The user's question or its key words, in Arabic or English" }
      }
    )
  end

  def call(params = {})
    rules = Zakat::RuleSearch.new(params["query"]).results

    {
      matched: rules.any?,
      rules: rules.map { |rule| serialize(rule) },
      fatwa_bodies: Zakat::FatwaBodies.all.map { |body| serialize_body(body) },
      note: "These are the rules and sources the app uses. If none fits, say so and refer the user to the fatwa_bodies; do not answer from elsewhere."
    }
  end

  private
    def serialize_body(body)
      { name: body.name, name_ar: body.name_ar, url: body.url, phone: body.phone }.compact
    end

    def serialize(rule)
      {
        id: rule.id,
        title: rule.title,
        title_ar: rule.title_for(:ar),
        text: rule.text,
        text_ar: rule.text_for(:ar),
        madhab_scope: rule.madhab_scope,
        status: rule.status,
        sources: rule.sources.map { |s| { name: s.name, ref: s.ref, url: s.url }.compact }
      }
    end
end
