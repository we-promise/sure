require "test_helper"

class Merchant::MergerTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:dylan_family)
    @target = merchants(:netflix)
    @source = merchants(:amazon)
  end

  # Regression: issue #1977. Merging merchants reassigns merchant_id via
  # update_all; without flagging the entries as user_modified, the next
  # provider sync reverts the merge.
  test "merge! flags reassigned transactions as user_modified" do
    entry = create_transaction(merchant: @source)
    assert_not entry.user_modified?

    Merchant::Merger.new(family: @family, target_merchant: @target, source_merchants: [ @source ]).merge!

    entry.reload
    assert_equal @target.id, entry.entryable.merchant_id, "transaction is reassigned to the target merchant"
    assert entry.user_modified?, "merged transaction's entry must be flagged so provider sync won't revert it"
  end

  test "merge! moves the source's recurring series to the target instead of deleting them" do
    series = recurring_transactions(:inactive_subscription)
    assert_equal @source.id, series.merchant_id

    Merchant::Merger.new(family: @family, target_merchant: @target, source_merchants: [ @source ]).merge!

    assert_not Merchant.exists?(@source.id)
    assert_equal @target.id, series.reload.merchant_id, "the series survives the source's deletion"
  end

  test "merge! changes nothing when a source series collides with one the target already has" do
    source_series = recurring_transactions(:inactive_subscription)
    @family.recurring_transactions.create!(
      account: source_series.account, merchant: @target, amount: source_series.amount, currency: source_series.currency,
      expected_day_of_month: 20, next_expected_date: 1.month.from_now.to_date, last_occurrence_date: Date.current,
      status: "active", occurrence_count: 1
    )
    entry = create_transaction(merchant: @source)
    merger = Merchant::Merger.new(family: @family, target_merchant: @target, source_merchants: [ @source ])

    assert_raises(Merchant::RecurringSeriesConflictError) { merger.merge! }

    assert_equal 0, merger.merged_count
    assert Merchant.exists?(@source.id)
    assert_equal @source.id, source_series.reload.merchant_id
    assert_equal @source.id, entry.reload.entryable.merchant_id
  end

  test "merge! points merchant ids inside split rule rows at the target" do
    rule = @family.rules.build(resource_type: "transaction")
    rule.conditions.build(condition_type: "transaction_name", operator: "like", value: "bundle")
    rule.actions.build(action_type: "split_transaction", value: {
      splits: [
        { name: "A", type: "percentage", share: "70", merchant_id: @source.id },
        { name: "B", type: "percentage", share: "30", merchant_id: merchants(:one).id }
      ]
    }.to_json)
    rule.save!

    Merchant::Merger.new(family: @family, target_merchant: @target, source_merchants: [ @source ]).merge!

    splits = JSON.parse(rule.actions.first.reload.value)["splits"]
    assert_equal [ @target.id, merchants(:one).id ], splits.map { |split| split["merchant_id"] }
  end

  test "merge! into a provider merchant is refused while a rule splits to a source" do
    provider_target = ProviderMerchant.create!(name: "Synced Target", source: "plaid")
    create_transaction(merchant: provider_target)
    rule = @family.rules.build(resource_type: "transaction")
    rule.conditions.build(condition_type: "transaction_name", operator: "like", value: "bundle")
    rule.actions.build(action_type: "split_transaction", value: {
      splits: [
        { name: "A", type: "percentage", share: "50", merchant_id: @source.id },
        { name: "B", type: "percentage", share: "50" }
      ]
    }.to_json)
    rule.save!
    entry = create_transaction(merchant: @source)

    merger = Merchant::Merger.new(family: @family, target_merchant: provider_target, source_merchants: [ @source ])
    assert_raises(Merchant::SplitRuleConflictError) { merger.merge! }

    assert Merchant.exists?(@source.id)
    assert_equal @source.id, entry.reload.entryable.merchant_id
  end

  test "merge! into a provider merchant works when no rule splits to a source" do
    provider_target = ProviderMerchant.create!(name: "Synced Target", source: "plaid")
    create_transaction(merchant: provider_target)

    assert Merchant::Merger.new(family: @family, target_merchant: provider_target, source_merchants: [ @source ]).merge!
    assert_not Merchant.exists?(@source.id)
  end

  test "merge! re-raises unique violations that aren't recurring series collisions" do
    Entry.stubs(:mark_user_modified_for_transactions!).raises(ActiveRecord::RecordNotUnique, "duplicate key value violates unique constraint \"other_index\"")
    create_transaction(merchant: @source)

    assert_raises(ActiveRecord::RecordNotUnique) do
      Merchant::Merger.new(family: @family, target_merchant: @target, source_merchants: [ @source ]).merge!
    end
    assert Merchant.exists?(@source.id)
  end

  test "merge! skips a split rule deleted while the merge runs" do
    rule = @family.rules.build(resource_type: "transaction")
    rule.conditions.build(condition_type: "transaction_name", operator: "like", value: "bundle")
    rule.actions.build(action_type: "split_transaction", value: {
      splits: [ { name: "A", type: "percentage", share: "50", merchant_id: @source.id }, { name: "B", type: "percentage", share: "50" } ]
    }.to_json)
    rule.save!
    Rule::Action.any_instance.stubs(:with_lock).raises(ActiveRecord::RecordNotFound)

    assert Merchant::Merger.new(family: @family, target_merchant: @target, source_merchants: [ @source ]).merge!
    assert_not Merchant.exists?(@source.id)
  end

  test "merge! leaves split rules that don't mention a source untouched" do
    rule = @family.rules.build(resource_type: "transaction")
    rule.conditions.build(condition_type: "transaction_name", operator: "like", value: "bundle")
    rule.actions.build(action_type: "split_transaction", value: {
      splits: [
        { name: "A", type: "percentage", share: "50", merchant_id: merchants(:one).id },
        { name: "B", type: "percentage", share: "50" }
      ]
    }.to_json)
    rule.save!
    value = rule.actions.first.value

    Merchant::Merger.new(family: @family, target_merchant: @target, source_merchants: [ @source ]).merge!

    assert_equal value, rule.actions.first.reload.value
  end

  test "merge! expires caches keyed on the family's entries" do
    entry = create_transaction(merchant: @source)
    entry.update_columns(updated_at: 1.day.ago)
    version = Family.find(@family.id).entries_cache_version

    Merchant::Merger.new(family: @family, target_merchant: @target, source_merchants: [ @source ]).merge!

    assert_operator entry.reload.updated_at, :>, 1.minute.ago
    assert_not_equal version, Family.find(@family.id).entries_cache_version
  end

  test "merge! points the family's rules at the target merchant" do
    rule = @family.rules.build(resource_type: "transaction")
    rule.conditions.build(condition_type: "transaction_merchant", operator: "=", value: @source.id)
    rule.actions.build(action_type: "set_transaction_merchant", value: @source.id)
    rule.save!

    Merchant::Merger.new(family: @family, target_merchant: @target, source_merchants: [ @source ]).merge!

    rule.reload
    assert_equal @target.id, rule.conditions.first.value
    assert_equal @target.id, rule.actions.first.value
  end

  test "merge! re-takes the notification baseline of an email rule matching the source merchant" do
    target_entry = create_transaction(merchant: @target)
    rule = @family.rules.build(resource_type: "transaction", active: true)
    rule.conditions.build(condition_type: "transaction_merchant", operator: "=", value: @source.id)
    rule.actions.build(action_type: "send_email_notification")
    rule.save!
    assert_not_includes NotificationDelivery.where(rule: rule).pluck(:transaction_id), target_entry.entryable_id

    Merchant::Merger.new(family: @family, target_merchant: @target, source_merchants: [ @source ]).merge!

    assert_includes NotificationDelivery.where(rule: rule).pluck(:transaction_id), target_entry.entryable_id,
      "the target merchant's past transactions must not be emailed as new matches"
  end

  test "merge! does not touch entries of unrelated merchants" do
    other = create_transaction(merchant: @target)
    assert_not other.user_modified?

    Merchant::Merger.new(family: @family, target_merchant: @target, source_merchants: [ @source ]).merge!

    other.reload
    assert_not other.user_modified?, "transactions already on the target are untouched"
  end
end
