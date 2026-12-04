class Zakat::RuleBadgeComponent < ApplicationComponent
  attr_reader :rule

  def initialize(rule_id:)
    @rule = rule_id.present? && Zakat::Rules.exists?(rule_id) ? Zakat::Rules.find(rule_id) : nil
  end

  def render?
    rule.present?
  end
end
