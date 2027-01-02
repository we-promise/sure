# Gives an uncategorized transaction the category its merchant is clearly
# filed under (Family::MerchantCategoryFiller), in the rule's place in the
# order. Free, so offered without a provider. Never overrides a lock; what it
# can't decide falls through to later rules.
class Rule::ActionExecutor::FillMerchantCategory < Rule::ActionExecutor
  def label
    I18n.t("rules.action_executors.fill_merchant_category")
  end

  def claimed_attributes
    [ :category_id ]
  end

  def reserves_claimed_attributes?
    false
  end

  def execute(transaction_scope, value: nil, ignore_attribute_locks: false, rule_run: nil)
    rule.family.fill_merchant_categories(transaction_scope)
  end
end
