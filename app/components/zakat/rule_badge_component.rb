# A small rule id that opens the rule's text and sources.
class Zakat::RuleBadgeComponent < ApplicationComponent
  attr_reader :rule_id

  def initialize(rule_id:)
    @rule_id = rule_id
  end

  def render?
    rule_id.present? && Zakat::Rules.exists?(rule_id)
  end

  def rule
    @rule ||= Zakat::Rules.find(rule_id)
  end
end
