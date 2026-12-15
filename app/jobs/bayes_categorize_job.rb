# Settings → Classifier's Run: the matcher and the merchant category fill
# (each when a rule with its action is on), then Bayes, over the uncategorized
# transactions, outside the rule order. After a sync they run as rules.
class BayesCategorizeJob < ApplicationJob
  queue_as :medium_priority

  def perform(family)
    family.fill_similar_merchants if family.classifier_rule_active?("fill_similar_merchants")
    family.fill_merchant_categories if family.classifier_rule_active?("fill_merchant_category")
    family.bayes_categorize_uncategorized
  end
end
