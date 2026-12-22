# How new transactions get their category or merchant, for the panels on those pages.
module AutomaticStepsHelper
  # Each panel's steps and the rule actions that run them, in the order a new household has.
  AUTOMATIC_STEPS = {
    categorize: { rules: "set_transaction_category", history: "bayes_categorize", ai: "auto_categorize" },
    detect_merchants: { history: "fill_similar_merchants", ai: "auto_detect_merchants" }
  }.freeze

  # The panel's steps in the household's rule order, those without a rule last.
  def automatic_steps(feature)
    steps = AUTOMATIC_STEPS.fetch(feature)
    positions = Current.family.rules.joins(:actions).where(rule_actions: { action_type: steps.values }).group("rule_actions.action_type").minimum(:position)
    steps.keys.sort_by.with_index { |step, index| [ positions[steps[step]] || Float::INFINITY, index ] }
  end

  def active_rules_count(action_type) = Current.family.classifier_rules(action_type).where(active: true).count

  # Merchants from bank connections or AI without a website, which AI can look up.
  def merchants_without_website
    @merchants_without_website ||= Current.family.assigned_merchants_for(Current.user).where(type: "ProviderMerchant", website_url: [ nil, "" ]).count
  end
end
