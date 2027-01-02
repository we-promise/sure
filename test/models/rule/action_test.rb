require "test_helper"

class Rule::ActionTest < ActiveSupport::TestCase
  include EntriesTestHelper
  include GoalPledgeTestHelper
  include SqlQueryCapture

  setup do
    @family = families(:dylan_family)
    @transaction_rule = rules(:one)
    @account = @family.accounts.create!(name: "Rule test", balance: 1000, currency: "USD", accountable: Depository.new)

    @grocery_category = @family.categories.create!(name: "Grocery")
    @whole_foods_merchant = @family.merchants.create!(name: "Whole Foods", type: "FamilyMerchant")

    # Some sample transactions to work with
    @txn1 = create_transaction(date: Date.current, account: @account, amount: 100, name: "Rule test transaction1", merchant: @whole_foods_merchant).transaction
    @txn2 = create_transaction(date: Date.current, account: @account, amount: -200, name: "Rule test transaction2").transaction
    @txn3 = create_transaction(date: 1.day.ago.to_date, account: @account, amount: 50, name: "Rule test transaction3").transaction

    @rule_scope = @account.transactions
  end

  test "set_transaction_category" do
    # Does not modify transactions that are locked (user edited them)
    @txn1.lock_attr!(:category_id)

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "set_transaction_category",
      value: @grocery_category.id
    )

    action.apply(@rule_scope)

    assert_nil @txn1.reload.category

    [ @txn2, @txn3 ].each do |transaction|
      assert_equal @grocery_category.id, transaction.reload.category_id
    end
  end

  test "set_transaction_category overrides locked category when ignore_attribute_locks" do
    # Explicit "Re-apply" from the rules UI passes ignore_attribute_locks: true (issue #2051)
    @txn1.lock_attr!(:category_id)

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "set_transaction_category",
      value: @grocery_category.id
    )

    action.apply(@rule_scope, ignore_attribute_locks: true)

    assert_equal @grocery_category.id, @txn1.reload.category_id
  end

  test "exclude_transaction overriding an un-exclude lock is not taken for a user exclusion" do
    @txn1.entry.lock_attr!(:excluded) # the user excluded it, then included it again
    scope = @rule_scope.with_entry.includes(:entry).load
    @rule_scope.stubs(:with_entry).returns(scope)
    Entry.find(@txn1.entry.id).lock_attr!(:name) # saved after the rule loaded the entry

    Rule::Action.new(rule: @transaction_rule, action_type: "exclude_transaction")
      .apply(@rule_scope, ignore_attribute_locks: true)

    entry = @txn1.entry.reload
    assert entry.excluded?
    assert_not entry.user_excluded?
    assert entry.locked?(:name)
  end

  test "exclude_transaction keeps a user exclusion saved after the rule loaded the entry" do
    scope = @rule_scope.with_entry.includes(:entry).load
    @rule_scope.stubs(:with_entry).returns(scope)
    entry = Entry.find(@txn1.entry.id)
    entry.update!(excluded: true)
    entry.lock_saved_attributes!

    Rule::Action.new(rule: @transaction_rule, action_type: "exclude_transaction")
      .apply(@rule_scope, ignore_attribute_locks: true)

    assert Entry.find(entry.id).user_excluded?
  end

  test "exclude_transaction skips a transaction deleted since it was loaded" do
    { "entry preloaded" => [ @txn1, true ], "entry not loaded" => [ @txn2, false ] }.each do |label, (deleted, preload)|
      scope = @rule_scope.with_entry.order(Arel.sql("transactions.id = '#{deleted.id}' DESC"))
      scope = scope.includes(:entry) if preload
      rule_scope = @rule_scope.spawn
      rule_scope.stubs(:with_entry).returns(scope.load)
      Entry.find(deleted.entry.id).destroy!
      @txn3.entry.reload.update!(excluded: false)

      Rule::Action.new(rule: @transaction_rule, action_type: "exclude_transaction")
        .apply(rule_scope, ignore_attribute_locks: true)

      assert @txn3.entry.reload.excluded?, label
    end
  end

  test "set_transaction_tags" do
    tag = @family.tags.create!(name: "Rule test tag")

    # Does not modify transactions that are locked (user edited them)
    @txn1.lock_attr!(:tag_ids)

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "set_transaction_tags",
      value: tag.id
    )

    action.apply(@rule_scope)

    assert_equal [], @txn1.reload.tags

    [ @txn2, @txn3 ].each do |transaction|
      assert_equal [ tag ], transaction.reload.tags
    end
  end

  test "set_transaction_tags preserves existing tags" do
    existing_tag = @family.tags.create!(name: "Existing tag")
    new_tag = @family.tags.create!(name: "New tag from rule")

    # Add existing tag to transaction
    @txn2.tags << existing_tag
    @txn2.save!
    assert_equal [ existing_tag ], @txn2.reload.tags

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "set_transaction_tags",
      value: new_tag.id
    )

    action.apply(@rule_scope)

    # Transaction should have BOTH the existing tag and the new tag
    @txn2.reload
    assert_includes @txn2.tags, existing_tag
    assert_includes @txn2.tags, new_tag
    assert_equal 2, @txn2.tags.count
  end

  test "set_transaction_tags does not duplicate existing tags" do
    tag = @family.tags.create!(name: "Single tag")

    # Add tag to transaction
    @txn2.tags << tag
    @txn2.save!
    assert_equal [ tag ], @txn2.reload.tags

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "set_transaction_tags",
      value: tag.id
    )

    action.apply(@rule_scope)

    # Transaction should still have just one tag (not duplicated)
    @txn2.reload
    assert_equal [ tag ], @txn2.tags
  end

  test "set_transaction_tags applies multiple tags from one action" do
    tag1 = @family.tags.create!(name: "Rule tag 1")
    tag2 = @family.tags.create!(name: "Rule tag 2")

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "set_transaction_tags",
      value: [ tag1.id, tag2.id ]
    )

    action.apply(@rule_scope)

    [ @txn1, @txn2, @txn3 ].each do |transaction|
      transaction.reload
      assert_includes transaction.tags, tag1
      assert_includes transaction.tags, tag2
      assert_equal 2, transaction.tags.count
    end
  end

  test "set_transaction_tags value_display shows all selected tag names" do
    tag1 = @family.tags.create!(name: "Rule tag 1")
    tag2 = @family.tags.create!(name: "Rule tag 2")

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "set_transaction_tags",
      value: [ tag1.id, tag2.id ]
    )

    assert_equal "Rule tag 1, Rule tag 2", action.value_display
  end

  test "set_transaction_tags ignores unknown or malformed tag ids without raising" do
    real_tag = @family.tags.create!(name: "Rule tag real")

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "set_transaction_tags",
      value: [ real_tag.id, "not-a-real-id", "", nil ]
    )

    action.apply(@rule_scope)

    [ @txn1, @txn2, @txn3 ].each do |transaction|
      transaction.reload
      assert_equal [ real_tag ], transaction.tags
    end
  end

  test "set_transaction_tags with only unknown tag ids is a no-op" do
    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "set_transaction_tags",
      value: [ "not-a-real-id" ]
    )

    assert_equal 0, action.apply(@rule_scope)
  end

  test "set_transaction_merchant" do
    merchant = @family.merchants.create!(name: "Rule test merchant")

    # Does not modify transactions that are locked (user edited them)
    @txn1.lock_attr!(:merchant_id)

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "set_transaction_merchant",
      value: merchant.id
    )

    action.apply(@rule_scope)

    assert_not_equal merchant.id, @txn1.reload.merchant_id

    [ @txn2, @txn3 ].each do |transaction|
      assert_equal merchant.id, transaction.reload.merchant_id
    end
  end

  test "set_transaction_merchant assigns a provider merchant already on the family's transactions" do
    provider_merchant = ProviderMerchant.create!(name: "Rule test provider merchant", source: "plaid")
    @txn1.update!(merchant: provider_merchant)

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "set_transaction_merchant",
      value: provider_merchant.id
    )

    assert action.reserves_claimed_attributes?
    action.apply(@rule_scope)

    [ @txn2, @txn3 ].each do |transaction|
      assert_equal provider_merchant.id, transaction.reload.merchant_id
    end
  end

  test "set_transaction_merchant ignores a provider merchant the family's transactions don't carry" do
    provider_merchant = ProviderMerchant.create!(name: "Other family's provider merchant", source: "plaid")
    other_account = families(:empty).accounts.create!(name: "Other", balance: 0, currency: "USD", accountable: Depository.new)
    create_transaction(account: other_account, merchant: provider_merchant)

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "set_transaction_merchant",
      value: provider_merchant.id
    )

    assert_not action.reserves_claimed_attributes?
    assert_equal 0, action.apply(@rule_scope)
    assert_nil @txn2.reload.merchant_id
  end

  test "set_transaction_merchant offers family merchants and provider merchants on the user's transactions" do
    assigned = ProviderMerchant.create!(name: "Assigned provider merchant", source: "plaid")
    unlinked = ProviderMerchant.create!(name: "Unlinked provider merchant", source: "plaid")
    foreign = ProviderMerchant.create!(name: "Foreign provider merchant", source: "plaid")
    @txn1.update!(merchant: assigned)
    FamilyMerchantAssociation.create!(family: @family, merchant: unlinked, unlinked_at: 1.day.ago)
    other_account = families(:empty).accounts.create!(name: "Other", balance: 0, currency: "USD", accountable: Depository.new)
    create_transaction(account: other_account, merchant: foreign)

    action = Rule::Action.new(rule: @transaction_rule, action_type: "set_transaction_merchant")
    Current.stubs(:user).returns(users(:family_admin))
    option_ids = action.options.map(&:last)

    assert_includes option_ids, assigned.id
    assert_includes option_ids, @whole_foods_merchant.id
    assert_not_includes option_ids, unlinked.id
    assert_not_includes option_ids, foreign.id
  end

  test "set_transaction_merchant keeps a saved merchant the current user can't see in the options" do
    hidden = ProviderMerchant.create!(name: "Hidden provider merchant", source: "plaid")
    @txn1.update!(merchant: hidden)

    action = Rule::Action.new(rule: @transaction_rule, action_type: "set_transaction_merchant", value: hidden.id)
    Current.stubs(:user).returns(users(:family_member))

    assert_not_includes action.executor.options.map(&:last), hidden.id
    assert_includes action.options.map(&:last), hidden.id
    assert_equal I18n.t("rule.actions.set_transaction_merchant.not_accessible"), action.value_display
  end

  test "set_transaction_merchant keeps an unlinked provider merchant in the options, marked as no longer assigned" do
    unlinked = ProviderMerchant.create!(name: "Unlinked provider merchant", source: "plaid")
    @txn1.update!(merchant: unlinked)
    unlinked.unlink_from_family(@family)

    action = Rule::Action.new(rule: @transaction_rule, action_type: "set_transaction_merchant", value: unlinked.id)
    Current.stubs(:user).returns(users(:family_admin))

    assert_not action.reserves_claimed_attributes?
    assert_includes action.options.map(&:last), unlinked.id
    assert_equal I18n.t("rule.actions.set_transaction_merchant.unassigned", name: "Unlinked provider merchant"), action.value_display
  end

  test "set_transaction_merchant keeps a saved merchant the family no longer knows without revealing its name" do
    foreign = ProviderMerchant.create!(name: "Foreign provider merchant", source: "plaid")
    other_account = families(:empty).accounts.create!(name: "Other", balance: 0, currency: "USD", accountable: Depository.new)
    create_transaction(account: other_account, merchant: foreign)

    action = Rule::Action.new(rule: @transaction_rule, action_type: "set_transaction_merchant", value: foreign.id)
    Current.stubs(:user).returns(users(:family_admin))

    assert_includes action.options.map(&:last), foreign.id
    assert_equal I18n.t("rule.actions.set_transaction_merchant.unavailable"), action.value_display
  end

  test "set_transaction_merchant rejects a merchant the user picks but can't access, and keeps a saved one" do
    hidden = ProviderMerchant.create!(name: "Hidden provider merchant", source: "plaid")
    @txn1.update!(merchant: hidden)
    Current.stubs(:user).returns(users(:family_member))
    assert_not @transaction_rule.family.assignable_merchants_for(users(:family_member)).exists?(id: hidden.id), "precondition"

    action = @transaction_rule.actions.build(action_type: "set_transaction_merchant", value: hidden.id)
    assert_not action.valid?
    assert action.errors[:value].any?

    action.value = @whole_foods_merchant.id
    assert action.valid?

    Current.stubs(:user).returns(nil)
    saved = @transaction_rule.actions.create!(action_type: "set_transaction_merchant", value: hidden.id)
    Current.stubs(:user).returns(users(:family_member))
    assert saved.reload.valid?, "a merchant another member saved stays valid while unchanged"

    other = @transaction_rule.actions.create!(action_type: "set_transaction_name", value: hidden.id)
    other.action_type = "set_transaction_merchant"
    assert_not other.valid?, "switching an action to set the merchant checks the value too"

    malformed = @transaction_rule.actions.build(action_type: "set_transaction_merchant", value: "not-a-uuid")
    assert_not malformed.valid?
    assert_not Rule::ActionExecutor::SetTransactionMerchant.new(@transaction_rule).actionable?("not-a-uuid")
  end

  test "set_transaction_merchant marks an unknown saved id like another family's merchant" do
    unknown = SecureRandom.uuid
    action = Rule::Action.new(rule: @transaction_rule, action_type: "set_transaction_merchant", value: unknown)
    Current.stubs(:user).returns(users(:family_admin))

    assert_includes action.options.map(&:last), unknown
    assert_equal I18n.t("rule.actions.set_transaction_merchant.unavailable"), action.value_display
  end

  test "set_transaction_name" do
    new_name = "Renamed Transaction"

    # Does not modify transactions that are locked (user edited them)
    @txn1.entry.lock_attr!(:name)

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "set_transaction_name",
      value: new_name
    )

    action.apply(@rule_scope)

    assert_not_equal new_name, @txn1.reload.entry.name

    [ @txn2, @txn3 ].each do |transaction|
      assert_equal new_name, transaction.reload.entry.name
    end
  end

  test "set_transaction_name overrides locked name when ignore_attribute_locks" do
    # Explicit "Re-apply" from the rules UI passes ignore_attribute_locks: true (issue #2051)
    new_name = "Renamed Transaction"
    @txn1.entry.lock_attr!(:name)

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "set_transaction_name",
      value: new_name
    )

    action.apply(@rule_scope, ignore_attribute_locks: true)

    assert_equal new_name, @txn1.reload.entry.name
  end

  test "set_investment_activity_label" do
    # Does not modify transactions that are locked (user edited them)
    @txn1.lock_attr!(:investment_activity_label)

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "set_investment_activity_label",
      value: "Dividend"
    )

    action.apply(@rule_scope)

    assert_nil @txn1.reload.investment_activity_label

    [ @txn2, @txn3 ].each do |transaction|
      assert_equal "Dividend", transaction.reload.investment_activity_label
    end
  end

  test "set_as_transfer_or_payment assigns investment_contribution kind and category for investment destination" do
    investment = accounts(:investment)

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "set_as_transfer_or_payment",
      value: investment.id
    )

    # Only apply to txn1 (positive amount = outflow)
    action.apply(Transaction.where(id: @txn1.id))

    @txn1.reload

    transfer = Transfer.find_by(outflow_transaction_id: @txn1.id) || Transfer.find_by(inflow_transaction_id: @txn1.id)
    assert transfer.present?, "Transfer should be created"

    assert_equal "investment_contribution", transfer.outflow_transaction.kind
    assert_equal "funds_movement", transfer.inflow_transaction.kind

    category = @family.investment_contributions_category
    assert_equal category, transfer.outflow_transaction.category
  end

  test "set_investment_activity_label ignores invalid values" do
    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "set_investment_activity_label",
      value: "InvalidLabel"
    )

    result = action.apply(@rule_scope)

    assert_equal 0, result
    assert_nil @txn1.reload.investment_activity_label
  end

  test "set_transaction_notes replaces the notes" do
    @txn1.entry.lock_attr!(:notes)
    @txn2.entry.update!(notes: "Old note")

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "set_transaction_notes",
      value: "Reimbursable"
    )

    assert_equal 2, action.apply(@rule_scope)

    assert_nil @txn1.reload.entry.notes
    assert_equal "Reimbursable", @txn2.reload.entry.notes
    assert_equal "Reimbursable", @txn3.reload.entry.notes
  end

  test "set_transaction_notes overrides locked notes when ignore_attribute_locks" do
    @txn1.entry.lock_attr!(:notes)

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "set_transaction_notes",
      value: "Reimbursable"
    )

    action.apply(@rule_scope, ignore_attribute_locks: true)

    assert_equal "Reimbursable", @txn1.reload.entry.notes
  end

  test "set_transaction_notes does nothing for a blank value" do
    @txn1.entry.update!(notes: "Keep me")

    action = Rule::Action.new(rule: @transaction_rule, action_type: "set_transaction_notes", value: " ")

    assert_equal 0, action.apply(@rule_scope)
    assert_equal "Keep me", @txn1.reload.entry.notes
  end

  test "append_transaction_notes adds the text as a new line" do
    @txn1.entry.lock_attr!(:notes)
    @txn2.entry.update!(notes: "Paid by card\n")

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "append_transaction_notes",
      value: "Reimbursable"
    )

    assert_equal 2, action.apply(@rule_scope)

    assert_nil @txn1.reload.entry.notes
    assert_equal "Paid by card\nReimbursable", @txn2.reload.entry.notes
    assert_equal "Reimbursable", @txn3.reload.entry.notes
  end

  test "append_transaction_notes builds on notes saved after the entry was loaded" do
    @txn2.entry.update!(notes: "Paid by card")
    stale_entry = Entry.find(@txn2.entry.id)
    Entry.where(id: stale_entry.id).update_all(notes: "Edited by hand")
    Transaction.any_instance.stubs(:entry).returns(stale_entry)

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "append_transaction_notes",
      value: "Reimbursable"
    )

    action.apply(Transaction.where(id: @txn2.id))

    assert_equal "Edited by hand\nReimbursable", Entry.find(stale_entry.id).notes
  end

  test "append_transaction_notes skips a transaction deleted while the rule runs" do
    @txn2.entry.update!(notes: "Paid by card")
    stale_entry = Entry.find(@txn2.entry.id)
    Transaction.any_instance.stubs(:entry).returns(stale_entry)
    stale_entry.stubs(:lock!).raises(ActiveRecord::RecordNotFound)

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "append_transaction_notes",
      value: "Reimbursable"
    )

    assert_equal 0, action.apply(Transaction.where(id: @txn2.id))
  end

  test "append_transaction_notes skips a transaction whose entry is gone when it loads" do
    Transaction.any_instance.stubs(:entry).returns(nil)

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "append_transaction_notes",
      value: "Reimbursable"
    )

    assert_equal 0, action.apply(Transaction.where(id: @txn2.id))
  end

  test "append_transaction_notes does not add the same text twice" do
    @txn2.entry.update!(notes: "Reimbursable\nPaid by card")

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "append_transaction_notes",
      value: "Reimbursable"
    )

    action.apply(@rule_scope)
    assert_equal 0, action.apply(@rule_scope)

    assert_equal "Reimbursable\nPaid by card", @txn2.reload.entry.notes
    assert_equal "Reimbursable", @txn3.reload.entry.notes
  end

  test "append_transaction_notes only skips exact lines, not longer text" do
    @txn2.entry.update!(notes: "Reimbursable by employer")

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "append_transaction_notes",
      value: "Reimbursable"
    )

    action.apply(@rule_scope)

    assert_equal "Reimbursable by employer\nReimbursable", @txn2.reload.entry.notes
  end

  test "append_transaction_notes adds only the missing lines of a multi-line value" do
    @txn2.entry.update!(notes: "Check receipt")

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "append_transaction_notes",
      value: "Check receipt\r\nReimbursable\n"
    )

    action.apply(@rule_scope)
    assert_equal 0, action.apply(@rule_scope)

    assert_equal "Check receipt\nReimbursable", @txn2.reload.entry.notes
    assert_equal "Check receipt\nReimbursable", @txn3.reload.entry.notes
  end

  test "append_transaction_notes overrides locked notes when ignore_attribute_locks" do
    @txn1.entry.update!(notes: "Mine")
    @txn1.entry.lock_attr!(:notes)

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "append_transaction_notes",
      value: "Reimbursable"
    )

    action.apply(@rule_scope, ignore_attribute_locks: true)

    assert_equal "Mine\nReimbursable", @txn1.reload.entry.notes
  end

  test "set as transfer into a pledged account resolves the pledge" do
    investment = accounts(:investment)
    pledge = open_transfer_pledge(investment, amount: 100)

    Rule::Action.new(rule: @transaction_rule, action_type: "set_as_transfer_or_payment", value: investment.id)
                .apply(Transaction.where(id: @txn1.id))

    transfer = Transfer.find_by!(outflow_transaction_id: @txn1.id)
    assert_equal transfer.inflow_transaction.id, pledge.reload.matched_transaction_id
  end

  # The goal check is made once per run, not once per transaction.
  test "set as transfer into an account with no goal reads no pledges" do
    target = @family.accounts.create!(name: "No goal", balance: 0, currency: "USD", accountable: Depository.new)

    assert_queries_match(/FROM "goal_pledges"/, count: 0) do
      Rule::Action.new(rule: @transaction_rule, action_type: "set_as_transfer_or_payment", value: target.id)
                  .apply(Transaction.where(id: [ @txn1.id, @txn3.id ]))
    end
    assert_equal 2, Transfer.where(outflow_transaction_id: [ @txn1.id, @txn3.id ]).count
  end

  # The executor's key is derived from its class name, so a rename would leave
  # the constant pointing at an action type nothing executes.
  test "the email action type is the email executor's key" do
    assert_equal Rule::ActionExecutor::SendEmailNotification.new(@transaction_rule).key, Rule::Action::EMAIL_NOTIFICATION
  end

  test "email_notifications selects only the email actions" do
    assert_empty @transaction_rule.actions.email_notifications

    email = @transaction_rule.actions.create!(action_type: Rule::Action::EMAIL_NOTIFICATION)

    assert_equal [ email.id ], @transaction_rule.actions.email_notifications.pluck(:id)
    assert_operator @transaction_rule.actions.count, :>, 1, "the rule's other action should be left out"
  end

  test "split_transaction builds value from split_rows form fields" do
    tag = @family.tags.create!(name: "Split test tag")

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "split_transaction",
      split_rows: {
        "0" => { type: "percentage", name: "Groceries", share: "70", category_id: @grocery_category.id, merchant_id: @whole_foods_merchant.id, tag_ids: [ tag.id, "" ] },
        "1" => { type: "percentage", name: "Household", share: "30", category_id: "", merchant_id: "", tag_ids: [ "" ] }
      }
    )

    assert action.valid?, action.errors.full_messages.to_sentence

    parsed = JSON.parse(action.value)
    assert_equal [ "Groceries", "Household" ], parsed["splits"].map { |s| s["name"] }
    assert_equal [ "percentage", "percentage" ], parsed["splits"].map { |s| s["type"] }
    assert_equal @grocery_category.id, parsed["splits"].first["category_id"]
    assert_nil parsed["splits"].last["category_id"]
    assert_equal @whole_foods_merchant.id, parsed["splits"].first["merchant_id"]
    assert_nil parsed["splits"].last["merchant_id"]
    assert_equal [ tag.id ], parsed["splits"].first["tag_ids"]
    assert_equal [], parsed["splits"].last["tag_ids"]
  end

  test "split_transaction rejects malformed JSON" do
    action = Rule::Action.new(rule: @transaction_rule, action_type: "split_transaction", value: "not json")

    assert_not action.valid?
    assert_includes action.errors[:value], "must be a valid split configuration"
  end

  test "split_transaction rejects fewer than two splits" do
    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "split_transaction",
      value: { splits: [ { type: "fixed", name: "Only one", share: "10" } ] }.to_json
    )

    assert_not action.valid?
    assert_includes action.errors[:value], "must have between 2 and 20 splits"
  end

  test "split_transaction rejects an invalid split type" do
    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "split_transaction",
      value: {
        splits: [ { type: "bogus", name: "A", share: "50" }, { type: "percentage", name: "B", share: "50" } ]
      }.to_json
    )

    assert_not action.valid?
    assert_includes action.errors[:value], "split #1 type must be fixed or percentage"
  end

  test "split_transaction rejects percentages that don't add up to 100" do
    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "split_transaction",
      value: {
        splits: [ { type: "percentage", name: "A", share: "50" }, { type: "percentage", name: "B", share: "40" } ]
      }.to_json
    )

    assert_not action.valid?
    assert_includes action.errors[:value], "percentages must add up to 100 (got 90)"
  end

  test "split_transaction rejects a non-positive share" do
    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "split_transaction",
      value: {
        splits: [ { type: "fixed", name: "A", share: "0" }, { type: "fixed", name: "B", share: "10" } ]
      }.to_json
    )

    assert_not action.valid?
    assert_includes action.errors[:value], "split #1 share must be a positive number"
  end

  test "split_transaction rejects a fixed share with more decimals than amounts store" do
    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "split_transaction",
      value: {
        splits: [ { type: "fixed", name: "A", share: "10.12345" }, { type: "percentage", name: "B", share: "100" } ]
      }.to_json
    )

    assert_not action.valid?
    assert_includes action.errors[:value], "split #1 share must be a positive number"
  end

  test "split_transaction rejects a split name that the database cannot store" do
    # A NUL byte, and a lone surrogate escape that JSON.parse turns into broken UTF-8.
    [ "Bad\\u0000Name", "Bad\\udc00Name" ].each do |name|
      action = Rule::Action.new(
        rule: @transaction_rule,
        action_type: "split_transaction",
        value: %({"splits":[{"type":"percentage","name":"#{name}","share":"50"},{"type":"percentage","name":"B","share":"50"}]})
      )

      assert_not action.valid?, name.inspect
      assert_includes action.errors[:value], "split #1 name contains invalid characters"
    end
  end

  test "split_transaction rejects rows that are not objects without raising" do
    [ [ nil, nil ], [ "A", "B" ], [ { type: "percentage", name: "A", share: "100" }, 42 ] ].each do |rows|
      action = Rule::Action.new(
        rule: @transaction_rule,
        action_type: "split_transaction",
        value: { splits: rows }.to_json
      )

      assert_not action.valid?, "expected #{rows.inspect} to be invalid"
      assert_includes action.errors[:value], "must be a valid split configuration"
    end
  end

  test "split_transaction rejects non-finite shares" do
    [ "NaN", "Infinity", "-Infinity" ].each do |share|
      action = Rule::Action.new(
        rule: @transaction_rule,
        action_type: "split_transaction",
        value: {
          splits: [ { type: "fixed", name: "A", share: share }, { type: "percentage", name: "B", share: "100" } ]
        }.to_json
      )

      assert_not action.valid?, "expected share #{share} to be invalid"
      assert_includes action.errors[:value], "split #1 share must be a positive number"
    end
  end

  test "split_transaction rejects a category from another family" do
    other_category = families(:empty).categories.create!(name: "Foreign category")

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "split_transaction",
      value: {
        splits: [
          { type: "fixed", name: "A", share: "10", category_id: other_category.id },
          { type: "fixed", name: "B", share: "10" }
        ]
      }.to_json
    )

    assert_not action.valid?
    assert_includes action.errors[:value], "split #1 category does not belong to this family"
  end

  test "split_transaction rejects a merchant from another family" do
    other_merchant = families(:empty).merchants.create!(name: "Foreign merchant", type: "FamilyMerchant")

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "split_transaction",
      value: {
        splits: [
          { type: "fixed", name: "A", share: "10", merchant_id: other_merchant.id },
          { type: "fixed", name: "B", share: "10" }
        ]
      }.to_json
    )

    assert_not action.valid?
    assert_includes action.errors[:value], "split #1 merchant does not belong to this family"
  end

  test "split_transaction rejects a tag from another family" do
    other_tag = families(:empty).tags.create!(name: "Foreign tag")

    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "split_transaction",
      value: {
        splits: [
          { type: "fixed", name: "A", share: "10", tag_ids: [ other_tag.id ] },
          { type: "fixed", name: "B", share: "10" }
        ]
      }.to_json
    )

    assert_not action.valid?
    assert_includes action.errors[:value], "split #1 has a tag that does not belong to this family"
  end

  test "split_transaction accepts a valid percentage config" do
    action = Rule::Action.new(
      rule: @transaction_rule,
      action_type: "split_transaction",
      value: {
        splits: [
          { type: "percentage", name: "Groceries", share: "70", category_id: @grocery_category.id },
          { type: "percentage", name: "Household", share: "30" }
        ]
      }.to_json
    )

    assert action.valid?
  end

  test "split_transaction with only fixed splits requires an exact amount condition on the rule" do
    rule_without_amount_condition = Rule.new(family: @family, resource_type: "transaction")

    action = Rule::Action.new(
      rule: rule_without_amount_condition,
      action_type: "split_transaction",
      value: {
        splits: [
          { type: "fixed", name: "Groceries", share: "70", category_id: @grocery_category.id },
          { type: "fixed", name: "Household", share: "30" }
        ]
      }.to_json
    )

    assert_not action.valid?
    assert_includes action.errors[:value],
      "fixed-amount splits require a rule condition that matches an exact transaction amount (e.g. Amount = 42.00), otherwise the shares can't reliably sum to every matching transaction's total"
  end

  test "split_transaction with only fixed splits is valid with an exact amount condition on the rule" do
    rule_with_amount_condition = Rule.new(
      family: @family,
      resource_type: "transaction",
      conditions: [ Rule::Condition.new(condition_type: "transaction_amount", operator: "=", value: 100) ]
    )

    action = Rule::Action.new(
      rule: rule_with_amount_condition,
      action_type: "split_transaction",
      value: {
        splits: [
          { type: "fixed", name: "Groceries", share: "70", category_id: @grocery_category.id },
          { type: "fixed", name: "Household", share: "30" }
        ]
      }.to_json
    )

    assert action.valid?
  end

  test "split_transaction with only fixed splits requires shares to sum to the exact amount condition's value" do
    rule_with_amount_condition = Rule.new(
      family: @family,
      resource_type: "transaction",
      conditions: [ Rule::Condition.new(condition_type: "transaction_amount", operator: "=", value: 100) ]
    )

    action = Rule::Action.new(
      rule: rule_with_amount_condition,
      action_type: "split_transaction",
      value: {
        splits: [
          { type: "fixed", name: "Groceries", share: "70", category_id: @grocery_category.id },
          { type: "fixed", name: "Household", share: "20" }
        ]
      }.to_json
    )

    assert_not action.valid?
    assert_includes action.errors[:value],
      "split shares must add up to 100.0, the exact amount required by this rule's condition"
  end

  test "split_transaction with only fixed splits is not satisfied by an exact amount condition inside an OR group" do
    rule_with_or_amount_condition = Rule.new(
      family: @family,
      resource_type: "transaction",
      conditions: [
        Rule::Condition.new(condition_type: "compound", operator: "any", sub_conditions: [
          Rule::Condition.new(condition_type: "transaction_amount", operator: "=", value: 100),
          Rule::Condition.new(condition_type: "transaction_name", operator: "=", value: "Foo")
        ])
      ]
    )

    action = Rule::Action.new(
      rule: rule_with_or_amount_condition,
      action_type: "split_transaction",
      value: {
        splits: [
          { type: "fixed", name: "Groceries", share: "70", category_id: @grocery_category.id },
          { type: "fixed", name: "Household", share: "30" }
        ]
      }.to_json
    )

    assert_not action.valid?
  end

  test "split_transaction with a percentage split does not require an exact amount condition" do
    rule_without_amount_condition = Rule.new(family: @family, resource_type: "transaction")

    action = Rule::Action.new(
      rule: rule_without_amount_condition,
      action_type: "split_transaction",
      value: {
        splits: [
          { type: "fixed", name: "Fee", share: "5" },
          { type: "percentage", name: "Rest", share: "100" }
        ]
      }.to_json
    )

    assert action.valid?, action.errors.full_messages.to_sentence
  end

  test "set as transfer skips a transaction linked to a refund and still handles the rest" do
    refund = create_transaction(date: Date.current, account: @account, amount: -100, name: "Refund").transaction
    purchase = create_transaction(date: 2.days.ago.to_date, account: accounts(:depository), amount: 100, name: "Purchase").transaction
    Refund.link!(refund: refund, purchase: purchase)

    Rule::Action.new(rule: @transaction_rule, action_type: "set_as_transfer_or_payment", value: accounts(:credit_card).id)
                .apply(Transaction.where(id: [ refund.id, @txn1.id ]))

    assert_nil refund.reload.transfer
    assert Refund.exists?(inflow_transaction_id: refund.id)
    assert @txn1.reload.transfer.present?
  end

  test "set as transfer leaves a refund with no purchase alone" do
    marked = create_transaction(date: Date.current, account: @account, amount: -100, name: "Refund", kind: "refund").transaction
    unlinked = create_transaction(date: Date.current, account: @account, amount: -50, name: "Refund").transaction
    purchase = create_transaction(date: 2.days.ago.to_date, account: accounts(:depository), amount: 100, name: "Purchase").transaction
    Refund.link!(refund: unlinked, purchase: purchase).destroy!
    target = accounts(:credit_card)

    assert_no_difference [ "Transfer.count", "target.entries.count" ] do
      Rule::Action.new(rule: @transaction_rule, action_type: "set_as_transfer_or_payment", value: target.id)
                  .apply(Transaction.where(id: [ marked.id, unlinked.id ]))
    end

    assert_equal %w[refund refund], [ marked.reload.kind, unlinked.reload.kind ]
  end

  test "set as transfer looks up refund links once, however many transactions it goes through" do
    lookups = lambda do |count|
      purchases = Array.new(count) do
        create_transaction(date: 2.days.ago.to_date, account: @account, amount: 100, name: "Purchase").transaction.tap do |purchase|
          Refund.link!(refund: create_transaction(date: Date.current, account: @account, amount: -100, name: "Refund").transaction, purchase: purchase)
        end
      end
      scope = Transaction.where(id: purchases.map(&:id))
      Rule::Action.new(rule: @transaction_rule, action_type: "set_as_transfer_or_payment", value: accounts(:credit_card).id)
                  .then { |action| capture_sql_queries { action.apply(scope) }.count { |sql| sql.include?('FROM "refunds"') } }
    end

    assert_equal 2, lookups.call(1)
    assert_equal 2, lookups.call(4)
  end

  test "set as transfer skips a transaction linked as a refund during the run" do
    refund = create_transaction(date: Date.current, account: @account, amount: -100, name: "Refund").transaction
    purchase = create_transaction(date: 2.days.ago.to_date, account: accounts(:depository), amount: 100, name: "Purchase").transaction
    Refund.link!(refund: refund, purchase: purchase)
    Transaction.any_instance.stubs(:refund_linked?).returns(false) # linked after the action's check

    Rule::Action.new(rule: @transaction_rule, action_type: "set_as_transfer_or_payment", value: accounts(:credit_card).id)
                .apply(Transaction.where(id: [ refund.id, @txn1.id ]).order(:id))

    assert_nil refund.reload.transfer
    assert @txn1.reload.transfer.present?
  end
end
