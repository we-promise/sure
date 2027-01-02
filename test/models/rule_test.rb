require "test_helper"

class RuleTest < ActiveSupport::TestCase
  include EntriesTestHelper, ActiveJob::TestHelper

  setup do
    @family = families(:empty)
    @account = @family.accounts.create!(name: "Rule test", balance: 1000, currency: "USD", accountable: Depository.new)
    @whole_foods_merchant = @family.merchants.create!(name: "Whole Foods", type: "FamilyMerchant")
    @groceries_category = @family.categories.create!(name: "Groceries")
  end

  test "rejects setting and appending the notes in the same rule" do
    rule = @family.rules.build(resource_type: "transaction")
    rule.actions.build(action_type: "append_transaction_notes", value: "Check receipt")
    rule.actions.build(action_type: "set_transaction_notes", value: "Reimbursable")

    assert_not rule.valid?
    assert rule.errors.of_kind?(:base, :conflicting_note_actions)

    rule.actions.last.mark_for_destruction
    assert rule.valid?
  end

  test "displayed_action skips an unsaved action and option lists reset on reload" do
    rule = @family.rules.create!(resource_type: "transaction",
      actions: [ Rule::Action.new(action_type: "set_transaction_category", value: @groceries_category.id) ])
    saved = rule.actions.first
    rule.actions.build(action_type: "exclude_transaction")

    assert_equal saved, rule.displayed_action

    assert_equal "Groceries", saved.value_display
    @groceries_category.update!(name: "Food")
    rule.reload

    assert_equal "Food", rule.actions.first.value_display
  end

  test "rejects a null byte in the rule name" do
    rule = @family.rules.build(name: "bad\0name", resource_type: "transaction")
    rule.actions.build(action_type: "exclude_transaction")

    assert_not rule.valid?
    assert rule.errors.of_kind?(:name, :invalid)

    rule.name = " \0 "
    assert_not rule.valid?
    assert rule.errors.of_kind?(:name, :invalid)

    rule.name = "\0"
    assert_not rule.valid?
    assert rule.errors.of_kind?(:name, :invalid)
  end

  test "rejects invalid text encoding in rule fields" do
    invalid_text = "bad\xFF".dup.force_encoding("UTF-8")
    rule = @family.rules.build(name: invalid_text, resource_type: "transaction")
    rule.actions.build(action_type: "exclude_transaction")

    assert_not rule.valid?
    assert rule.errors.of_kind?(:name, :invalid)

    rule.name = "Valid name"
    rule.resource_type = invalid_text
    assert_not rule.valid?
    assert rule.errors.of_kind?(:resource_type, :invalid)
  end

  test "rejects null bytes and invalid encoding in condition and action metadata" do
    invalid_text = "bad\xFF".dup.force_encoding("UTF-8")
    rule = @family.rules.build(resource_type: "transaction")
    condition = rule.conditions.build(condition_type: "transaction_name", operator: "like\0", value: "coffee")
    action = rule.actions.build(action_type: "exclude_transaction\0")

    assert_not rule.valid?
    assert condition.errors.of_kind?(:operator, :invalid)
    assert action.errors.of_kind?(:action_type, :invalid)

    condition.operator = "like"
    condition.value = invalid_text
    action.action_type = "set_transaction_name"
    action.value = invalid_text

    assert_not rule.valid?
    assert condition.errors.of_kind?(:value, :invalid)
    assert action.errors.of_kind?(:value, :invalid)

    condition.condition_type = invalid_text
    assert_not rule.valid?
    assert condition.errors.of_kind?(:condition_type, :invalid)
  end

  test "rejects invalid encoding in a multi-value action" do
    invalid_text = "bad\xFF".dup.force_encoding("UTF-8")
    rule = @family.rules.build(resource_type: "transaction")
    action = rule.actions.build(action_type: "set_transaction_tags", value: [ invalid_text ])

    assert_not rule.valid?
    assert action.errors.of_kind?(:value, :invalid)
  end

  test "rejects a null byte in a nested condition value" do
    rule = @family.rules.build(resource_type: "transaction")
    compound = rule.conditions.build(condition_type: "compound", operator: "and")
    condition = compound.sub_conditions.build(condition_type: "transaction_name", operator: "like", value: "bad\0value")
    rule.actions.build(action_type: "exclude_transaction")

    assert_not rule.valid?
    assert condition.errors.of_kind?(:value, :invalid)
  end

  test "rejects a null byte in an action value" do
    rule = @family.rules.build(resource_type: "transaction")
    action = rule.actions.build(action_type: "set_transaction_name", value: "bad\0value")

    assert_not rule.valid?
    assert action.errors.of_kind?(:value, :invalid)
  end

  test "allows other whitespace and Unicode in rule text" do
    rule = @family.rules.build(name: "咖啡\n提醒", resource_type: "transaction")
    rule.conditions.build(condition_type: "transaction_name", operator: "like", value: "café\tshop")
    rule.actions.build(action_type: "set_transaction_name", value: "Tea\nshop")

    assert rule.valid?
  end

  test "create_from_grouping still creates a rule identical to an existing one" do
    assert_difference "Rule.count", 2 do
      2.times { assert Rule.create_from_grouping(@family, "Whole Foods", @groceries_category) }
    end
  end

  test "create_from_grouping returns nil for a null byte" do
    assert_no_difference "Rule.count" do
      assert_nil Rule.create_from_grouping(@family, "bad\0name", @groceries_category)
    end
  end

  test "rejects an unknown action type" do
    rule = @family.rules.build(resource_type: "transaction")
    action = rule.actions.build(action_type: "garbage")

    assert_not rule.valid?
    assert action.errors.of_kind?(:action_type, :inclusion)
  end

  test "accepts every action executor as an action type" do
    keys = Dir[Rails.root.join("app/models/rule/action_executor/*.rb")].map { |path| File.basename(path, ".rb") }
    assert_includes keys, "auto_categorize"

    keys.each do |key|
      rule = @family.rules.build(resource_type: "transaction")
      action = rule.actions.build(action_type: key)

      # A split action is only valid with a split configuration in `value`;
      # its action_type is still accepted.
      if key == "split_transaction"
        rule.valid?
      else
        assert rule.valid?, "#{key}: #{rule.errors.full_messages.to_sentence}"
      end
      assert_empty action.errors[:action_type], key
    end
  end

  test "rejects an unknown resource type without raising or flagging its actions" do
    rule = @family.rules.build(resource_type: "account")
    action = rule.actions.build(action_type: "exclude_transaction")

    assert_nothing_raised { assert_not rule.valid? }
    assert rule.errors.of_kind?(:resource_type, :inclusion)
    assert_empty action.errors[:action_type]

    rule.resource_type = "transaction"
    assert rule.valid?
  end

  test "keeps reporting a null byte in a type as invalid text" do
    rule = @family.rules.build(resource_type: "transaction\0")
    action = rule.actions.build(action_type: "exclude_transaction\0")

    assert_not rule.valid?
    assert rule.errors.of_kind?(:resource_type, :invalid)
    assert action.errors.of_kind?(:action_type, :invalid)
    assert_not rule.errors.of_kind?(:resource_type, :inclusion)
    assert_not action.errors.of_kind?(:action_type, :inclusion)
  end

  test "an untouched saved action with an unknown type does not block an unrelated edit" do
    rule = @family.rules.create!(resource_type: "transaction", actions_attributes: [ { action_type: "exclude_transaction" } ])
    rule.actions.first.update_column(:action_type, "retired_action")

    rule = Rule.find(rule.id)
    assert rule.update(name: "Renamed"), rule.errors.full_messages.to_sentence
    assert_equal "Renamed", rule.reload.name
  end

  test "basic rule" do
    transaction_entry = create_transaction(date: Date.current, account: @account, merchant: @whole_foods_merchant)

    rule = Rule.create!(
      family: @family,
      resource_type: "transaction",
      effective_date: 1.day.ago.to_date,
      conditions: [ Rule::Condition.new(condition_type: "transaction_merchant", operator: "=", value: @whole_foods_merchant.id) ],
      actions: [ Rule::Action.new(action_type: "set_transaction_category", value: @groceries_category.id) ]
    )

    rule.apply

    transaction_entry.reload

    assert_equal @groceries_category, transaction_entry.transaction.category
  end

  test "apply with an AI action counts only the other actions' changes as modified" do
    use_ai_routes
    Family.any_instance.stubs(:auto_categorize_transactions_later).returns(true)
    tag = @family.tags.create!(name: "Groceries tag")
    create_transaction(date: Date.current, account: @account, name: "Whole Foods 1").transaction.tags << tag
    create_transaction(date: Date.current, account: @account, name: "Whole Foods 2")
    rule = Rule.create!(
      family: @family,
      resource_type: "transaction",
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Whole Foods") ],
      actions: [
        Rule::Action.new(action_type: "set_transaction_tags", value: [ tag.id ]),
        Rule::Action.new(action_type: "auto_categorize")
      ]
    )

    result = rule.apply

    assert_equal({ modified_count: 1, async: true }, result)
  end

  test "a transaction changed by several actions counts once" do
    transaction_entry = create_transaction(date: Date.current, account: @account, name: "Whole Foods")
    second_entry = create_transaction(date: Date.current, account: @account, name: "Whole Foods")
    tag = @family.tags.create!(name: "Rule tag")

    rule = Rule.create!(
      family: @family,
      resource_type: "transaction",
      effective_date: 1.day.ago.to_date,
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Whole Foods") ],
      actions: [
        Rule::Action.new(action_type: "set_transaction_category", value: @groceries_category.id),
        Rule::Action.new(action_type: "set_transaction_tags", value: [ tag.id ])
      ]
    )

    assert_equal 2, rule.apply

    [ transaction_entry, second_entry ].each do |entry|
      entry.reload
      assert_equal @groceries_category, entry.transaction.category
      assert_equal [ tag.id ], entry.transaction.tag_ids
    end
  end

  test "counts changes an action reports beyond the transaction ids it tracked" do
    transaction = create_transaction(account: @account, name: "Whole Foods").transaction
    rule = @family.rules.create!(
      resource_type: "transaction",
      actions: [ Rule::Action.new(action_type: "set_transaction_category", value: @groceries_category.id) ]
    )

    executor = Class.new(Rule::ActionExecutor) do
      def claimed_attributes
        []
      end

      # Tracks one transaction but reports two changes, like an executor that
      # also changes something outside count_modified_resources.
      def execute(scope, **)
        yield scope.first.id
        2
      end
    end.new(rule)

    scope = rule.scope_for_transaction_ids([ transaction.id ])

    registry = mock
    registry.stubs(:get_executor!).returns(executor)
    rule.stubs(:registry).returns(registry)

    assert_equal 2, rule.apply(scope: scope)
  end

  test "split_transaction rule end to end" do
    transaction_entry = create_transaction(
      date: Date.current,
      amount: 100,
      account: @account,
      name: "Netflix+Hulu Bundle"
    )

    hulu_category = @family.categories.create!(name: "Streaming")

    rule = Rule.create!(
      family: @family,
      resource_type: "transaction",
      effective_date: 1.day.ago.to_date,
      conditions: [
        Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Netflix+Hulu Bundle"),
        Rule::Condition.new(condition_type: "transaction_amount", operator: "=", value: 100)
      ],
      actions: [
        Rule::Action.new(
          action_type: "split_transaction",
          value: {
            splits: [
              { type: "fixed", name: "Netflix", share: "70", category_id: @groceries_category.id },
              { type: "fixed", name: "Hulu", share: "30", category_id: hulu_category.id }
            ]
          }.to_json
        )
      ]
    )

    rule.apply

    transaction_entry.reload
    assert transaction_entry.split_parent?
    assert_equal [ 30, 70 ], transaction_entry.child_entries.order(:amount).pluck(:amount).map(&:to_i)
  end

  test "a split rule cannot have other actions" do
    split = { splits: [ { type: "percentage", name: "A", share: "50" }, { type: "percentage", name: "B", share: "50" } ] }

    rule = @family.rules.build(
      resource_type: "transaction",
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Bundle") ],
      actions: [
        Rule::Action.new(action_type: "split_transaction", value: split.to_json),
        Rule::Action.new(action_type: "set_transaction_category", value: @groceries_category.id)
      ]
    )

    assert_not rule.valid?
    assert_includes rule.errors[:base], I18n.t("activerecord.errors.models.rule.split_not_alone")
  end

  test "compound rule" do
    transaction_entry1 = create_transaction(date: Date.current, amount: 50, account: @account, merchant: @whole_foods_merchant)
    transaction_entry2 = create_transaction(date: Date.current, amount: 100, account: @account, merchant: @whole_foods_merchant)

    # Assign "Groceries" to transactions with a merchant of "Whole Foods" and an amount greater than $60
    rule = Rule.create!(
      family: @family,
      resource_type: "transaction",
      effective_date: 1.day.ago.to_date,
      conditions: [
        Rule::Condition.new(condition_type: "compound", operator: "and", sub_conditions: [
          Rule::Condition.new(condition_type: "transaction_merchant", operator: "=", value: @whole_foods_merchant.id),
          Rule::Condition.new(condition_type: "transaction_amount", operator: ">", value: 60)
        ])
      ],
      actions: [ Rule::Action.new(action_type: "set_transaction_category", value: @groceries_category.id) ]
    )

    rule.apply

    transaction_entry1.reload
    transaction_entry2.reload

    assert_nil transaction_entry1.transaction.category
    assert_equal @groceries_category, transaction_entry2.transaction.category
  end

  test "exclude transaction rule" do
    transaction_entry = create_transaction(date: Date.current, account: @account, merchant: @whole_foods_merchant)

    assert_not transaction_entry.excluded, "Transaction should not be excluded initially"

    rule = Rule.create!(
      family: @family,
      resource_type: "transaction",
      effective_date: 1.day.ago.to_date,
      conditions: [ Rule::Condition.new(condition_type: "transaction_merchant", operator: "=", value: @whole_foods_merchant.id) ],
      actions: [ Rule::Action.new(action_type: "exclude_transaction") ]
    )

    rule.apply

    transaction_entry.reload

    assert transaction_entry.excluded, "Transaction should be excluded after rule applies"
  end

  test "exclude transaction rule respects attribute locks" do
    transaction_entry = create_transaction(date: Date.current, account: @account, merchant: @whole_foods_merchant)
    transaction_entry.lock_attr!(:excluded)

    rule = Rule.create!(
      family: @family,
      resource_type: "transaction",
      effective_date: 1.day.ago.to_date,
      conditions: [ Rule::Condition.new(condition_type: "transaction_merchant", operator: "=", value: @whole_foods_merchant.id) ],
      actions: [ Rule::Action.new(action_type: "exclude_transaction") ]
    )

    rule.apply

    transaction_entry.reload

    assert_not transaction_entry.excluded, "Transaction should not be excluded when attribute is locked"
  end

  test "transaction name rules normalize whitespace in comparisons" do
    transaction_entry = create_transaction(
      date: Date.current,
      account: @account,
      name: "Company  -   Mobile",
      amount: 80
    )

    rule = Rule.create!(
      family: @family,
      resource_type: "transaction",
      effective_date: 1.day.ago.to_date,
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Company - Mobile") ],
      actions: [ Rule::Action.new(action_type: "set_transaction_category", value: @groceries_category.id) ]
    )

    assert_equal 1, rule.affected_resource_count

    rule.apply
    transaction_entry.reload

    assert_equal @groceries_category, transaction_entry.transaction.category
  end

  # Artificial limitation put in place to prevent users from creating overly complex rules
  # Rules should be shallow and wide
  test "no nested compound conditions" do
    rule = Rule.new(
      family: @family,
      resource_type: "transaction",
      actions: [ Rule::Action.new(action_type: "set_transaction_category", value: @groceries_category.id) ],
      conditions: [
        Rule::Condition.new(condition_type: "compound", operator: "and", sub_conditions: [
          Rule::Condition.new(condition_type: "compound", operator: "and", sub_conditions: [
            Rule::Condition.new(condition_type: "transaction_name", operator: "=", value: "Starbucks")
          ])
        ])
      ]
    )

    assert_not rule.valid?
    assert_equal [ "Compound conditions cannot be nested" ], rule.errors.full_messages
  end

  test "displayed_condition falls back to next valid condition when first compound condition is empty" do
    rule = Rule.new(
      family: @family,
      resource_type: "transaction",
      actions: [ Rule::Action.new(action_type: "exclude_transaction") ],
      conditions: [
        Rule::Condition.new(condition_type: "compound", operator: "and"),
        Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "starbucks")
      ]
    )

    displayed_condition = rule.displayed_condition

    assert_not_nil displayed_condition
    assert_equal "transaction_name", displayed_condition.condition_type
    assert_equal "like", displayed_condition.operator
    assert_equal "starbucks", displayed_condition.value
  end

  test "additional_displayable_conditions_count ignores empty compound conditions" do
    rule = Rule.new(
      family: @family,
      resource_type: "transaction",
      actions: [ Rule::Action.new(action_type: "exclude_transaction") ],
      conditions: [
        Rule::Condition.new(condition_type: "compound", operator: "and"),
        Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "first"),
        Rule::Condition.new(condition_type: "transaction_amount", operator: ">", value: 100)
      ]
    )

    assert_equal 1, rule.additional_displayable_conditions_count
  end

  test "rule matching on transaction details" do
    # Create PayPal transaction with underlying merchant in details
    paypal_entry = create_transaction(
      date: Date.current,
      account: @account,
      name: "PayPal",
      amount: 50
    )
    paypal_entry.transaction.update!(
      extra: {
        "simplefin" => {
          "payee" => "Whole Foods via PayPal",
          "description" => "Grocery shopping"
        }
      }
    )

    # Create another PayPal transaction with different underlying merchant
    paypal_entry2 = create_transaction(
      date: Date.current,
      account: @account,
      name: "PayPal",
      amount: 100
    )
    paypal_entry2.transaction.update!(
      extra: {
        "simplefin" => {
          "payee" => "Amazon via PayPal"
        }
      }
    )

    # Rule to categorize PayPal transactions containing "Whole Foods" in details
    rule = Rule.create!(
      family: @family,
      resource_type: "transaction",
      effective_date: 1.day.ago.to_date,
      conditions: [ Rule::Condition.new(condition_type: "transaction_details", operator: "like", value: "Whole Foods") ],
      actions: [ Rule::Action.new(action_type: "set_transaction_category", value: @groceries_category.id) ]
    )

    rule.apply

    paypal_entry.reload
    paypal_entry2.reload

    assert_equal @groceries_category, paypal_entry.transaction.category, "PayPal transaction with 'Whole Foods' in details should be categorized"
    assert_nil paypal_entry2.transaction.category, "PayPal transaction without 'Whole Foods' in details should not be categorized"
  end

  test "rule matching on transaction notes" do
    # Create transaction with notes
    transaction_entry = create_transaction(
      date: Date.current,
      account: @account,
      name: "Expense",
      amount: 50
    )
    transaction_entry.update!(notes: "Business lunch with client")

    # Create another transaction without relevant notes
    transaction_entry2 = create_transaction(
      date: Date.current,
      account: @account,
      name: "Expense",
      amount: 100
    )
    transaction_entry2.update!(notes: "Personal expense")

    # Rule to categorize transactions with "business" in notes
    business_category = @family.categories.create!(name: "Business")
    rule = Rule.create!(
      family: @family,
      resource_type: "transaction",
      effective_date: 1.day.ago.to_date,
      conditions: [ Rule::Condition.new(condition_type: "transaction_notes", operator: "like", value: "business") ],
      actions: [ Rule::Action.new(action_type: "set_transaction_category", value: business_category.id) ]
    )

    rule.apply

    transaction_entry.reload
    transaction_entry2.reload

    assert_equal business_category, transaction_entry.transaction.category, "Transaction with 'business' in notes should be categorized"
    assert_nil transaction_entry2.transaction.category, "Transaction without 'business' in notes should not be categorized"
  end

  test "total_affected_resource_count deduplicates overlapping rules" do
    # Create transactions
    transaction_entry1 = create_transaction(date: Date.current, account: @account, name: "Whole Foods", amount: 50)
    transaction_entry2 = create_transaction(date: Date.current, account: @account, name: "Whole Foods", amount: 100)
    transaction_entry3 = create_transaction(date: Date.current, account: @account, name: "Target", amount: 75)

    # Rule 1: Match transactions with name "Whole Foods" (matches txn 1 and 2)
    rule1 = Rule.create!(
      family: @family,
      resource_type: "transaction",
      effective_date: 1.day.ago.to_date,
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Whole Foods") ],
      actions: [ Rule::Action.new(action_type: "set_transaction_category", value: @groceries_category.id) ]
    )

    # Rule 2: Match transactions with amount > 60 (matches txn 2 and 3)
    rule2 = Rule.create!(
      family: @family,
      resource_type: "transaction",
      effective_date: 1.day.ago.to_date,
      conditions: [ Rule::Condition.new(condition_type: "transaction_amount", operator: ">", value: 60) ],
      actions: [ Rule::Action.new(action_type: "set_transaction_category", value: @groceries_category.id) ]
    )

    # Rule 1 affects 2 transactions, Rule 2 affects 2 transactions
    # But transaction_entry2 is matched by both, so total unique should be 3
    assert_equal 2, rule1.affected_resource_count
    assert_equal 2, rule2.affected_resource_count
    assert_equal 3, Rule.total_affected_resource_count([ rule1, rule2 ])
  end

  test "total_affected_resource_count returns zero for empty rules" do
    assert_equal 0, Rule.total_affected_resource_count([])
  end

  test "rule matching on transaction account" do
    # Create a second account
    other_account = @family.accounts.create!(
      name: "Other account",
      balance: 500,
      currency: "USD",
      accountable: Depository.new
    )

    # Transaction on the target account
    transaction_entry1 = create_transaction(
      date: Date.current,
      account: @account,
      amount: 50
    )

    # Transaction on another account
    transaction_entry2 = create_transaction(
      date: Date.current,
      account: other_account,
      amount: 75
    )

    rule = Rule.create!(
      family: @family,
      resource_type: "transaction",
      effective_date: 1.day.ago.to_date,
      conditions: [
        Rule::Condition.new(
          condition_type: "transaction_account",
          operator: "=",
          value: @account.id
        )
      ],
      actions: [
        Rule::Action.new(
          action_type: "set_transaction_category",
          value: @groceries_category.id
        )
      ]
    )

    rule.apply

    transaction_entry1.reload
    transaction_entry2.reload

    assert_equal @groceries_category, transaction_entry1.transaction.category,
      "Transaction on selected account should be categorized"

    assert_nil transaction_entry2.transaction.category,
      "Transaction on other account should not be categorized"
  end

  test "new rules are added at the end of the run order" do
    first = create_exclude_rule
    second = create_exclude_rule

    assert_equal first.position + 1, second.position
    assert_equal [ first, second ], @family.rules.ordered.to_a
  end

  test "new rules come after existing rule groups" do
    first = create_exclude_rule
    group = @family.rule_groups.create!(name: "Later")

    assert_operator group.position, :>, first.position
    assert_operator create_exclude_rule.position, :>, group.position
  end

  test "matching_scope resolves a pattern only within the given transactions" do
    wanted = create_transaction(account: @account, name: "Coffee shop").transaction
    create_transaction(account: @account, name: "Coffee bar")
    rule = @family.rules.create!(
      resource_type: "transaction", active: true,
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "matches_regex", value: "coffee") ],
      actions: [ Rule::Action.new(action_type: "exclude_transaction") ]
    )

    rule.expects(:scope_for_transaction_ids).with([ wanted.id ]).returns(Transaction.where(id: wanted.id))

    assert_equal [ wanted.id ], rule.matching_scope(within_ids: [ wanted.id ]).pluck(:id)
  end

  test "apply_immediately_later enqueues only when the family has active immediate rules" do
    transaction = create_transaction(account: @account, name: "Whole Foods").transaction
    create_category_rule("Nightly")
    create_category_rule("Paused", apply_immediately: true, active: false)

    assert_no_enqueued_jobs(only: ApplyImmediateRulesJob) do
      Rule.apply_immediately_later(@family, transaction.id)
    end

    create_category_rule("Immediate", apply_immediately: true)

    assert_enqueued_with(job: ApplyImmediateRulesJob, args: [ @family, { transaction_ids: [ transaction.id ] } ]) do
      Rule.apply_immediately_later(@family, [ transaction.id, transaction.id, nil ])
    end
    assert_no_enqueued_jobs(only: ApplyImmediateRulesJob) do
      Rule.apply_immediately_later(@family, [])
    end
  end

  test "apply_immediately_later does not raise when the job cannot be enqueued" do
    transaction = create_transaction(account: @account, name: "Whole Foods").transaction
    create_category_rule("Immediate", apply_immediately: true)
    ApplyImmediateRulesJob.stubs(:perform_later).raises(RuntimeError, "queue down")

    assert_nil Rule.apply_immediately_later(@family, transaction.id)
  end

  test "apply_immediately_later logs a job the adapter refuses" do
    transaction = create_transaction(account: @account, name: "Whole Foods").transaction
    create_category_rule("Immediate", apply_immediately: true)
    ApplyImmediateRulesJob.stubs(:perform_later).returns(false)
    Rails.logger.expects(:error).with(regexp_matches(/could not enqueue ApplyImmediateRulesJob/))

    assert_nil Rule.apply_immediately_later(@family, transaction.id)
  end


  test "a member's rule changes only accounts its owner can write, whoever runs it" do
    family = families(:dylan_family)
    writable = create_transaction(account: accounts(:depository), name: "Owned probe one")
    read_only = create_transaction(account: accounts(:credit_card), name: "Owned probe two")
    unshared = create_transaction(account: accounts(:investment), name: "Owned probe three")
    rule = owned_rule(users(:family_member), "Owned probe", [ { action_type: "set_transaction_name", value: "Renamed" } ])

    assert_equal [ writable.entryable_id ], rule.matching_resources.pluck(:id)
    Rule::Runner.new(family, rules: family.rules, execution_type: "scheduled").run

    assert_equal "Renamed", writable.reload.name
    assert_equal "Owned probe two", read_only.reload.name
    assert_equal "Owned probe three", unshared.reload.name
  end

  test "an admin's rule and one without an owner act on the whole family" do
    unshared = create_transaction(account: accounts(:investment), name: "Family probe")

    assert_includes owned_rule(users(:family_admin), "Family probe").matching_resources.pluck(:id), unshared.entryable_id
    assert_includes owned_rule(nil, "Family probe").matching_resources.pluck(:id), unshared.entryable_id
  end

  test "a member's rule that only annotates reaches accounts shared with them read_write" do
    member = users(:family_member)
    accounts(:credit_card).account_shares.find_by!(user: member).update!(permission: "read_write")
    shared = create_transaction(account: accounts(:credit_card), name: "Annotate probe")
    category = { action_type: "set_transaction_category", value: categories(:food_and_drink).id }

    assert_equal [ shared.entryable_id ], owned_rule(member, "Annotate probe", [ category ]).matching_resources.pluck(:id)
    assert_empty owned_rule(member, "Annotate probe", [ category, { action_type: "set_transaction_name", value: "Renamed" } ]).matching_resources
  end

  test "a member's rule that only writes notes reaches accounts shared with them read_write" do
    member = users(:family_member)
    accounts(:credit_card).account_shares.find_by!(user: member).update!(permission: "read_write")
    shared = create_transaction(account: accounts(:credit_card), name: "Notes probe")

    %w[set_transaction_notes append_transaction_notes].each do |action_type|
      notes = { action_type: action_type, value: "Checked" }

      assert_equal [ shared.entryable_id ], owned_rule(member, "Notes probe", [ notes ]).matching_resources.pluck(:id), action_type
      assert_empty owned_rule(member, "Notes probe", [ notes, { action_type: "set_transaction_name", value: "Renamed" } ]).matching_resources, action_type
    end
  end

  test "only its owner or an admin can manage a rule" do
    rule = owned_rule(users(:family_member), "Manage probe")

    assert rule.manageable_by?(users(:family_member))
    assert rule.manageable_by?(users(:family_admin))
    assert_not owned_rule(users(:family_admin), "Manage probe").manageable_by?(users(:family_member))
    assert_not owned_rule(nil, "Manage probe").manageable_by?(users(:family_member))
  end

  test "a rule's owner belongs to its family" do
    rule = families(:dylan_family).rules.build(resource_type: "transaction", user: users(:empty), actions_attributes: [ { action_type: "exclude_transaction" } ])

    assert_not rule.valid?
    assert rule.errors.of_kind?(:user, :invalid)
  end

  test "a member's rules go with them when they are removed or move family" do
    member = users(:family_member)
    removed = owned_rule(member, "Removed probe")
    member.destroy!
    assert_not Rule.exists?(removed.id)

    mover = family_user("mover@example.com", "member")
    moved = owned_rule(mover, "Moved probe")
    mover.transfer_to_family!(Family.create!(name: "Elsewhere"), role: "member")
    assert_not Rule.exists?(moved.id)
  end

  test "an admin's rules stay, acting on the whole family, when the admin is removed or moves family" do
    leaver = family_user("leaving-admin@example.com", "admin")
    removed = owned_rule(leaver, "Admin removed probe")
    leaver.destroy!
    assert_nil removed.reload.user_id

    mover = family_user("moving-admin@example.com", "admin")
    moved = owned_rule(mover, "Admin moved probe")
    mover.transfer_to_family!(Family.create!(name: "Elsewhere"), role: "admin")
    assert_nil moved.reload.user_id
  end

  test "a leaving user's handover leaves a rule another admin reassigned meanwhile" do
    member = users(:family_member)
    [ "admin", "member" ].each do |role|
      leaver = family_user("racing-#{role}@example.com", role)
      rule = owned_rule(leaver, "Reassigned from #{role}")
      stale = Rule.find(rule.id)
      Rule.where(id: rule.id).update_all(user_id: member.id) # reassigned after the handover read it
      rules = mock
      rules.stubs(:find_each).yields(stale)
      leaver.stubs(:rules).returns(rules)

      assert_no_difference -> { SecurityAuditLog.by_event("rule_owner_changed").count } do
        leaver.send(:hand_over_rules)
      end
      assert_equal member, rule.reload.user, "#{role}'s handover"
    end
  end

  test "a change of owner is recorded in the security audit log" do
    rule = owned_rule(users(:family_member), "Audit probe")
    Current.stubs(:true_user).returns(users(:family_admin))

    assert_difference -> { SecurityAuditLog.by_event("rule_owner_changed").count }, 1 do
      rule.update!(user: users(:family_admin))
    end
    log = SecurityAuditLog.by_event("rule_owner_changed").recent.first
    assert_equal users(:family_admin), log.user
    assert_equal({ "rule_id" => rule.id, "from_user_id" => users(:family_member).id, "to_user_id" => users(:family_admin).id }, log.metadata.slice("rule_id", "from_user_id", "to_user_id"))
  end

  test "an admin's removal records each rule left without an owner" do
    leaver = family_user("audited-admin@example.com", "admin")
    owned_rule(leaver, "Audit one")
    owned_rule(leaver, "Audit two")

    assert_difference -> { SecurityAuditLog.by_event("rule_owner_changed").count }, 2 do
      leaver.destroy!
    end
  end

  test "a change of owner re-takes an email rule's baseline" do
    rule = owned_rule(users(:family_member), "Email probe", [ { action_type: "send_email_notification" } ])
    rule.expects(:seed_notification_baseline).once

    rule.update!(user: users(:family_admin))
  end

  test "a member's transfer rule targets only accounts its owner can write" do
    family = families(:dylan_family)
    source = create_transaction(account: accounts(:depository), name: "Transfer probe", amount: 50)
    rule = owned_rule(users(:family_member), "Transfer probe", [ { action_type: "set_as_transfer_or_payment", value: accounts(:depository).id } ])
    executor = rule.actions.first.executor

    assert_not executor.actionable?(accounts(:investment).id)
    assert_not_includes executor.options.map(&:last), accounts(:investment).id
    action = rule.actions.build(action_type: "set_as_transfer_or_payment", value: accounts(:investment).id)
    assert_not action.valid?

    rule.actions.first.update_column(:value, accounts(:investment).id)
    assert_no_difference -> { accounts(:investment).entries.count } do
      Rule::Runner.new(family, rules: [ rule.reload ], execution_type: "manual").run
    end
    assert_not source.entryable.reload.transfer?
  end

  test "a transfer target is named only to someone who can see that account" do
    rule = owned_rule(users(:family_admin), "Hidden target", [ { action_type: "set_as_transfer_or_payment", value: accounts(:investment).id } ])

    Current.stubs(:user).returns(users(:family_member))
    assert_equal I18n.t("rule.actions.set_as_transfer_or_payment.not_accessible"), Rule.find(rule.id).actions.first.value_display

    Current.stubs(:user).returns(users(:family_admin))
    assert_equal accounts(:investment).name, Rule.find(rule.id).actions.first.value_display
  end

  test "rules listed together don't share transfer targets across owners" do
    member_rule = owned_rule(users(:family_member), "List probe", [ { action_type: "set_as_transfer_or_payment", value: accounts(:depository).id } ])
    family_rule = owned_rule(users(:family_admin), "List probe", [ { action_type: "set_as_transfer_or_payment", value: accounts(:investment).id } ])
    rules = Rule.where(id: [ member_rule.id, family_rule.id ]).includes(:user).to_a
    Rule.share_option_lists(rules)

    rules.find { |r| r.id == member_rule.id }.actions.first.options
    assert_includes rules.find { |r| r.id == family_rule.id }.actions.first.options.map(&:last), accounts(:investment).id
  end

  private
    def create_exclude_rule
      @family.rules.create!(resource_type: "transaction", actions: [ Rule::Action.new(action_type: "exclude_transaction") ])
    end

    def create_category_rule(name, apply_immediately: false, active: true)
      @family.rules.create!(
        name: name,
        resource_type: "transaction",
        active: active,
        apply_immediately: apply_immediately,
        conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Whole Foods") ],
        actions: [ Rule::Action.new(action_type: "set_transaction_category", value: @groceries_category.id) ]
      )
    end

    def owned_rule(user, name, actions = [ { action_type: "exclude_transaction" } ])
      families(:dylan_family).rules.create!(
        resource_type: "transaction", active: true, user: user,
        conditions_attributes: [ { condition_type: "transaction_name", operator: "like", value: name } ],
        actions_attributes: actions
      )
    end

    def family_user(email, role)
      families(:dylan_family).users.create!(email: email, password: user_password_test, role: role, first_name: "Some", last_name: "One")
    end
end
