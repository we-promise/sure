class Assistant::Function::ExplainZakatRule < Assistant::Function
  include Assistant::Function::ZakatSupport

  class << self
    def name
      "explain_zakat_rule"
    end

    def description
      <<~INSTRUCTIONS
        Explains a zakat ruling from the app's rule catalog: what it says, which
        schools hold it, its sources, the alternatives, and which one the user's
        profile applies. Pass a rule_id (as returned on get_zakat lines, e.g.
        "HAWL-HNF") or a topic (e.g. "jewelry", "debts", "nisab_basis"). With
        neither, lists every topic with the user's current choice. Cite the
        returned sources rather than inventing references. Read-only.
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
        rule_id: { type: "string", enum: rulebook.rules.map(&:id), description: "A rule id such as HAWL-HNF" },
        topic: { type: "string", enum: rulebook.topic_keys, description: "A rule topic such as jewelry" }
      }
    )
  end

  def call(params = {})
    rulebook = Zakat::Rulebook.instance
    profile = saved_zakat_profile

    topic = if params["rule_id"].present?
      rulebook.rule(params["rule_id"]).topic
    elsif params["topic"].present?
      params["topic"]
    end

    return overview(rulebook, profile) if topic.nil?

    {
      topic: topic,
      label: rulebook.topic_label(topic),
      requested_rule: params["rule_id"].presence,
      applied_by_user: profile.rule_for(topic).id,
      user_customized: profile.custom?(topic),
      needs_verification: profile.needs_verification?(topic),
      options: rulebook.options_for(topic).map { |option| rulebook.rule_for(topic, option).as_json },
      madhab_defaults: rulebook.madhabs.to_h { |m| [ m, Zakat::Profile.new(madhab: m).rule_for(topic).id ] }
    }
  rescue Zakat::Rulebook::Error => e
    { error: e.message }
  end

  private
    def overview(rulebook, profile)
      {
        madhab: profile.madhab,
        madhab_label: profile.label,
        contested_topics: rulebook.contested_topics,
        topics: rulebook.topic_keys.map do |topic|
          rule = profile.rule_for(topic)
          { topic: topic, label: rulebook.topic_label(topic), rule_id: rule.id, title: rule.title, customized: profile.custom?(topic) }
        end
      }
    end
end
