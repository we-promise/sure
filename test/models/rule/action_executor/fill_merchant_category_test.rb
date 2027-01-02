require "test_helper"

class Rule::ActionExecutor::FillMerchantCategoryTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:empty)
    @account = @family.accounts.create!(name: "Merchant category rules", balance: 0, currency: "USD", accountable: Depository.new)
    @shop = @family.merchants.create!(name: "Acme Apparel")
    @market = @family.merchants.create!(name: "Everything Store")
    @clothing = @family.categories.create!(name: "Clothing")
    @gifts = @family.categories.create!(name: "Gifts")
    @fallback = @family.categories.create!(name: "Fallback")
  end

  def transaction(name, **attributes)
    create_transaction(account: @account, name: name, **attributes).transaction
  end

  def rule(name, action_type, value: nil, uncategorized: false)
    conditions = [ Rule::Condition.new(condition_type: "transaction_merchant", operator: "is_not_null") ]
    conditions << Rule::Condition.new(condition_type: "transaction_category", operator: "is_null") if uncategorized

    @family.rules.create!(
      name: name,
      resource_type: "transaction",
      active: true,
      conditions: conditions,
      actions: [ Rule::Action.new(action_type: action_type, value: value) ]
    )
  end

  test "is a value-less action that doesn't reserve the category" do
    executor = Rule::ActionExecutor::FillMerchantCategory.new(rules(:one))

    assert_equal "function", executor.type
    assert_equal [ :category_id ], executor.claimed_attributes
    assert_not executor.reserves_claimed_attributes?
    assert_includes Rule::Action::SUPPORTED_ACTION_TYPES, "fill_merchant_category"
  end

  test "fills what its merchant's history decides and lets the rest fall through to later rules" do
    2.times { transaction("Acme purchase", merchant: @shop, category: @clothing, date: 1.week.ago.to_date) }
    transaction("Store purchase", merchant: @market, category: @clothing, date: 1.week.ago.to_date)
    transaction("Store purchase", merchant: @market, category: @gifts, date: 1.week.ago.to_date)
    refund = transaction("JANE DOE", merchant: @shop, amount: -40)
    mixed = transaction("Store refund", merchant: @market, amount: -10)

    rule("From merchant", "fill_merchant_category")
    rule("Fallback", "set_transaction_category", value: @fallback.id, uncategorized: true)

    Rule::Runner.new(@family, rules: @family.rules.where(active: true), execution_type: "manual").run

    assert_equal @clothing, refund.reload.category
    assert_equal @fallback, mixed.reload.category
  end
end
