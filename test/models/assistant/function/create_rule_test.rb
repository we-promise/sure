require "test_helper"

class Assistant::Function::CreateRuleTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @family = @user.family
    @fn = Assistant::Function::CreateRule.new(@user)
    @category = categories(:food_and_drink)
  end

  test "a pattern rejected when the save checks it again is reported and not saved" do
    Rule::SafeRegex.stubs(:error_for).returns(nil, :invalid)

    result = nil
    assert_no_difference "@family.rules.count" do
      result = @fn.call(
        "conditions" => [ { "condition_type" => "transaction_name", "operator" => "matches_regex", "value" => "(" } ],
        "actions" => [ { "action_type" => "set_transaction_category", "value" => @category.id } ]
      )
    end

    assert_equal "invalid_rule", result[:error]
    assert_match "not saved", result[:message]
    assert result[:problems].any?, result.inspect
  end

  test "saves the rule inactive and returns a preview" do
    create_transaction(name: "ZXQ Coffee Shop", amount: 4.5)
    create_transaction(name: "ZXQ Coffee Beans", amount: 25)

    result = nil
    assert_difference "@family.rules.count", 1 do
      result = @fn.call(
        "name" => "Coffee",
        "conditions" => [
          { "condition_type" => "transaction_name", "operator" => "like", "value" => "zxq coffee" },
          { "condition_type" => "transaction_amount", "operator" => "<", "value" => "10" }
        ],
        "actions" => [
          { "action_type" => "set_transaction_category", "value" => @category.id },
          { "action_type" => "set_transaction_tags", "value" => [ tags(:one).id, tags(:two).id ] }
        ]
      )
    end

    assert result[:success], result.inspect
    rule = @family.rules.find(result[:rule][:id])
    assert_not rule.active
    assert_equal "Coffee", rule.name
    assert_equal 2, rule.conditions.count
    assert_equal [ tags(:one).id, tags(:two).id ].sort, rule.actions.find_by(action_type: "set_transaction_tags").value.split(",").sort
    assert_equal 1, result[:preview][:match_count]
  end

  test "accepts a provider merchant on the user's transactions for the set merchant action" do
    provider_merchant = ProviderMerchant.create!(name: "ZXQ Synced Merchant", source: "plaid")
    create_transaction(name: "ZXQ Synced", merchant: provider_merchant)

    result = @fn.call(
      "conditions" => [ { "condition_type" => "transaction_name", "operator" => "like", "value" => "zxq" } ],
      "actions" => [ { "action_type" => "set_transaction_merchant", "value" => provider_merchant.id } ]
    )

    assert result[:success], result.inspect
    assert_equal provider_merchant.id, @family.rules.find(result[:rule][:id]).actions.first.value
  end

  test "rejects a provider merchant only on accounts the user can't access" do
    provider_merchant = ProviderMerchant.create!(name: "ZXQ Hidden Merchant", source: "plaid")
    hidden_account = @family.accounts.create!(name: "Admin only", balance: 0, currency: "USD", accountable: Depository.new, owner: @user)
    create_transaction(account: hidden_account, name: "ZXQ Hidden", merchant: provider_merchant)
    member = users(:family_member)
    assert_not Account.accessible_by(member).exists?(hidden_account.id), "precondition: the member can't see the account"

    result = nil
    assert_no_difference "@family.rules.count" do
      result = Assistant::Function::CreateRule.new(member).call(
        "conditions" => [ { "condition_type" => "transaction_name", "operator" => "like", "value" => "zxq" } ],
        "actions" => [ { "action_type" => "set_transaction_merchant", "value" => provider_merchant.id } ]
      )
    end

    assert_not result[:success], result.inspect
  end

  test "points split actions at the rules settings" do
    split = { splits: [ { type: "percentage", name: "A", share: "50" }, { type: "percentage", name: "B", share: "50" } ] }

    result = nil
    assert_no_difference "@family.rules.count" do
      result = @fn.call(
        "name" => "Split",
        "conditions" => [ { "condition_type" => "transaction_name", "operator" => "like", "value" => "zxq" } ],
        "actions" => [ { "action_type" => "split_transaction", "value" => split.to_json } ]
      )
    end

    assert_not result[:success]
    assert_match "add it in Settings > Rules", result[:problems].join
  end

  test "creates a rule identical to an existing one, as before" do
    params = {
      "name" => "Coffee",
      "conditions" => [ { "condition_type" => "transaction_name", "operator" => "like", "value" => "zxq coffee" } ],
      "actions" => [ { "action_type" => "set_transaction_category", "value" => @category.id } ]
    }

    assert_difference "@family.rules.count", 2 do
      2.times { assert @fn.call(params)[:success] }
    end
  end

  test "ignores an attempt to create an active rule" do
    result = @fn.call(
      "active" => true,
      "conditions" => [ { "condition_type" => "transaction_name", "operator" => "like", "value" => "zxq" } ],
      "actions" => [ { "action_type" => "exclude_transaction" } ]
    )

    assert result[:success]
    assert_not @family.rules.find(result[:rule][:id]).active
  end

  test "does not save an invalid rule" do
    assert_no_difference "Rule.count" do
      result = @fn.call(
        "conditions" => [ { "condition_type" => "transaction_name", "operator" => "like", "value" => "zxq" } ],
        "actions" => [
          { "action_type" => "exclude_transaction" },
          { "action_type" => "exclude_transaction" }
        ]
      )

      assert_equal "invalid_rule", result[:error]
    end

    assert_no_difference "Rule.count" do
      assert_equal "invalid_rule", @fn.call("conditions" => [], "actions" => [])[:error]
    end
  end

  test "rejects AI-backed actions and ids from outside the family" do
    other_category = families(:empty).categories.create!(name: "Elsewhere", color: "#000000")

    result = @fn.call(
      "conditions" => [ { "condition_type" => "transaction_name", "operator" => "like", "value" => "zxq" } ],
      "actions" => [
        { "action_type" => "auto_detect_merchants" },
        { "action_type" => "set_transaction_category", "value" => other_category.id }
      ]
    )

    assert_equal "invalid_rule", result[:error]
    assert_equal 2, result[:problems].size
  end

  test "only accepts accounts the user can see" do
    member_fn = Assistant::Function::CreateRule.new(users(:family_member))
    params = {
      "conditions" => [ { "condition_type" => "transaction_account", "operator" => "=", "value" => accounts(:other_asset).id } ],
      "actions" => [ { "action_type" => "exclude_transaction" } ]
    }

    assert_equal "invalid_rule", member_fn.call(params)[:error]
    assert @fn.call(params)[:success]
  end

  test "a new email rule records its current matches as the baseline" do
    old = create_transaction(name: "ZXQ Coffee Old").transaction

    result = @fn.call(
      "name" => "Coffee alerts",
      "conditions" => [ { "condition_type" => "transaction_name", "operator" => "like", "value" => "zxq coffee" } ],
      "actions" => [ { "action_type" => "send_email_notification" } ]
    )

    assert result[:success], result.inspect
    assert_equal [ old.id ], NotificationDelivery.where(rule_id: result[:rule][:id]).pluck(:transaction_id)
  end

  # The rule is saved before the preview runs, so a timeout there must still
  # say the rule exists, inactive.
  test "a pattern that times out in the preview reports the saved rule with a regex_timeout error" do
    Rule.any_instance.stubs(:matching_scope).raises(Rule::SafeRegex::TimeoutError)

    result = nil
    assert_difference "Rule.count", 1 do
      result = @fn.call(
        "conditions" => [ { "condition_type" => "transaction_name", "operator" => "matches_regex", "value" => "zxq" } ],
        "actions" => [ { "action_type" => "set_transaction_category", "value" => @category.id } ]
      )
    end

    assert_not result[:success]
    assert_equal "regex_timeout", result[:error]
    assert_match "saved", result[:message]
    assert_equal Rule.order(:created_at).last.id, result[:rule][:id]
    assert_not result[:rule][:active]
  end

  test "a pattern Postgres rejects in the preview still reports the saved rule" do
    Rule.any_instance.stubs(:matching_scope).raises(invalid_regex_error)

    result = nil
    assert_difference "Rule.count", 1 do
      result = @fn.call(
        "conditions" => [ { "condition_type" => "transaction_name", "operator" => "matches_regex", "value" => "zxq" } ],
        "actions" => [ { "action_type" => "set_transaction_category", "value" => @category.id } ]
      )
    end

    assert_not result[:success]
    assert_equal "regex_invalid", result[:error]
    assert_match "saved", result[:message]
    assert_equal Rule.order(:created_at).last.id, result[:rule][:id]
    assert_not result[:rule][:active]
  end
end
