require "test_helper"

class Rule::HealthTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:empty)
    @account = @family.accounts.create!(name: "Health test", balance: 1000, currency: "USD", accountable: Depository.new)
    @groceries = @family.categories.create!(name: "Groceries")
    @dining = @family.categories.create!(name: "Dining")
    @tag = @family.tags.create!(name: "Tag")

    @woolworths = create_transaction(account: @account, name: "Woolworths").transaction
    @metro = create_transaction(account: @account, name: "Woolworths Metro").transaction
    @uber = create_transaction(account: @account, name: "Uber Eats").transaction
    @hardware = create_transaction(account: @account, name: "Hardware store").transaction
  end

  test "rules with the same conditions and actions are duplicates, whatever the case and spacing of a contains condition" do
    first = create_rule(name_condition("like", "woolworths"), category: @groceries)
    second = create_rule(name_condition("like", "  WOOLWORTHS "), category: @groceries)
    create_rule(name_condition("like", "uber"), category: @groceries)

    assert_equal [ [ first, second ] ], health.duplicates
  end

  test "amounts with different decimal scales have the same signature" do
    first = create_rule(amount_condition(">", "10"), category: @groceries)
    second = create_rule(amount_condition(">", "10.0"), category: @groceries)
    third = create_rule(amount_condition(">", "10.00"), category: @dining)

    report = health
    assert_equal [ [ first, second ] ], report.duplicates
    assert_equal [ first, second, third ], report.conflicts.sole.rules
  end

  test "an AND group reads like the same conditions listed flat" do
    flat = create_rule(name_condition("like", "woolworths"), amount_condition, category: @groceries)
    grouped = create_rule(
      Rule::Condition.new(condition_type: "compound", operator: "and", sub_conditions: [ amount_condition, name_condition("like", "woolworths") ]),
      category: @groceries
    )

    assert_equal [ [ flat, grouped ] ], health.duplicates
  end

  test "rules with different effective dates are not duplicates" do
    create_rule(name_condition("like", "woolworths"), category: @groceries)
    create_rule(name_condition("like", "woolworths"), category: @groceries, effective_date: 1.month.ago.to_date)

    assert_empty health.duplicates
  end

  test "an equals condition keeps its case" do
    create_rule(name_condition("=", "Uber"), category: @groceries)
    create_rule(name_condition("=", "uber"), category: @groceries)

    assert_empty health.duplicates
  end

  test "a pattern is compared exactly as written" do
    create_rule(name_condition("matches_regex", "\\d+"), category: @groceries)
    create_rule(name_condition("matches_regex", "\\D+"), category: @groceries)
    create_rule(name_condition("matches_regex", "^Wool  worths"), category: @groceries)
    create_rule(name_condition("matches_regex", "^Wool worths"), category: @groceries)

    assert_empty health.duplicates
  end

  test "a stop rule and a rule that does not stop are not duplicates" do
    create_rule(name_condition("like", "woolworths"), category: @groceries, stop_processing: true)
    create_rule(name_condition("like", "woolworths"), category: @groceries)

    assert_empty health.duplicates
  end

  test "rules that exclude before and after classification are not duplicates" do
    types = %w[exclude_transaction bayes_categorize]
    [ types, types.reverse ].each do |order|
      @family.rules.create!(resource_type: "transaction", conditions: [ name_condition("like", "metro") ],
        actions: order.map { |type| Rule::Action.new(action_type: type) })
    end

    assert_empty health.duplicates
  end

  test "an additional detail condition keeps its key's case and folds only a contains value" do
    upper = create_rule(detail_condition("like", "MCC=ABC"), category: @groceries)
    lower = create_rule(detail_condition("like", "MCC=abc"), category: @dining)
    create_rule(detail_condition("like", "mcc=abc"), category: @groceries)

    assert_equal [ [ upper, lower ] ], health.conflicts.map(&:rules)
  end

  test "an additional detail value keeps its inner spacing" do
    double = create_rule(detail_condition("=", "reference=A  B"), category: @groceries)
    create_rule(detail_condition("=", " reference = A B "), category: @dining)
    padded = create_rule(detail_condition("=", "reference = A  B "), category: @dining)

    report = health
    assert_equal [ [ double, padded ] ], report.conflicts.map(&:rules)
    assert_empty report.duplicates
  end

  test "a transaction details value is compared as typed, apart from the case of a contains value" do
    create_rule(details_condition("like", "Ref  A"), category: @groceries)
    create_rule(details_condition("like", "Ref A "), category: @dining)
    folded = create_rule(details_condition("like", "ref a"), category: @groceries)
    upper = create_rule(details_condition("like", "REF A"), category: @dining)

    assert_equal [ [ folded, upper ] ], health.conflicts.map(&:rules)
  end

  test "rules with the same conditions that set a field to different values conflict, and the higher active one wins" do
    higher = create_rule(name_condition("like", "woolworths"), category: @groceries)
    lower = create_rule(name_condition("like", "Woolworths"), category: @dining)

    conflict = health.conflicts.sole
    assert_equal [ higher, lower ], conflict.rules
    assert_equal :category_id, conflict.attribute
    assert_equal higher, conflict.winner

    higher.update!(active: false)

    assert_equal lower, health.conflicts.sole.winner
  end

  test "equivalent note values are duplicates without a conflict" do
    first = create_rule(name_condition("like", "metro"), notes: "Receipt")
    second = create_rule(name_condition("like", "metro"), notes: " Receipt ")
    third = create_rule(name_condition("like", "uber"), append_notes: "Receipt\nTax")
    fourth = create_rule(name_condition("like", "uber"), append_notes: " Receipt \n\nReceipt\n Tax ")

    report = health
    assert_equal [ [ first, second ], [ third, fourth ] ], report.duplicates
    assert_empty report.conflicts
  end

  test "two rules appending different lines to the same notes both take effect" do
    create_rule(name_condition("like", "metro"), append_notes: "Check receipt")
    create_rule(name_condition("like", "metro"), append_notes: "Reimbursable")

    report = health
    assert_empty report.conflicts
    assert_empty report.shadowed

    Rule::Runner.new(@family, rules: @family.rules, execution_type: "manual").run
    assert_equal "Check receipt\nReimbursable", @metro.reload.entry.notes
  end

  { notes: :append_notes, append_notes: :notes }.each do |first, second|
    test "#{first} wins over a later #{second} action" do
      higher = create_rule(name_condition("like", "metro"), first => "Check receipt")
      lower = create_rule(name_condition("like", "metro"), second => "Reimbursable")

      report = health
      conflict = report.conflicts.sole
      assert_equal [ higher, lower ], conflict.rules
      assert_equal :notes, conflict.attribute
      assert_equal higher, conflict.winner
      entry = report.shadowed.sole
      assert_equal lower, entry.rule
      assert_equal [ higher ], entry.by
      assert_equal [ :notes ], entry.attributes
    end

    test "a condition reading notes can match after #{first} runs" do
      create_rule(name_condition("like", "metro"), first => "Check receipt")
      condition = Rule::Condition.new(condition_type: "transaction_notes", operator: "like", value: "receipt")
      by_notes = create_rule(condition, category: @groceries)

      assert_not_includes health.match_nothing, by_notes

      Rule::Runner.new(@family, rules: @family.rules, execution_type: "manual").run
      assert_equal @groceries, @metro.reload.category
    end
  end

  test "neither conflicting rule wins when a higher rule stops both" do
    stop = create_rule(name_condition("like", "metro"), tags: [ @tag ], stop_processing: true)
    first = create_rule(name_condition("like", "metro"), category: @groceries)
    second = create_rule(name_condition("like", "metro"), category: @dining)

    report = health
    assert_nil report.conflicts.sole.winner
    assert_equal [ first, second ], report.shadowed.map(&:rule)
    report.shadowed.each do |entry|
      assert_equal :stopped, entry.reason
      assert_equal [ stop ], entry.by
    end
  end

  test "a rename after a stop can give the conflicting rules new matches" do
    create_rule(name_condition("like", "taxi"), tags: [ @tag ], stop_processing: true)
    create_rule(name_condition("like", "uber"), name: "Taxi")
    create_rule(name_condition("like", "taxi"), category: @groceries)
    create_rule(name_condition("like", "taxi"), category: @dining)

    conflict = health.conflicts.sole
    assert_empty conflict.blocked_by
    assert_nil conflict.winner
    assert conflict.uncertain

    Rule::Runner.new(@family, rules: @family.rules, execution_type: "manual").run
    assert_equal @groceries, @uber.reload.category
  end

  test "a rename after a shadowed setter can give the next setter new matches" do
    create_rule(name_condition("like", "woolworths"), category: @groceries)
    create_rule(name_condition("like", "metro"), category: @groceries)
    create_rule(name_condition("like", "uber"), name: "Metro")
    create_rule(name_condition("like", "metro"), category: @dining)

    conflict = health.conflicts.sole
    assert_empty conflict.blocked_by
    assert_nil conflict.winner
    assert conflict.uncertain

    Rule::Runner.new(@family, rules: @family.rules, execution_type: "manual").run
    assert_equal @dining, @uber.reload.category
  end

  test "a rule still stops the rules below when its own field has already been claimed" do
    create_rule(name_condition("like", "woolworths"), category: @groceries)
    stop = create_rule(name_condition("like", "metro"), category: @dining, stop_processing: true)
    below = create_rule(name_condition("like", "metro"), tags: [ @tag ])

    entry = health.shadowed.sole
    assert_equal below, entry.rule
    assert_equal :stopped, entry.reason
    assert_equal [ stop ], entry.by
  end

  test "a broader category claim leaves neither conflicting rule as the winner" do
    higher = create_rule(name_condition("like", "woolworths"), category: @groceries)
    create_rule(name_condition("like", "metro"), category: @dining)
    create_rule(name_condition("like", "metro"), category: @groceries)

    conflict = health.conflicts.sole
    assert_nil conflict.winner
    assert_equal [ higher ], conflict.blocked_by
  end

  test "a rule below a stop rule that matches the same transactions is shadowed" do
    stop = create_rule(name_condition("like", "woolworths"), tags: [ @tag ], stop_processing: true)
    below = create_rule(name_condition("like", "metro"), category: @dining)

    entry = health.shadowed.sole
    assert_equal below, entry.rule
    assert_equal :stopped, entry.reason
    assert_equal [ stop ], entry.by

    stop.update!(stop_processing: false)

    assert_empty health.shadowed
  end

  test "a rule whose field a rule above already sets on every match is shadowed" do
    above = create_rule(name_condition("like", "woolworths"), category: @groceries)
    below = create_rule(name_condition("like", "metro"), category: @dining)

    entry = health.shadowed.sole
    assert_equal below, entry.rule
    assert_equal :claimed, entry.reason
    assert_equal [ above ], entry.by
    assert_equal [ :category_id ], entry.attributes
  end

  test "a rule whose field is claimed counts only the matches no rule above stopped" do
    create_rule(name_condition("like", "metro"), tags: [ @tag ], stop_processing: true)
    above = create_rule(name_condition("like", "hardware"), category: @groceries)
    below = create_rule(
      Rule::Condition.new(condition_type: "compound", operator: "or", sub_conditions: [ name_condition("like", "metro"), name_condition("like", "hardware") ]),
      category: @dining
    )

    entry = health.shadowed.sole
    assert_equal [ below, :claimed, [ above ] ], [ entry.rule, entry.reason, entry.by ]
    assert_equal 2, health.match_count(below)
    assert_equal 1, entry.match_count
  end

  test "a rule that only adds tags is not shadowed, since tags claim nothing" do
    create_rule(name_condition("like", "woolworths"), category: @groceries)
    create_rule(name_condition("like", "metro"), tags: [ @tag ])

    assert_empty health.shadowed
  end

  test "a rule that sets a field on some matches a rule above also sets is an overlap" do
    above = create_rule(name_condition("like", "woolworths"), category: @groceries)
    below = create_rule(
      Rule::Condition.new(condition_type: "compound", operator: "or", sub_conditions: [ name_condition("like", "metro"), name_condition("like", "hardware") ]),
      category: @dining
    )

    overlap = health.overlaps.sole
    assert_equal [ below, above ], [ overlap.rule, overlap.other ]
    assert_equal [ 1, 2 ], [ overlap.shared_count, overlap.match_count ]
    assert_equal [ :category_id ], overlap.attributes
    assert_empty health.shadowed
  end

  %w[auto_categorize bayes_categorize].each do |type|
    test "an earlier category claim can block some matches of #{type}" do
      above = create_rule(name_condition("like", "metro"), category: @groceries)
      below = @family.rules.create!(resource_type: "transaction", active: true,
        conditions: [ name_condition("like", "woolworths") ], actions: [ Rule::Action.new(action_type: type) ])

      overlap = health.overlaps.sole
      assert_equal [ below, above ], [ overlap.rule, overlap.other ]
      assert_equal [ 1, 2 ], [ overlap.shared_count, overlap.match_count ]
      assert_equal [ :category_id ], overlap.attributes
    end
  end

  test "rules that set different fields on shared transactions do not overlap" do
    create_rule(name_condition("like", "woolworths"), category: @groceries)
    create_rule(
      Rule::Condition.new(condition_type: "compound", operator: "or", sub_conditions: [ name_condition("like", "metro"), name_condition("like", "hardware") ]),
      tags: [ @tag ]
    )

    assert_empty health.overlaps
  end

  test "appending notes overlaps with replacing them but not another append" do
    first = create_rule(name_condition("like", "metro"), append_notes: "Check receipt")
    second = create_rule(name_condition("like", "woolworths metro"), append_notes: "Reimbursable")
    replacement = create_rule(name_condition("like", "woolworths"), notes: "Groceries")

    assert_equal [ [ replacement, first, [ :notes ] ], [ replacement, second, [ :notes ] ] ],
      health.overlaps.map { |entry| [ entry.rule, entry.other, entry.attributes ] }
  end

  test "rules whose text is the same or contained overlap even without shared transactions" do
    above = create_rule(name_condition("like", "uber"), category: @groceries)
    below = create_rule(name_condition("=", "UBER EATS"), category: @dining)

    overlap = health.overlaps.sole
    assert_equal [ below, above ], [ overlap.rule, overlap.other ]
    assert overlap.same_text
    assert_equal 0, overlap.shared_count
  end

  test "equals conditions whose text differs only in case are not the same text" do
    create_rule(name_condition("=", "Uber"), category: @groceries)
    create_rule(name_condition("=", "uber"), category: @dining)

    assert_empty health.overlaps
  end

  test "equals conditions whose text only contains the other are not the same text" do
    create_rule(name_condition("=", "Uber"), category: @groceries)
    create_rule(name_condition("=", "Uber Eats"), category: @dining)

    assert_empty health.overlaps
  end

  test "equals text that an ends with condition would not match is not the same text" do
    create_rule(name_condition("=", "Uber Eats"), category: @groceries)
    create_rule(name_condition("ends_with", "Uber"), category: @dining)

    assert_empty health.overlaps
  end

  test "equals text is the same text as a starts with condition only when it starts with it" do
    above = create_rule(name_condition("starts_with", "uber"), category: @groceries)
    below = create_rule(name_condition("=", "Uber Eats zz"), category: @dining)
    create_rule(name_condition("=", "Zz Uber"), category: @dining)

    assert_equal [ [ below, above, true ] ], health.overlaps.map { |overlap| [ overlap.rule, overlap.other, overlap.same_text ] }
  end

  test "contains conditions whose text differs in case are still the same text" do
    above = create_rule(name_condition("like", "UBER"), category: @groceries)
    below = create_rule(name_condition("starts_with", "uber eats zz"), category: @dining)

    assert_equal [ [ below, above, true ] ], health.overlaps.map { |overlap| [ overlap.rule, overlap.other, overlap.same_text ] }
  end

  test "merchant conditions compare the merchant, not its name" do
    uber = @family.merchants.create!(name: "Uber")
    uber_eats = @family.merchants.create!(name: "Uber Eats")
    synced_uber = ProviderMerchant.create!(name: "Uber", source: "plaid")
    [ uber, uber_eats, synced_uber ].each do |merchant|
      create_rule(Rule::Condition.new(condition_type: "transaction_merchant", operator: "=", value: merchant.id), category: @groceries)
    end

    assert_empty health.overlaps
  end

  test "contained text with contradicting amount conditions is not an overlap" do
    create_rule(name_condition("like", "uber"), amount_condition(">", "100"), category: @groceries)
    create_rule(name_condition("like", "uber"), amount_condition("<", "10"), category: @dining)

    assert_empty health.overlaps
  end

  test "contained text inside an OR group is still the same text" do
    above = create_rule(name_condition("like", "uber"), category: @groceries)
    below = create_rule(
      Rule::Condition.new(condition_type: "compound", operator: "or", sub_conditions: [ name_condition("like", "uber eats zz"), name_condition("like", "deliveroo") ]),
      category: @dining
    )

    overlap = health.overlaps.sole
    assert_equal [ below, above, true ], [ overlap.rule, overlap.other, overlap.same_text ]
  end

  test "a merchant condition is compared by the merchant's name" do
    merchant = @family.merchants.create!(name: "Uber Eats")
    above = create_rule(Rule::Condition.new(condition_type: "transaction_merchant", operator: "=", value: merchant.id), category: @groceries)
    below = create_rule(name_condition("like", "uber"), category: @dining)

    assert_equal [ [ below, above ] ], health.overlaps.map { |overlap| [ overlap.rule, overlap.other ] }

    merchant.update!(name: "Deliveroo")

    assert_empty health.overlaps
  end

  test "merchant names in the report come from the family's available merchants" do
    merchant = families(:dylan_family).merchants.create!(name: "Test shop")
    create_rule(merchant_condition(merchant), category: @groceries)
    create_rule(name_condition("like", "Test shop"), category: @dining)

    Current.stubs(:user).returns(users(:empty))
    assert_empty health.overlaps
  end

  test "rules that share name text but require different merchants do not overlap" do
    uber = @family.merchants.create!(name: "Uber")
    deliveroo = @family.merchants.create!(name: "Deliveroo")
    above = create_rule(merchant_condition(uber), name_condition("like", "uber"), category: @groceries)
    create_rule(merchant_condition(deliveroo), name_condition("like", "uber"), category: @dining)
    same_merchant = create_rule(merchant_condition(uber), name_condition("like", "uber eats"), category: @dining)

    assert_equal [ [ same_merchant, above, true ] ], health.overlaps.map { |overlap| [ overlap.rule, overlap.other, overlap.same_text ] }
  end

  test "different merchants inside OR groups do not keep text alternatives apart" do
    uber = @family.merchants.create!(name: "Uber")
    deliveroo = @family.merchants.create!(name: "Deliveroo")
    above = create_rule(
      Rule::Condition.new(condition_type: "compound", operator: "or", sub_conditions: [ merchant_condition(uber), name_condition("like", "uber") ]),
      category: @groceries
    )
    below = create_rule(
      Rule::Condition.new(condition_type: "compound", operator: "or", sub_conditions: [ merchant_condition(deliveroo), name_condition("like", "uber eats zz") ]),
      category: @dining
    )

    assert_equal [ [ below, above, true ] ], health.overlaps.map { |overlap| [ overlap.rule, overlap.other, overlap.same_text ] }
  end

  test "required name conditions that cannot all hold are not an overlap" do
    create_rule(name_condition("starts_with", "uber"), name_condition("ends_with", "taxi"), category: @groceries)
    create_rule(name_condition("starts_with", "uber"), name_condition("ends_with", "eats"), category: @dining)

    assert_empty health.overlaps

    @family.rules.destroy_all
    create_rule(name_condition("starts_with", "uber"), name_condition("like", "eats"), category: @groceries)
    create_rule(name_condition("starts_with", "deliveroo"), name_condition("like", "eats"), category: @dining)

    assert_empty health.overlaps

    @family.rules.destroy_all
    create_rule(
      Rule::Condition.new(condition_type: "compound", operator: "and", sub_conditions: [ name_condition("=", "Uber Eats"), name_condition("like", "uber") ]),
      category: @groceries
    )
    create_rule(name_condition("=", "Uber Taxi"), name_condition("like", "uber"), category: @dining)

    assert_empty health.overlaps

    @family.rules.destroy_all
    above = create_rule(name_condition("starts_with", "uber"), name_condition("ends_with", "eats"), category: @groceries)
    below = create_rule(name_condition("starts_with", "uber zz"), name_condition("ends_with", "eats"), category: @dining)

    assert_equal [ [ below, above, true ] ], health.overlaps.map { |overlap| [ overlap.rule, overlap.other, overlap.same_text ] }
  end

  test "an exact name must satisfy every required name condition even when one matches" do
    create_rule(name_condition("=", "Star Market"), category: @groceries)
    grouped = create_rule(
      Rule::Condition.new(condition_type: "compound", operator: "and", sub_conditions: [ name_condition("starts_with", "Metro"), name_condition("like", "Market") ]),
      category: @dining
    )
    create_rule(name_condition("=", "Metro Station"), category: @groceries)
    compatible = create_rule(name_condition("=", "METRO Market"), category: @groceries)

    assert_equal [ [ compatible, grouped ] ], health.overlaps.map { |overlap| [ overlap.rule, overlap.other ] }
  end

  test "at least one alternative in a name group must satisfy the required prefix and suffix" do
    above = create_rule(name_condition("starts_with", "Metro"), name_condition("ends_with", "Market"), category: @groceries)
    alternatives = [ name_condition("=", "Metro Station"), name_condition("=", "Star Market") ]
    below = create_rule(Rule::Condition.new(condition_type: "compound", operator: "or", sub_conditions: alternatives), category: @dining)

    assert_empty health.overlaps

    alternatives.first.update!(value: "Metro Market")
    assert_equal [ [ below, above ] ], health.overlaps.map { |overlap| [ overlap.rule, overlap.other ] }
  end

  test "one name must satisfy all OR groups across both rules" do
    group = ->(prefix, suffix) do
      Rule::Condition.new(condition_type: "compound", operator: "or",
        sub_conditions: [ name_condition("starts_with", prefix), name_condition("ends_with", suffix) ])
    end
    above = create_rule(group.("uber", "eats"), group.("uber", "taxi"), category: @groceries)
    alternative = group.("deliveroo", "eats")
    below = create_rule(alternative, group.("deliveroo", "taxi"), category: @dining)

    assert_empty health.overlaps

    alternative.sub_conditions.detect { |condition| condition.operator == "ends_with" }.update!(value: "TAXI")
    assert_equal [ [ below, above ] ], health.overlaps.map { |overlap| [ overlap.rule, overlap.other ] }
  end

  test "prefixes that cannot both hold are not an overlap" do
    above = create_rule(name_condition("starts_with", "uber"), category: @groceries)
    create_rule(name_condition("starts_with", "eats uber"), category: @dining)
    longer = create_rule(name_condition("starts_with", "uber zz"), category: @dining)

    assert_equal [ [ longer, above, true ] ], health.overlaps.map { |overlap| [ overlap.rule, overlap.other, overlap.same_text ] }

    @family.rules.destroy_all
    above = create_rule(name_condition("ends_with", "eats"), category: @groceries)
    create_rule(name_condition("ends_with", "eats uber"), category: @dining)
    longer = create_rule(name_condition("ends_with", "zz eats"), category: @dining)

    assert_equal [ [ longer, above, true ] ], health.overlaps.map { |overlap| [ overlap.rule, overlap.other, overlap.same_text ] }
  end

  test "a shadowed rule is not named as the other rule of an overlap" do
    above = create_rule(name_condition("like", "woolworths"), category: @groceries)
    shadowed = create_rule(name_condition("like", "metro"), category: @dining)
    below = create_rule(
      Rule::Condition.new(condition_type: "compound", operator: "or", sub_conditions: [ name_condition("like", "metro"), name_condition("like", "hardware") ]),
      category: @dining
    )

    report = health
    assert_equal [ shadowed ], report.shadowed.map(&:rule)
    assert_equal [ [ below, above ] ], report.overlaps.map { |overlap| [ overlap.rule, overlap.other ] }
  end

  test "rules with contained text that set different fields do not overlap" do
    create_rule(name_condition("like", "uber"), category: @groceries)
    create_rule(name_condition("=", "UBER EATS"), tags: [ @tag ])

    assert_empty health.overlaps
  end

  test "a rule whose conditions read a field a rule above changes gets no shadowed or match-nothing verdict" do
    create_transaction(account: @account, name: "Uber ride", amount: 77)
    rename = create_rule(name_condition("like", "uber ride"), name: "Taxi")
    create_rule(name_condition("like", "uber ride"), category: @groceries)
    by_amount = create_rule(amount_condition("=", "77"), category: @dining)
    taxi = create_rule(name_condition("like", "taxi"), category: @groceries)

    report = health
    assert_empty report.shadowed
    assert_empty report.match_nothing

    rename.update!(active: false)

    report = health
    assert_equal [ by_amount ], report.shadowed.map(&:rule)
    assert_equal [ taxi ], report.match_nothing
  end

  test "a rule that may match more after a rename is not reported as shadowed" do
    create_transaction(account: @account, name: "Uber ride", amount: 77)
    rename = create_rule(name_condition("like", "hardware"), name: "Uber ride two")
    create_rule(amount_condition("=", "77"), category: @groceries)
    by_name = create_rule(name_condition("like", "uber ride"), category: @dining)

    assert_empty health.shadowed

    rename.update!(active: false)

    assert_equal [ by_name ], health.shadowed.map(&:rule)
  end

  test "a rule that may match more after a rename passes the doubt to the rules reading what it sets" do
    create_transaction(account: @account, name: "Uber ride", amount: 77)
    rename = create_rule(name_condition("like", "uber ride"), name: "Taxi")
    taxi = create_rule(name_condition("like", "taxi"), category: @groceries)
    by_category = create_rule(select_condition("transaction_category", @groceries.id), tags: [ @tag ])
    by_tag = create_rule(select_condition("transaction_tag", @tag.id), category: @dining)

    assert_empty health.match_nothing

    rename.update!(active: false)

    assert_equal [ taxi, by_category, by_tag ], health.match_nothing
  end

  test "a rule above that matches nothing leaves the verdicts below it standing" do
    create_rule(name_condition("like", "no such shop"), category: @groceries)
    below = create_rule(select_condition("transaction_category", @groceries.id), tags: [ @tag ])

    assert_includes health.match_nothing, below
  end

  test "the verdicts left after a rename agree with a real run" do
    create_transaction(account: @account, name: "Uber ride", amount: 77)
    create_rule(name_condition("like", "uber ride"), name: "Taxi")
    create_rule(name_condition("like", "uber ride"), category: @groceries)
    create_rule(amount_condition("=", "77"), category: @dining)
    create_rule(name_condition("like", "taxi"), tags: [ @tag ])

    report = health
    shadowed = report.shadowed.map(&:rule)
    nothing = report.match_nothing

    runs = Rule::Runner.new(@family, rules: @family.rules.where(active: true), execution_type: "manual").run
    unchanged = runs.select { |run| run.transactions_queued.positive? && run.transactions_modified.zero? }.map(&:rule)
    matched_nothing = runs.select { |run| run.transactions_queued.zero? }.map(&:rule)

    assert_empty shadowed - unchanged
    assert_empty nothing - matched_nothing
  end

  test "a rule below a transfer action that reads the new counterparts is not listed as matching nothing" do
    savings = @family.accounts.create!(name: "Savings", balance: 0, currency: "USD", accountable: Depository.new)
    create_rule(name_condition("like", "hardware"), transfer_to: savings)
    on_savings = create_rule(select_condition("transaction_account", savings.id), category: @dining)

    assert_not_includes health.match_nothing, on_savings

    runs = Rule::Runner.new(@family, rules: @family.rules.where(active: true), execution_type: "manual").run
    assert runs.find { |run| run.rule == on_savings }.transactions_queued.positive?
  end

  test "a transfer rule that matches nothing leaves the verdicts below it standing" do
    savings = @family.accounts.create!(name: "Savings", balance: 0, currency: "USD", accountable: Depository.new)
    create_rule(name_condition("like", "no such shop"), transfer_to: savings)
    on_savings = create_rule(select_condition("transaction_account", savings.id), category: @dining)

    assert_includes health.match_nothing, on_savings
  end

  test "a rule below a split that reads the new children is not listed as matching nothing" do
    create_rule(name_condition("like", "hardware"), split_into: [ "Materials", "Labour" ])
    on_labour = create_rule(name_condition("like", "labour"), category: @dining)

    assert_not_includes health.match_nothing, on_labour

    runs = Rule::Runner.new(@family, rules: @family.rules.where(active: true), execution_type: "manual").run
    assert runs.find { |run| run.rule == on_labour }.transactions_queued.positive?
  end

  test "a split rule that matches nothing leaves the verdicts below it standing" do
    create_rule(name_condition("like", "no such shop"), split_into: [ "Materials", "Labour" ])
    on_labour = create_rule(name_condition("like", "labour"), category: @dining)

    assert_includes health.match_nothing, on_labour
  end

  test "a stopped split leaves later verdicts intact unless the stop itself is uncertain" do
    create_transaction(account: @account, name: "Hardware delivery", amount: 78)
    rename = create_rule(name_condition("like", "hardware"), name: "Supplier", active: false)
    create_rule(name_condition("like", "hardware"), tags: [ @tag ], stop_processing: true)
    create_rule(amount_condition("=", "78"), split_into: [ "Materials", "Labour" ])
    on_half = create_rule(amount_condition("=", "39"), category: @dining)

    assert_includes health.match_nothing, on_half

    rename.update!(active: true)
    assert_not_includes health.match_nothing, on_half
  end

  test "an inactive rule that matches nothing is not listed" do
    create_rule(name_condition("like", "no such shop"), category: @groceries, active: false)
    active = create_rule(name_condition("like", "no such place"), category: @groceries)

    assert_equal [ active ], health.match_nothing
  end

  test "lists the rules that match nothing today" do
    nothing = create_rule(name_condition("like", "no such shop"), category: @groceries)
    create_rule(name_condition("like", "woolworths"), category: @groceries)

    assert_equal [ nothing ], health.match_nothing
  end

  test "a failed match query leaves the conflict winner unknown" do
    first = create_rule(name_condition("like", "metro"), category: @groceries)
    create_rule(name_condition("like", "metro"), category: @dining)
    report = health
    report.rules.first.stubs(:matching_scope).raises(ActiveRecord::StatementInvalid)

    conflict = report.conflicts.sole
    assert_equal [ first ], report.failed
    assert_nil conflict.winner
    assert_empty conflict.blocked_by
    assert conflict.uncertain
  end

  test "a rule whose pattern times out is reported as failed and the rest of the report still returns" do
    timing_out = create_rule(name_condition("matches_regex", "^Wool"), category: @groceries)
    nothing = create_rule(name_condition("like", "no such shop"), category: @groceries)
    Rule::SafeRegex.stubs(:with_timeout).raises(Rule::SafeRegex::TimeoutError)

    report = health
    assert_equal [ timing_out ], report.failed
    assert_equal [ nothing ], report.match_nothing
  end

  test "a rule whose query fails is reported as failed and the rules after it are still checked" do
    broken = create_rule(Rule::Condition.new(condition_type: "transaction_merchant", operator: "=", value: @family.merchants.create!(name: "Shop").id), category: @groceries)
    broken.conditions.first.update_columns(value: "not-a-uuid")
    nothing = create_rule(name_condition("like", "no such shop"), category: @groceries)

    report = health
    assert_equal [ broken ], report.failed
    assert_equal [ nothing ], report.match_nothing
  end

  test "a rule below with the same conditions that sets the same value and does more is an overlap" do
    above = create_rule(name_condition("like", "woolworths"), category: @groceries)
    below = create_rule(name_condition("like", "woolworths"), category: @groceries, tags: [ @tag ])

    report = health
    assert_empty report.duplicates
    assert_empty report.conflicts
    assert_equal [ [ below, above, 2 ] ], report.overlaps.map { |overlap| [ overlap.rule, overlap.other, overlap.shared_count ] }
  end

  test "a rule with an action that cannot be resolved is not reported as shadowed" do
    create_rule(name_condition("like", "woolworths"), category: @groceries)
    broken = create_rule(name_condition("like", "metro"), category: @dining)
    broken.actions.first.update_column(:action_type, "unknown_action")

    assert_empty health.shadowed
  end

  test "the shadowed rules are those a real run leaves unchanged although they match" do
    create_rule(name_condition("like", "woolworths"), category: @groceries)
    create_rule(name_condition("like", "metro"), category: @dining)
    create_rule(name_condition("like", "eats"), category: @dining)
    create_rule(name_condition("like", "uber"), category: @groceries)
    create_rule(name_condition("like", "store"), tags: [ @tag ])
    create_rule(name_condition("like", "o"), category: @dining)

    shadowed = health.shadowed.map(&:rule).to_set
    runs = Rule::Runner.new(@family, rules: @family.rules.where(active: true), execution_type: "manual").run
    unchanged = runs.select { |run| run.transactions_queued.positive? && run.transactions_modified.zero? }.map(&:rule).to_set

    assert_equal 2, shadowed.size
    assert_equal unchanged, shadowed
  end

  test "compares an unsaved rule with compound conditions against the family's active and inactive rules" do
    active = create_rule(name_condition("like", "woolworths"), amount_condition, category: @groceries)
    inactive = create_rule(name_condition("like", "woolworths"), amount_condition, category: @dining, active: false)
    create_rule(name_condition("like", "hardware"), category: @groceries)
    rule = @family.rules.build(resource_type: "transaction")
    rule.conditions.build(condition_type: "compound", operator: "and", sub_conditions: [ amount_condition, name_condition("like", " WOOLWORTHS") ])
    rule.actions.build(action_type: "set_transaction_category", value: @groceries.id)

    similar = health.similar_to(rule)

    assert_equal [ active, inactive ], similar.map(&:rule)
    assert_equal [ true, nil ], similar.map(&:wins)
    assert_equal [ 2, nil ], similar.map(&:shared_count)
  end

  test "the warning distinguishes additive notes from a replacement in either order" do
    earlier = create_rule(name_condition("like", "metro"), append_notes: "Check receipt")
    edited = create_rule(name_condition("like", "metro"), append_notes: "Reimbursable")

    assert_not health.similar_to(edited).sole.wins

    edited.actions.first.update!(action_type: "set_transaction_notes")
    assert health.similar_to(edited.reload).sole.wins

    earlier.actions.first.update!(action_type: "set_transaction_notes")
    edited.actions.first.update!(action_type: "append_transaction_notes")
    assert health.similar_to(edited.reload).sole.wins
  end

  test "a removed action no longer competes for a field" do
    create_rule(name_condition("like", "woolworths"), category: @groceries)
    edited = create_rule(name_condition("like", "woolworths metro"), category: @dining, tags: [ @tag ])
    edited.reload.actions.find { |action| action.action_type == "set_transaction_category" }.mark_for_destruction

    assert_empty health.similar_to(edited)
  end

  test "a rule whose matches cannot be read gets no shared count rather than zero" do
    existing = create_rule(name_condition("like", "woolworths"), category: @groceries)
    rule = @family.rules.build(resource_type: "transaction")
    rule.conditions.build(condition_type: "transaction_name", operator: "like", value: "woolworths metro")
    rule.conditions.build(condition_type: "transaction_merchant", operator: "=", value: "not-a-uuid")
    rule.actions.build(action_type: "set_transaction_category", value: @dining.id)

    similar = health.similar_to(rule).sole

    assert_equal existing, similar.rule
    assert_nil similar.shared_count
    assert_nil similar.wins
  end

  test "a merchant on an unsaved rule is compared only when available to the family" do
    existing = create_rule(name_condition("like", "Test shop"), category: @groceries)
    rule = @family.rules.build(resource_type: "transaction")
    condition = rule.conditions.build(condition_type: "transaction_merchant", operator: "=")
    rule.actions.build(action_type: "set_transaction_category", value: @dining.id)

    Current.stubs(:user).returns(users(:empty))
    condition.value = families(:dylan_family).merchants.create!(name: "Test shop").id
    assert_empty health.similar_to(rule)

    condition.value = @family.merchants.create!(name: "Test shop").id
    assert_equal [ existing ], health.similar_to(rule).map(&:rule)
  end

  test "a condition marked for destruction on an edited rule is left out" do
    existing = create_rule(name_condition("like", "woolworths"), category: @groceries)
    edited = create_rule(name_condition("like", "woolworths"), name_condition("like", "hardware"), category: @groceries)
    edited.reload.conditions.find { |condition| condition.value == "hardware" }.mark_for_destruction

    similar = health.similar_to(edited)

    assert_equal [ existing ], similar.map(&:rule)
    assert_equal [ 2 ], similar.map(&:shared_count)
  end

  test "a name condition marked for destruction no longer contradicts a similar rule" do
    existing = create_rule(name_condition("starts_with", "uber"), category: @groceries)
    edited = create_rule(name_condition("starts_with", "uber eats"), name_condition("starts_with", "taxi"), category: @groceries)
    edited.reload.conditions.find { |condition| condition.value == "taxi" }.mark_for_destruction

    assert_equal [ existing ], health.similar_to(edited).map(&:rule)
  end

  test "a name condition marked for destruction in an AND group no longer contradicts a similar rule" do
    existing = create_rule(name_condition("starts_with", "uber"), category: @groceries)
    edited = create_rule(
      Rule::Condition.new(condition_type: "compound", operator: "and", sub_conditions: [ name_condition("starts_with", "uber eats"), name_condition("starts_with", "taxi") ]),
      category: @groceries
    )
    edited.reload.conditions.to_a.sole.sub_conditions.find { |condition| condition.value == "taxi" }.mark_for_destruction

    assert_equal [ existing ], health.similar_to(edited).map(&:rule)
  end

  test "a kept name condition that contradicts still keeps the rules apart" do
    create_rule(name_condition("starts_with", "uber"), category: @groceries)
    edited = create_rule(name_condition("starts_with", "uber eats"), name_condition("starts_with", "taxi"), category: @groceries)

    assert_empty health.similar_to(edited.reload)
  end

  test "a member's unsaved rule shares only the transactions in accounts it may change" do
    family = families(:dylan_family)
    member = users(:family_member)
    Current.stubs(:user).returns(member)
    create_transaction(account: accounts(:depository), name: "Similar probe")
    create_transaction(account: accounts(:credit_card), name: "Similar probe")
    existing = family.rules.create!(resource_type: "transaction", active: true, user: users(:family_admin),
      conditions_attributes: [ { condition_type: "transaction_name", operator: "like", value: "Similar probe" } ],
      actions_attributes: [ { action_type: "set_transaction_category", value: categories(:food_and_drink).id } ])
    rule = family.rules.build(resource_type: "transaction", user: member)
    rule.conditions.build(condition_type: "transaction_name", operator: "like", value: "Similar probe")
    rule.actions.build(action_type: "set_transaction_category", value: categories(:income).id)

    # The credit card is shared with the member read-only: the rule can't change it.
    assert_equal [ [ existing, 1 ] ], Rule::Health.new(family).similar_to(rule).map { |similar| [ similar.rule, similar.shared_count ] }

    # Shared read_write, a rule that only sets the category may annotate it.
    accounts(:credit_card).account_shares.find_by!(user: member).update!(permission: "read_write")
    assert_equal [ [ existing, 2 ] ], Rule::Health.new(family).similar_to(rule).map { |similar| [ similar.rule, similar.shared_count ] }
  end

  private
    def health
      Rule::Health.new(@family)
    end

    def create_rule(*conditions, category: nil, tags: nil, name: nil, notes: nil, append_notes: nil,
      transfer_to: nil, split_into: nil, active: true, stop_processing: false, effective_date: nil)
      actions = []
      actions << Rule::Action.new(action_type: "set_transaction_name", value: name) if name
      actions << Rule::Action.new(action_type: "set_transaction_notes", value: notes) if notes
      actions << Rule::Action.new(action_type: "append_transaction_notes", value: append_notes) if append_notes
      actions << Rule::Action.new(action_type: "set_transaction_category", value: category.id) if category
      actions << Rule::Action.new(action_type: "set_transaction_tags", value: tags.map(&:id)) if tags
      actions << Rule::Action.new(action_type: "set_as_transfer_or_payment", value: transfer_to.id) if transfer_to
      if split_into
        splits = split_into.map { |split_name| { type: "percentage", name: split_name, share: (100.0 / split_into.size).to_s } }
        actions << Rule::Action.new(action_type: "split_transaction", value: { splits: splits }.to_json)
      end
      @family.rules.create!(resource_type: "transaction", active: active, stop_processing: stop_processing,
        effective_date: effective_date, conditions: conditions, actions: actions)
    end

    def name_condition(operator, value)
      Rule::Condition.new(condition_type: "transaction_name", operator: operator, value: value)
    end

    def select_condition(condition_type, value)
      Rule::Condition.new(condition_type: condition_type, operator: "=", value: value)
    end

    def detail_condition(operator, value)
      Rule::Condition.new(condition_type: "transaction_additional_detail", operator: operator, value: value)
    end

    def merchant_condition(merchant)
      Rule::Condition.new(condition_type: "transaction_merchant", operator: "=", value: merchant.id)
    end

    def details_condition(operator, value)
      Rule::Condition.new(condition_type: "transaction_details", operator: operator, value: value)
    end

    def amount_condition(operator = ">", value = "10")
      Rule::Condition.new(condition_type: "transaction_amount", operator: operator, value: value)
    end
end
