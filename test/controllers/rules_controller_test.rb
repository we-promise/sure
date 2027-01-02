require "test_helper"

class RulesControllerTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper
  setup do
    # Exercise controller jobs independently of the daily login sync.
    families(:dylan_family).update!(auto_sync_on_login: false)
    sign_in @user = users(:family_admin)
  end

  test "should get new" do
    get new_rule_url(resource_type: "transaction")
    assert_response :success
  end

  test "should get new with pre-filled name and action" do
    category = categories(:food_and_drink)
    get new_rule_url(
      resource_type: "transaction",
      name: "Starbucks",
      action_type: "set_transaction_category",
      action_value: category.id
    )
    assert_response :success

    assert_select "input[name='rule[name]'][value='Starbucks']"
    assert_select "input[name*='[value]'][value='Starbucks']"
    assert_select "select[name*='[condition_type]'] option[selected][value='transaction_name']"
    assert_select "select[name*='[action_type]'] option[selected][value='set_transaction_category']"
    assert_select "select[name*='[value]'] option[selected][value='#{category.id}']"
  end

  test "should get new with merchant_id prefilling a merchant condition" do
    merchant = merchants(:netflix)
    get new_rule_url(resource_type: "transaction", name: merchant.name, merchant_id: merchant.id)
    assert_response :success

    assert_select "input[name='rule[name]'][value=?]", merchant.name
    assert_select "select[name*='[condition_type]'] option[selected][value='transaction_merchant']"
    assert_select "select[name*='[value]'] option[selected][value=?]", merchant.id
  end

  test "should get new with another family's merchant_id falling back to name-only prefill" do
    foreign_merchant = FamilyMerchant.create!(family: families(:empty), name: "Foreign Shop")
    get new_rule_url(resource_type: "transaction", name: "Starbucks", merchant_id: foreign_merchant.id)
    assert_response :success

    assert_select "select[name*='[condition_type]'] option[selected][value='transaction_name']"
    assert_select "select[name*='[condition_type]'] option[selected][value='transaction_merchant']", false
    assert_select "option[value=?]", foreign_merchant.id, false
  end

  test "should get new with malformed merchant_id falling back to name-only prefill" do
    get new_rule_url(
      resource_type: "transaction",
      name: "Starbucks",
      merchant_id: "not-a-uuid"
    )
    assert_response :success

    assert_select "select[name*='[condition_type]'] option[selected][value='transaction_name']"
  end

  test "should get edit" do
    get edit_rule_url(rules(:one))
    assert_response :success
  end

  # "Set all transactions with a name like 'starbucks' and an amount between 20 and 40 to the 'food and drink' category"
  test "creates rule with nested conditions" do
    post rules_url, params: {
      rule: {
        effective_date: 30.days.ago.to_date,
        resource_type: "transaction",
        conditions_attributes: {
          "0" => {
            condition_type: "transaction_name",
            operator: "like",
            value: "starbucks"
          },
          "1" => {
            condition_type: "compound",
            operator: "and",
            sub_conditions_attributes: {
              "0" => {
                condition_type: "transaction_amount",
                operator: ">",
                value: 20
              },
              "1" => {
                condition_type: "transaction_amount",
                operator: "<",
                value: 40
              }
            }
          }
        },
        actions_attributes: {
          "0" => {
            action_type: "set_transaction_category",
            value: categories(:food_and_drink).id
          }
        }
      }
    }

    rule = @user.family.rules.order("created_at DESC").first

    # Rule
    assert_equal "transaction", rule.resource_type
    assert_not rule.active # Not active by default
    assert_equal 30.days.ago.to_date, rule.effective_date

    # Conditions assertions
    assert_equal 2, rule.conditions.count
    compound_condition = rule.conditions.find { |condition| condition.condition_type == "compound" }
    assert_equal "compound", compound_condition.condition_type
    assert_equal 2, compound_condition.sub_conditions.count

    # Actions assertions
    assert_equal 1, rule.actions.count
    assert_equal "set_transaction_category", rule.actions.first.action_type
    assert_equal categories(:food_and_drink).id, rule.actions.first.value

    assert_redirected_to confirm_rule_url(rule, reload_on_close: true)
  end

  test "creating an email rule through the form records its current matches as the baseline" do
    account = @user.family.accounts.create!(name: "Baseline", balance: 1000, currency: "USD", accountable: Depository.new)
    match = account.entries.create!(
      name: "Baseline cafe", date: Date.current, amount: 10, currency: "USD", entryable: Transaction.new
    ).transaction

    post rules_url, params: {
      rule: {
        name: "Baseline cafe alerts",
        resource_type: "transaction",
        conditions_attributes: { "0" => { condition_type: "transaction_name", operator: "like", value: "baseline cafe" } },
        actions_attributes: { "0" => { action_type: "send_email_notification" } }
      }
    }

    rule = @user.family.rules.find_by!(name: "Baseline cafe alerts")
    assert_redirected_to confirm_rule_url(rule, reload_on_close: true)
    assert_equal [ match.id ], NotificationDelivery.where(rule: rule).pluck(:transaction_id)
  end

  test "creates rule with a split_transaction action from split_rows params" do
    category = categories(:food_and_drink)

    post rules_url, params: {
      rule: {
        effective_date: 30.days.ago.to_date,
        resource_type: "transaction",
        conditions_attributes: {
          "0" => {
            condition_type: "transaction_name",
            operator: "like",
            value: "Netflix+Hulu Bundle"
          }
        },
        actions_attributes: {
          "0" => {
            action_type: "split_transaction",
            split_rows: {
              "0" => { type: "percentage", name: "Netflix", share: "70", category_id: category.id },
              "1" => { type: "percentage", name: "Hulu", share: "30", category_id: "" }
            }
          }
        }
      }
    }

    rule = @user.family.rules.order("created_at DESC").first

    assert_equal 1, rule.actions.count
    action = rule.actions.first
    assert_equal "split_transaction", action.action_type

    parsed_value = JSON.parse(action.value)
    assert_equal [ "Netflix", "Hulu" ], parsed_value["splits"].map { |s| s["name"] }
    assert_equal [ "percentage", "percentage" ], parsed_value["splits"].map { |s| s["type"] }
    assert_equal category.id, parsed_value["splits"].first["category_id"]
    assert_nil parsed_value["splits"].last["category_id"]

    assert_redirected_to confirm_rule_url(rule, reload_on_close: true)
  end

  test "updates the split rows of an existing split_transaction action" do
    rule = @user.family.rules.create!(
      name: "Existing split",
      resource_type: "transaction",
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "rent") ],
      actions: [
        Rule::Action.new(
          action_type: "split_transaction",
          value: { splits: [ { type: "percentage", name: "A", share: "50" }, { type: "percentage", name: "B", share: "50" } ] }.to_json
        )
      ]
    )
    action = rule.actions.sole

    patch rule_url(rule), params: {
      rule: {
        actions_attributes: {
          "0" => {
            id: action.id,
            action_type: "split_transaction",
            split_rows: {
              "0" => { type: "percentage", name: "A", share: "60", category_id: categories(:food_and_drink).id },
              "1" => { type: "percentage", name: "B", share: "40", category_id: "" }
            }
          }
        }
      }
    }

    splits = JSON.parse(action.reload.value)["splits"]
    assert_equal [ "60", "40" ], splits.map { |split| split["share"] }
    assert_equal categories(:food_and_drink).id, splits.first["category_id"]
  end

  test "rejects unknown action and resource types on create without saving or failing to render" do
    {
      "one unknown action" => { resource_type: "transaction", actions_attributes: { "0" => { action_type: "garbage" } } },
      "two unknown actions" => { resource_type: "transaction",
                                 actions_attributes: { "0" => { action_type: "garbage" }, "1" => { action_type: "garbage" } } },
      "unknown resource type" => { resource_type: "account", actions_attributes: { "0" => { action_type: "exclude_transaction" } } },
      "unknown resource type, no action" => { resource_type: "account" }
    }.each do |label, rule_params|
      assert_no_difference [ "Rule.count", "Rule::Action.count" ], label do
        post rules_url, params: { rule: rule_params }
      end

      assert_response :unprocessable_entity, label
      assert_equal "text/plain", response.media_type, label
      assert_match(/type is not included in the list/i, response.body, label)
    end
  end

  test "rejects an unknown action type on update" do
    rule = rules(:one)
    action = rule.actions.first
    original_type = action.action_type

    patch rule_url(rule), params: { rule: { actions_attributes: { "0" => { id: action.id, action_type: "garbage" } } } }

    assert_response :unprocessable_entity
    assert_equal "text/plain", response.media_type
    assert_equal original_type, action.reload.action_type
  end

  test "rejects an unknown resource type on update" do
    rule = rules(:one)

    patch rule_url(rule), params: { rule: { resource_type: "account" } }

    assert_response :unprocessable_entity
    assert_equal "text/plain", response.media_type
    assert_equal "transaction", rule.reload.resource_type
  end

  test "does not render an unknown action type that is marked for destruction" do
    rule = rules(:one)
    action = rule.actions.first
    original_type = action.action_type

    patch rule_url(rule), params: {
      rule: { actions_attributes: { "0" => { id: action.id, action_type: "garbage", _destroy: "1" } } }
    }

    assert_response :unprocessable_entity
    assert_equal "text/plain", response.media_type
    assert_equal original_type, action.reload.action_type
  end

  test "new ignores an unknown resource type or action type" do
    get new_rule_url(resource_type: "account")
    assert_response :success
    assert_select "input[name='rule[resource_type]'][value='transaction']"

    get new_rule_url(resource_type: "transaction", action_type: "garbage", action_value: "x")
    assert_response :success
    assert_select "ul[data-rules-target='actionsList'] li", 0
  end

  test "can update rule" do
    rule = rules(:one)

    assert_difference -> { Rule.count } => 0,
      -> { Rule::Condition.count } => 1,
      -> { Rule::Action.count } => 1 do
      patch rule_url(rule), params: {
        rule: {
          active: false,
          conditions_attributes: {
            "0" => {
              id: rule.conditions.first.id,
              value: "new_value"
            },
            "1" => {
              condition_type: "transaction_amount",
              operator: ">",
              value: 100
            }
          },
          actions_attributes: {
            "0" => {
              id: rule.actions.first.id,
              value: "new_value"
            },
            "1" => {
              action_type: "set_transaction_tags",
              value: tags(:one).id
            }
          }
        }
      }
    end

    rule.reload

    assert_not rule.active
    assert_equal "new_value", rule.conditions.order("created_at ASC").first.value
    assert_equal "new_value", rule.actions.order("created_at ASC").first.value
    assert_equal tags(:one).id, rule.actions.order("created_at ASC").last.value
    assert_equal "100", rule.conditions.order("created_at ASC").last.value

    assert_redirected_to rules_url
  end

  test "saves stop processing" do
    rule = rules(:one)

    patch rule_url(rule), params: { rule: { stop_processing: "1" } }

    assert rule.reload.stop_processing
  end

  test "index lists rules in run order" do
    family = @user.family
    newest = family.rules.create!(resource_type: "transaction",
      actions: [ Rule::Action.new(action_type: "exclude_transaction") ])
    ordered_keys = [ "rule:#{newest.id}" ] + (family.rules.ordered.pluck(:id) - [ newest.id ]).map { |id| "rule:#{id}" }
    Rule::Layout.new(family).reorder!(ordered_keys, user: @user)

    get rules_url

    assert_response :success
    assert_equal ordered_keys, css_select("[data-sortable-list-target='item']").map { |item| item["data-sortable-list-id"] }
  end

  test "index shows groups with their rules in run order" do
    family = @user.family
    group = family.rule_groups.create!(name: "Groceries")
    grouped = family.rules.create!(resource_type: "transaction", name: "Grouped rule", rule_group: group,
      actions: [ Rule::Action.new(action_type: "exclude_transaction") ])

    get rules_url

    assert_response :success
    assert_select "[data-sortable-list-id='group:#{group.id}']" do
      assert_select "[data-sortable-list-id='#{grouped.id}'][data-rule-group='#{group.id}']"
    end
    assert_select "input[type='radio'][name='group'][value='#{group.id}'][data-filter-label='Groceries']"
  end

  test "index keeps the filters of the URL and ignores values it does not offer" do
    get rules_url(q: "rent", status: "inactive")

    assert_response :success
    assert_select "input[name='q'][value='rent']"
    assert_select "input[type='radio'][name='status'][value='inactive'][checked]"
    assert_select "label[for='rule_filter_status_inactive']", text: "Inactive"
    assert_select "[data-rules-filter-target='badge'][data-filter-param='status']:not(.hidden) [data-badge-value]", text: "Inactive"

    get rules_url(status: "bogus")

    assert_select "input[type='radio'][name='status'][value=''][checked]"
    assert_select "input[type='radio'][name='status'][checked]", count: 1
    assert_select "[data-rules-filter-target='badges'].hidden"
  end

  test "index renders search and filter data for each rule" do
    family = @user.family
    category = family.categories.first
    3.times do |index|
      family.rules.create!(resource_type: "transaction", name: "Rule #{index}",
        conditions: [ Rule::Condition.new(condition_type: "transaction_category", operator: "=", value: category.id) ],
        actions: [ Rule::Action.new(action_type: "set_transaction_category", value: category.id) ])
    end

    get rules_url

    assert_response :success
    assert_select "[data-rule-search*='#{category.name}']", minimum: 3
    assert_select "input[type='radio'][name='action_type'][value='set_transaction_category'][data-filter-param='action_type']"
    assert_select "[data-rules-filter-target='badge'][data-filter-param='action_type']"
  end

  test "index runs the same number of queries for more rules" do
    family = @user.family
    category = family.categories.first
    add_rule = lambda do |index|
      family.rules.create!(resource_type: "transaction", name: "Rule #{index}",
        conditions: [ Rule::Condition.new(condition_type: "transaction_category", operator: "=", value: category.id) ],
        actions: [ Rule::Action.new(action_type: "set_transaction_category", value: category.id), Rule::Action.new(action_type: "exclude_transaction") ])
    end
    count_queries = lambda do
      count = 0
      counter = ->(*, payload) { count += 1 unless payload[:name] == "SCHEMA" || payload[:sql].match?(/SAVEPOINT|BEGIN|COMMIT/) }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { get rules_url }
      count
    end

    add_rule.call(1)
    get rules_url
    few = count_queries.call
    3.times { |index| add_rule.call(index + 2) }

    assert_equal few, count_queries.call
  end

  test "index runs the same number of queries however many rules it lists" do
    family = @user.family
    create_listed_rule = lambda do
      family.rules.create!(resource_type: "transaction",
        conditions: [ Rule::Condition.new(condition_type: "transaction_merchant", operator: "=", value: merchants(:netflix).id) ],
        actions: [ Rule::Action.new(action_type: "set_transaction_category", value: categories(:food_and_drink).id),
                   Rule::Action.new(action_type: "exclude_transaction") ])
    end
    2.times { create_listed_rule.call }

    # Each capture follows a write, which clears the query cache tests keep
    # across requests.
    queries_with_few = capture_sql_queries { get rules_url }.size

    4.times { create_listed_rule.call }
    queries_with_more = capture_sql_queries { get rules_url }.size

    assert_response :success
    assert_equal queries_with_few, queries_with_more
    assert_select "span", text: /Netflix/, minimum: 6
  end

  test "health page loads the report in a lazy frame" do
    get health_rules_url

    assert_response :success
    assert_select "turbo-frame#rule_health_report[src='#{health_rules_path}'][loading='lazy']"
  end

  test "health report lists the family's duplicate rules and never another family's" do
    first, second = 2.times.map { create_health_rule(@user.family, "woolworths") }
    other_family_rule = create_health_rule(families(:empty), "woolworths")

    get health_rules_url, headers: { "Turbo-Frame" => "rule_health_report" }

    assert_response :success
    assert_select "turbo-frame#rule_health_report [data-rule-health-entry='duplicates']" do
      assert_select "a.text-link[href='#{edit_rule_path(first)}'][data-turbo-frame='modal']"
      assert_select "a.text-link[href='#{edit_rule_path(second)}'][data-turbo-frame='modal']"
    end
    assert_no_match other_family_rule.id, response.body
  end

  test "health report renders conflicts, shadowed rules and overlaps" do
    family = @user.family
    account = family.accounts.create!(name: "Health", balance: 1000, currency: "USD", accountable: Depository.new)
    create_transaction(date: Date.current, account: account, name: "Health check shop zq")
    first = create_health_rule(family, "health check shop zq", action: category_action(categories(:food_and_drink)))
    second = create_health_rule(family, "health check shop zq", action: category_action(categories(:income)))
    contained = create_health_rule(family, "health check shop zq extra", action: category_action(categories(:income)))

    get health_rules_url, headers: { "Turbo-Frame" => "rule_health_report" }

    assert_response :success
    assert_select "[data-rule-health-entry='conflicts'] a[href='#{edit_rule_path(first)}']"
    assert_select "[data-rule-health-entry='shadowed'] a[href='#{edit_rule_path(second)}']"
    assert_select "[data-rule-health-entry='overlaps'] a[href='#{edit_rule_path(contained)}']"
  end

  test "the overlaps shared line agrees with the number of shared matches" do
    family = @user.family
    account = family.accounts.create!(name: "Health", balance: 1000, currency: "USD", accountable: Depository.new)
    [ "zqone alpha", "zqone beta", "zqtwo zqtwox a", "zqtwo zqtwox b", "zqtwo c" ].each do |name|
      create_transaction(date: Date.current, account: account, name: name)
    end
    create_health_rule(family, "zqone alpha", action: category_action(categories(:food_and_drink)))
    create_health_rule(family, "zqtwox", action: category_action(categories(:food_and_drink)))
    create_health_rule(family, "zqone", action: category_action(categories(:income)))
    create_health_rule(family, "zqtwo", action: category_action(categories(:income)))

    get health_rules_url, headers: { "Turbo-Frame" => "rule_health_report" }

    assert_select "[data-rule-health-entry='overlaps']", text: /1 of its 2 matches is also matched by the rule above\./
    assert_select "[data-rule-health-entry='overlaps']", text: /2 of its 3 matches are also matched by the rule above\./
  end

  test "the health report avoids naming a winner when a rename can change which rules match" do
    family = @user.family
    account = family.accounts.create!(name: "Health", balance: 1000, currency: "USD", accountable: Depository.new)
    create_transaction(date: Date.current, account: account, name: "Original shop zq")
    create_health_rule(family, "renamed shop zq").update!(stop_processing: true)
    create_health_rule(family, "original shop zq", action: Rule::Action.new(action_type: "set_transaction_name", value: "Renamed shop zq"))
    create_health_rule(family, "renamed shop zq", action: category_action(categories(:food_and_drink)))
    create_health_rule(family, "renamed shop zq", action: category_action(categories(:income)))

    get health_rules_url, headers: { "Turbo-Frame" => "rule_health_report" }

    assert_select "[data-rule-health-entry='conflicts']", text: /the winner can vary/
  end

  test "a guest can read the health report but gets no edit links" do
    first, second = 2.times.map { create_health_rule(@user.family, "woolworths") }
    sign_in family_guest

    get health_rules_url
    assert_response :success

    get health_rules_url, headers: { "Turbo-Frame" => "rule_health_report" }

    assert_response :success
    assert_select "[data-rule-health-entry='duplicates']", text: /#{Regexp.escape(first.name)}.*#{Regexp.escape(second.name)}/m
    assert_select "a[href='#{edit_rule_path(first)}']", count: 0
  end

  test "the health report checks matches only on accounts shared with a guest" do
    family = @user.family
    account = family.accounts.create!(owner: @user, name: "Shop", balance: 1000, currency: "USD", accountable: Depository.new)
    create_transaction(date: Date.current, account: account, name: "Health shop zq")
    rule = create_health_rule(family, "health shop zq")
    sign_in family_guest

    get health_rules_url, headers: { "Turbo-Frame" => "rule_health_report" }
    assert_select "[data-rule-health-entry='match_nothing']", text: /#{Regexp.escape(rule.name)}/

    account.account_shares.create!(user: family_guest, permission: :read_only)
    get health_rules_url, headers: { "Turbo-Frame" => "rule_health_report" }
    assert_select "[data-rule-health-entry='match_nothing']", text: /#{Regexp.escape(rule.name)}/, count: 0
    assert_select "[data-rule-health-entry='failed']", text: /#{Regexp.escape(rule.name)}/, count: 0
  end

  test "the health report names a broader rule that stops both conflicting rules" do
    family = @user.family
    account = family.accounts.create!(name: "Health", balance: 1000, currency: "USD", accountable: Depository.new)
    create_transaction(date: Date.current, account: account, name: "Health check shop zq")
    stop = create_health_rule(family, "health check")
    stop.update!(stop_processing: true)
    create_health_rule(family, "health check shop zq", action: category_action(categories(:food_and_drink)))
    create_health_rule(family, "health check shop zq", action: category_action(categories(:income)))

    get health_rules_url, headers: { "Turbo-Frame" => "rule_health_report" }

    assert_select "[data-rule-health-entry='conflicts']", text: /No rule wins/ do
      assert_select "a[href='#{edit_rule_path(stop)}']"
    end
  end

  test "creating a rule identical to an existing one shows the similar rule instead of saving" do
    existing = create_similar_rule("Woolworths", "woolworths", category: groceries)

    assert_no_difference "Rule.count" do
      post rules_url, params: similar_rule_params("woolworths", category: groceries)
    end

    assert_response :unprocessable_entity
    assert_select "[data-similar-rule='#{existing.id}']", text: /Woolworths.*If transaction name like woolworths · Set transaction category to Similar groceries/m
  end

  test "save anyway creates the rule despite a similar one" do
    create_similar_rule("Woolworths", "woolworths", category: groceries)

    assert_difference "Rule.count", 1 do
      post rules_url, params: similar_rule_params("woolworths", category: groceries).merge(confirm_similar: "1")
    end

    assert_redirected_to confirm_rule_url(Rule.order(:created_at).last, reload_on_close: true)
  end

  test "creating an unrelated rule saves it without a notice" do
    create_similar_rule("Woolworths", "woolworths", category: groceries)

    assert_difference "Rule.count", 1 do
      post rules_url, params: similar_rule_params("hardware", category: dining)
    end

    assert_response :redirect
  end

  test "a rule with the same conditions but a different action is similar" do
    existing = create_similar_rule("Woolworths", "woolworths", category: groceries)

    assert_no_difference "Rule.count" do
      post rules_url, params: similar_rule_params("woolworths", category: dining)
    end

    assert_response :unprocessable_entity
    assert_select "[data-similar-rule='#{existing.id}']"

    # Same conditions, and no field in common: only the conditions make it similar.
    assert_no_difference "Rule.count" do
      post rules_url, params: similar_rule_params("woolworths", tags: [ tags(:one) ])
    end

    assert_response :unprocessable_entity
    assert_select "[data-similar-rule='#{existing.id}']"
    assert_select "[data-similar-rule='#{existing.id}'] [data-similar-rule-wins]", count: 0
  end

  test "a similar rule does not win over a new rule placed above it in a group" do
    group = @user.family.rule_groups.create!(name: "Shops")
    create_similar_rule("Grouped", "hardware", category: dining).update!(rule_group: group)
    below = create_similar_rule("Woolworths", "woolworths", category: groceries)
    params = similar_rule_params("woolworths", category: groceries)

    post rules_url, params: params

    assert_select "[data-similar-rule='#{below.id}'] [data-similar-rule-wins]"

    post rules_url, params: params.deep_merge(rule: { rule_group_id: group.id })

    assert_response :unprocessable_entity
    assert_select "[data-similar-rule='#{below.id}']"
    assert_select "[data-similar-rule='#{below.id}'] [data-similar-rule-wins]", count: 0
  end

  test "editing a rule until it repeats another shows the other, and save anyway saves it" do
    existing = create_similar_rule("Woolworths", "woolworths", category: groceries)
    edited = create_similar_rule("Hardware", "hardware", category: dining)
    params = edit_params(edited, "woolworths", category: groceries)

    patch rule_url(edited), params: params

    assert_response :unprocessable_entity
    assert_select "[data-similar-rule='#{existing.id}']"
    assert_equal "hardware", edited.conditions.first.reload.value

    patch rule_url(edited), params: params.merge(confirm_similar: "1")

    assert_redirected_to rules_url
    assert_equal "woolworths", edited.conditions.first.reload.value
  end

  test "an inactive similar rule is marked inactive, with no winner and no shared count" do
    create_transaction(name: "Woolworths")
    existing = create_similar_rule("Woolworths", "woolworths", category: groceries, active: false)

    post rules_url, params: similar_rule_params("woolworths", category: groceries)

    assert_response :unprocessable_entity
    assert_select "[data-similar-rule='#{existing.id}']", text: /inactive/ do
      assert_select "[data-similar-rule-wins]", count: 0
      assert_select "[data-similar-rule-shared]", count: 0
    end

    existing.update!(active: true)
    post rules_url, params: similar_rule_params("woolworths", category: groceries)

    assert_select "[data-similar-rule='#{existing.id}']" do
      assert_select "[data-similar-rule-wins]"
      assert_select "[data-similar-rule-shared]", text: /1 transaction/
    end
  end

  test "on an edit a similar rule wins only when it runs before the edited rule" do
    create_transaction(name: "Woolworths")
    above = create_similar_rule("Woolworths", "woolworths", category: groceries)
    edited = create_similar_rule("Woolworths dining", "woolworths", category: dining)
    Rule::Layout.new(@user.family).reorder!(@user.family.rules.ordered.map { |rule| "rule:#{rule.id}" }, user: @user)

    patch rule_url(edited), params: edit_params(edited, "woolworths", category: dining)

    assert_response :unprocessable_entity
    assert_select "[data-similar-rule='#{above.id}'] [data-similar-rule-wins]"

    keys = @user.family.rules.ordered.map { |rule| "rule:#{rule.id}" }
    keys.delete("rule:#{edited.id}")
    keys.insert(keys.index("rule:#{above.id}"), "rule:#{edited.id}")
    Rule::Layout.new(@user.family).reorder!(keys, user: @user)

    patch rule_url(edited), params: edit_params(edited, "woolworths", category: dining)

    assert_response :unprocessable_entity
    assert_select "[data-similar-rule='#{above.id}']"
    assert_select "[data-similar-rule='#{above.id}'] [data-similar-rule-wins]", count: 0
  end

  test "a similar rule above that stops processing wins although it sets no field the new rule sets" do
    create_transaction(name: "Woolworths")
    stop = @user.family.rules.create!(name: "Stop", resource_type: "transaction", active: true, stop_processing: true,
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "woolworths") ],
      actions: [ Rule::Action.new(action_type: "set_transaction_tags", value: [ tags(:one).id ]) ])

    post rules_url, params: similar_rule_params("woolworths", category: groceries)

    assert_response :unprocessable_entity
    assert_select "[data-similar-rule='#{stop.id}'] [data-similar-rule-wins]"
  end

  test "an inactive rule edited to repeat another shows it without a winner or shared count" do
    create_transaction(name: "Woolworths")
    existing = create_similar_rule("Woolworths", "woolworths", category: groceries)
    edited = create_similar_rule("Hardware", "hardware", category: dining, active: false)

    patch rule_url(edited), params: edit_params(edited, "woolworths", category: groceries)

    assert_response :unprocessable_entity
    assert_select "[data-similar-rule='#{existing.id}']" do
      assert_select "[data-similar-rule-wins]", count: 0
      assert_select "[data-similar-rule-shared]", count: 0
    end
  end

  test "the rules list labels a rule's action as the similar-rule notice does" do
    rule = create_similar_rule("Woolworths", "woolworths", category: groceries)

    get rules_url

    assert_select "##{ActionView::RecordIdentifier.dom_id(rule)}", text: /Set transaction category to Similar groceries/
  end

  test "switching a duplicate rule off from the list saves it" do
    create_similar_rule("Woolworths", "woolworths", category: groceries)
    duplicate = create_similar_rule("Woolworths again", "woolworths", category: groceries)

    patch rule_url(duplicate), params: { rule: { active: "0" } }

    assert_redirected_to rules_url
    assert_not duplicate.reload.active?
  end

  test "turning on apply immediately alone saves a duplicate rule, but an edit that sends it is still checked" do
    existing = create_similar_rule("Woolworths", "woolworths", category: groceries)
    duplicate = create_similar_rule("Woolworths again", "woolworths", category: groceries)

    patch rule_url(duplicate), params: { rule: { apply_immediately: "1" } }

    assert_redirected_to rules_url
    assert duplicate.reload.apply_immediately?

    edited = create_similar_rule("Hardware", "hardware", category: dining)
    params = edit_params(edited, "woolworths", category: groceries)
    params[:rule][:apply_immediately] = "1"

    patch rule_url(edited), params: params

    assert_response :unprocessable_entity
    assert_select "[data-similar-rule='#{existing.id}']"
    assert_not edited.reload.apply_immediately?
  end

  test "the shared count includes only matches in accounts the viewer can see" do
    other = @user.family.accounts.create!(owner: users(:family_member), name: "Other", balance: 1000, currency: "USD", accountable: Depository.new)
    create_transaction(account: other, name: "Woolworths Metro")
    create_transaction(name: "Woolworths")
    create_transaction(name: "Woolworths Metro")
    create_transaction(name: "Woolworths Metro Express")
    create_transaction(name: "Metro Express")
    existing = create_similar_rule("Woolworths", "woolworths", category: groceries)

    either = { condition_type: "compound", operator: "or", sub_conditions_attributes: {
      "0" => { condition_type: "transaction_name", operator: "like", value: "woolworths metro" },
      "1" => { condition_type: "transaction_name", operator: "like", value: "metro express" }
    } }
    post rules_url, params: similar_rule_params(nil, category: dining, conditions: { "0" => either })

    assert_response :unprocessable_entity
    assert_select "[data-similar-rule='#{existing.id}'] [data-similar-rule-shared]", text: /2 transactions/
  end

  test "the similar-rule warning preserves the selected category even if it was deleted" do
    conditions = { "0" => { condition_type: "transaction_category", operator: "=", value: groceries.id } }
    params = similar_rule_params(nil, category: dining, conditions: conditions)
    existing = @user.family.rules.create!(params[:rule])
    groceries.destroy!

    post rules_url, params: params

    assert_response :unprocessable_entity
    assert_select "[data-similar-rule='#{existing.id}']"
    assert_select "select[name='rule[conditions_attributes][0][value]'] option[selected][value=?]", groceries.id,
      text: I18n.t("rules.form.unavailable_selection")
  end

  test "the similar-rule warning keeps a new group's conditions in the form" do
    create_similar_rule("Woolworths", "woolworths", category: groceries)

    post rules_url, params: similar_rule_params(nil, category: groceries, conditions: { "0" => woolworths_or_metro_group })

    assert_response :unprocessable_entity
    assert_select "[data-similar-rule]"
    assert_new_group_conditions_rendered
  end

  test "an invalid rule keeps a new group's conditions in the form" do
    conditions = { "0" => woolworths_or_metro_group, "1" => { condition_type: "transaction_name", operator: "like", value: "" } }

    assert_no_difference "Rule.count" do
      post rules_url, params: similar_rule_params(nil, category: groceries, conditions: conditions)
    end

    assert_response :unprocessable_entity
    assert_new_group_conditions_rendered
  end

  test "the similar-rule warning keeps a removed condition and action removed" do
    create_similar_rule("Woolworths", "woolworths", category: groceries)
    edited = @user.family.rules.create!(name: "Woolworths over 10", resource_type: "transaction", active: true,
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "woolworths"),
                    Rule::Condition.new(condition_type: "transaction_amount", operator: ">", value: "10") ],
      actions: [ Rule::Action.new(action_type: "set_transaction_category", value: groceries.id),
                 Rule::Action.new(action_type: "set_transaction_tags", value: [ tags(:one).id ]) ])
    amount, tag_action = edited.conditions.find_by(condition_type: "transaction_amount"), edited.actions.find_by(action_type: "set_transaction_tags")

    patch rule_url(edited), params: { rule: {
      conditions_attributes: { "1" => { id: amount.id, _destroy: "1" } },
      actions_attributes: { "1" => { id: tag_action.id, _destroy: "1" } }
    } }

    assert_response :unprocessable_entity
    assert_select "[data-similar-rule]"
    assert_select "li.hidden input[name$='[_destroy]'][value='true']", count: 2
  end

  test "removing an unsupported action while adding a similar one saves rather than erroring" do
    create_similar_rule("Woolworths", "woolworths", category: groceries)
    edited = create_similar_rule("Woolworths imported", "woolworths", category: dining)
    unsupported = edited.actions.first
    unsupported.update_column(:action_type, "unknown_action")

    patch rule_url(edited), params: { rule: { actions_attributes: {
      "0" => { id: unsupported.id, _destroy: "1" },
      "1" => { action_type: "set_transaction_category", value: groceries.id }
    } } }

    assert_response :redirect
    assert_equal [ [ "set_transaction_category", groceries.id ] ], edited.reload.actions.map { |action| [ action.action_type, action.value ] }
  end

  test "a similar rule wins over a rule moved into a new group, which runs after it" do
    edited = create_similar_rule("Woolworths dining", "woolworths", category: dining)
    below = create_similar_rule("Woolworths", "woolworths", category: groceries)
    keys = @user.family.rules.ordered.map { |rule| "rule:#{rule.id}" } - [ "rule:#{edited.id}" ]
    Rule::Layout.new(@user.family).reorder!(keys.insert(keys.index("rule:#{below.id}"), "rule:#{edited.id}"), user: @user)
    params = edit_params(edited, "woolworths", category: dining)

    patch rule_url(edited), params: params

    assert_response :unprocessable_entity
    assert_select "[data-similar-rule='#{below.id}'] [data-similar-rule-wins]", count: 0

    patch rule_url(edited), params: params.deep_merge(rule: { new_rule_group_name: "Fresh food" })

    assert_response :unprocessable_entity
    assert_select "[data-similar-rule='#{below.id}'] [data-similar-rule-wins]"
  end

  test "editing a rule without changes saves it without a notice" do
    rule = create_similar_rule("Woolworths", "woolworths", category: groceries)

    patch rule_url(rule), params: edit_params(rule, "woolworths", category: groceries)

    assert_redirected_to rules_url
  end

  test "a narrower rule under a broader one that sets the same field shows the shared count" do
    create_transaction(name: "Woolworths Metro")
    create_transaction(name: "Woolworths")
    existing = create_similar_rule("Woolworths", "woolworths", category: groceries)

    post rules_url, params: similar_rule_params("woolworths metro", category: dining)

    assert_response :unprocessable_entity
    assert_select "[data-similar-rule='#{existing.id}'] [data-similar-rule-shared]", text: /1 transaction/
  end

  test "an exact name incompatible with a required prefix saves without a similar rule warning" do
    @user.family.rules.create!(resource_type: "transaction", active: true,
      conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "=", value: "Star Market") ],
      actions: [ category_action(groceries) ])
    conditions = {
      "0" => { condition_type: "transaction_name", operator: "starts_with", value: "Metro" },
      "1" => { condition_type: "transaction_name", operator: "like", value: "Market" }
    }

    assert_difference "Rule.count", 1 do
      post rules_url, params: similar_rule_params(nil, category: dining, conditions: conditions)
    end
    assert_response :redirect
  end

  test "a narrower rule that shares no transactions and sets another field is not similar" do
    create_similar_rule("Woolworths", "woolworths", category: groceries)

    assert_difference "Rule.count", 1 do
      post rules_url, params: similar_rule_params("woolworths metro", tags: [ tags(:one) ])
    end

    assert_response :redirect
  end

  test "reorder saves the new order" do
    family = @user.family
    second = family.rules.create!(resource_type: "transaction",
      actions: [ Rule::Action.new(action_type: "exclude_transaction") ])
    ordered_ids = family.rules.ordered.pluck(:id).reverse

    patch reorder_rules_url, params: { items: ordered_ids.map { |id| "rule:#{id}" } }, as: :json

    assert_response :no_content
    assert_equal ordered_ids, family.rules.ordered.pluck(:id)
    assert_equal second.id, ordered_ids.first
  end

  test "reorder rejects rules of another family" do
    family = @user.family
    other_rule = families(:empty).rules.create!(resource_type: "transaction",
      actions: [ Rule::Action.new(action_type: "exclude_transaction") ])
    before = family.rules.ordered.pluck(:id, :position)

    patch reorder_rules_url, params: { items: (family.rules.pluck(:id) + [ other_rule.id ]).map { |id| "rule:#{id}" } }, as: :json

    assert_response :unprocessable_entity
    assert_equal before, family.rules.ordered.pluck(:id, :position)
    assert_equal 1, other_rule.reload.position
  end

  test "a member can't swap two rules they don't manage" do
    family = @user.family
    first = family.rules.create!(resource_type: "transaction", user: @user, actions: [ Rule::Action.new(action_type: "exclude_transaction") ])
    second = family.rules.create!(resource_type: "transaction", user: @user, actions: [ Rule::Action.new(action_type: "exclude_transaction") ])
    keys = Rule::Layout.new(family).items.map(&:key)
    i, j = keys.index("rule:#{first.id}"), keys.index("rule:#{second.id}")
    keys[i], keys[j] = keys[j], keys[i]
    before = family.rules.ordered.pluck(:id, :position)
    sign_in users(:family_member)

    patch reorder_rules_url, params: { items: keys }, as: :json

    assert_response :forbidden
    assert_equal before, family.rules.ordered.pluck(:id, :position)
  end

  test "a member can move their own rule among rules they don't manage" do
    family = @user.family
    others = family.rules.create!(resource_type: "transaction", user: @user, actions: [ Rule::Action.new(action_type: "exclude_transaction") ])
    own = family.rules.create!(resource_type: "transaction", user: users(:family_member), actions: [ Rule::Action.new(action_type: "exclude_transaction") ])
    keys = Rule::Layout.new(family).items.map(&:key) - [ "rule:#{own.id}" ]
    keys.unshift("rule:#{own.id}")
    sign_in users(:family_member)

    patch reorder_rules_url, params: { items: keys }, as: :json

    assert_response :no_content
    assert_equal own, family.rules.ordered.first
    assert family.rules.ordered.ids.index(others.id).positive?
  end

  test "creates a rule in a new group" do
    assert_difference [ "Rule.count", "RuleGroup.count" ], 1 do
      post rules_url, params: { rule: {
        resource_type: "transaction",
        new_rule_group_name: "  Subscriptions ",
        conditions_attributes: { "0" => { condition_type: "transaction_name", operator: "like", value: "netflix" } },
        actions_attributes: { "0" => { action_type: "exclude_transaction" } }
      } }
    end

    assert_equal "Subscriptions", Rule.order(:created_at).last.rule_group.name
  end

  test "saves the rule again when its new group's insert hits the unique index" do
    family = @user.family
    conflicted = false
    # Inserts the same group right before the rule's own insert of it, as a
    # parallel request would. The rollback also removes this row, so the
    # retry creates the group; with a committed row it finds it instead.
    RuleGroup.any_instance.stubs(:assign_next_position).with do
      unless conflicted
        conflicted = true
        RuleGroup.insert!({ family_id: family.id, name: "Bills", position: 0 })
      end
      true
    end

    assert_difference "Rule.count", 1 do
      post rules_url, params: { rule: {
        resource_type: "transaction",
        new_rule_group_name: "Bills",
        conditions_attributes: { "0" => { condition_type: "transaction_name", operator: "like", value: "power" } },
        actions_attributes: { "0" => { action_type: "exclude_transaction" } }
      } }
    end

    assert conflicted
    assert_equal "Bills", Rule.order(:created_at).last.rule_group.name
  end

  test "shows the error of an invalid new group name" do
    rule = rules(:one)

    patch rule_url(rule), params: { rule: { new_rule_group_name: "x" * 101 } }

    assert_response :unprocessable_entity
    assert_nil rule.reload.rule_group_id
    assert_match "New group", response.body
  end

  test "rejects a group id that does not exist" do
    rule = rules(:one)

    patch rule_url(rule), params: { rule: { rule_group_id: SecureRandom.uuid } }

    assert_response :unprocessable_entity
    assert_nil rule.reload.rule_group_id
  end

  test "deleting all rules deletes their groups too" do
    family = @user.family
    family.rule_groups.create!(name: "Bills")

    delete destroy_all_rules_url

    assert_redirected_to rules_url
    assert_empty family.rules.reload
    assert_empty family.rule_groups.reload
  end

  test "rejects a group of another family" do
    rule = rules(:one)
    foreign_group = families(:empty).rule_groups.create!(name: "Foreign")

    patch rule_url(rule), params: { rule: { rule_group_id: foreign_group.id } }

    assert_response :unprocessable_entity
    assert_nil rule.reload.rule_group_id
  end

  test "can destroy conditions and actions while editing" do
    rule = rules(:one)

    assert_equal 1, rule.conditions.count
    assert_equal 1, rule.actions.count

    patch rule_url(rule), params: {
      rule: {
        conditions_attributes: {
          "0" => { id: rule.conditions.first.id, _destroy: true },
          "1" => {
            condition_type: "transaction_name",
            operator: "like",
            value: "new_condition"
          }
        },
        actions_attributes: {
          "0" => { id: rule.actions.first.id, _destroy: true },
          "1" => {
            action_type: "set_transaction_tags",
            value: tags(:one).id
          }
        }
      }
    }

    assert_redirected_to rules_url

    rule.reload

    assert_equal 1, rule.conditions.count
    assert_equal 1, rule.actions.count
  end

  test "can destroy rule" do
    rule = rules(:one)

    assert_difference [ "Rule.count", "Rule::Condition.count", "Rule::Action.count" ], -1 do
      delete rule_url(rule)
    end

    assert_redirected_to rules_url
  end

  test "index renders when rule has empty compound condition" do
    malformed_rule = @user.family.rules.build(resource_type: "transaction")
    malformed_rule.conditions.build(condition_type: "compound", operator: "and")
    malformed_rule.actions.build(action_type: "exclude_transaction")
    malformed_rule.save!

    get rules_url

    assert_response :success
    assert_includes response.body, I18n.t("rules.no_condition")
  end

  test "index uses next valid condition when first compound condition is empty" do
    rule = @user.family.rules.build(resource_type: "transaction")
    rule.conditions.build(condition_type: "compound", operator: "and")
    rule.conditions.build(condition_type: "transaction_name", operator: "like", value: "edge-case-name")
    rule.actions.build(action_type: "exclude_transaction")
    rule.save!

    get rules_url

    assert_response :success

    assert_select "##{ActionView::RecordIdentifier.dom_id(rule)}" do
      assert_select "span", text: /edge-case-name/
      assert_select "span", text: /#{Regexp.escape(I18n.t("rules.no_condition"))}/, count: 0
      assert_select "p", text: /and 1 more condition/, count: 0
    end
  end

  test "index shows blocked count in recent runs summary" do
    rule = rules(:one)
    RuleRun.create!(
      rule: rule,
      execution_type: "manual",
      status: "success",
      transactions_queued: 10,
      transactions_processed: 7,
      transactions_modified: 4,
      pending_jobs_count: 0,
      executed_at: Time.current
    )

    get rules_url

    assert_response :success
    assert_select "th", text: /Queued\s+Processed\s+Modified\s+Blocked/
    assert_select "td", text: "10 / 7 / 4 / 3"
  end

  test "index renders recent run execution types with design-system tones" do
    RuleRun.create!(rule: rules(:one), execution_type: "manual", status: "success", transactions_queued: 1,
                    transactions_processed: 1, transactions_modified: 1, pending_jobs_count: 0, executed_at: Time.current)
    RuleRun.create!(rule: rules(:one), execution_type: "scheduled", status: "success", transactions_queued: 1,
                    transactions_processed: 1, transactions_modified: 1, pending_jobs_count: 0, executed_at: 1.minute.ago)

    get rules_url

    assert_response :success
    assert_select "span.rounded-full[style*='--color-indigo-50']", text: I18n.t("rules.recent_runs.execution_types.manual")
    assert_select "span.rounded-full[style*='--color-violet-50']", text: I18n.t("rules.recent_runs.execution_types.scheduled")
    assert_no_match(/\bbg-(blue|purple)-50\b/, response.body)
  end

  # The confirmation screen used to hardcode :openai, so it quoted a provider
  # that would not run: an Anthropic install saw the OpenAI model, and an
  # install on Jev saw whichever LLM model happened to be configured.
  test "confirm names the model that will actually categorize" do
    rule = rules(:one)
    rule.actions.create!(action_type: "auto_categorize")
    use_ai_routes(categorize: %w[jev/jev-latest])

    get confirm_rule_url(rule)

    assert_response :success
    assert_match "jev-latest", response.body
  end

  test "confirm says an AI action will not run, and quotes no cost, when AI isn't set up" do
    rule = rules(:one)
    rule.actions.create!(action_type: "auto_categorize")
    rule.actions.create!(action_type: "auto_detect_merchants")
    use_no_ai

    get confirm_rule_url(rule)

    assert_response :success
    assert_match I18n.t("rules.ai_unavailable.title", features: "").strip, response.body
    assert_no_match I18n.t("rules.confirm.ai_cost_title"), response.body
  end

  test "confirm_all says an AI action will not run when AI isn't set up" do
    rules(:one).actions.create!(action_type: "auto_categorize")
    use_no_ai

    get confirm_all_rules_url

    assert_response :success
    assert_match I18n.t("rules.ai_unavailable.title", features: "").strip, response.body
    assert_no_match I18n.t("rules.apply_all.ai_cost_title"), response.body
  end

  test "confirm warns about an AI action in an active rule above, which runs first" do
    family = @user.family
    family.rules.destroy_all
    above = family.rules.create!(name: "Above", resource_type: "transaction", active: true, actions: [ Rule::Action.new(action_type: "auto_detect_merchants") ])
    rule = family.rules.create!(name: "Applied", resource_type: "transaction", active: true, actions: [ Rule::Action.new(action_type: "exclude_transaction") ])
    assert_equal [ above ], rule.active_rules_above.to_a
    use_no_ai

    get confirm_rule_url(rule)

    assert_match I18n.t("rules.ai_unavailable.title", features: "").strip, response.body
    assert_no_match I18n.t("rules.confirm.ai_cost_title"), response.body
  end

  test "confirm and confirm_all still open when a saved action has an unknown type" do
    rule = rules(:one)
    rule.actions.build(action_type: "removed_action").save!(validate: false)
    rule.actions.create!(action_type: "auto_categorize")
    use_no_ai

    get confirm_rule_url(rule)
    assert_response :success
    assert_match I18n.t("rules.ai_unavailable.title", features: "Categories"), response.body

    get confirm_all_rules_url
    assert_response :success
    assert_match I18n.t("rules.ai_unavailable.title", features: "Categories"), response.body
  end

  test "confirm names only the AI feature that will not run" do
    rule = rules(:one)
    rule.actions.create!(action_type: "auto_categorize")
    rule.actions.create!(action_type: "auto_detect_merchants")
    use_ai_routes(categorize: [])

    get confirm_rule_url(rule)

    assert_response :success
    assert_match I18n.t("rules.ai_unavailable.title", features: "Categories"), response.body
    assert_no_match "Merchants is unavailable", response.body
    assert_no_match I18n.t("rules.ai_unavailable.title", features: "Categories and Merchants"), response.body
  end

  test "confirm loads the action types of the rules above in one query" do
    family = @user.family
    family.rules.destroy_all
    build = ->(name) do
      family.rules.create!(name:, resource_type: "transaction", active: true, actions: [ Rule::Action.new(action_type: "exclude_transaction") ])
    end
    build.call("Above 1")
    rule = build.call("Applied")
    action_queries = ->(rule_to_confirm) do
      count = 0
      counter = ->(*, payload) { count += 1 if payload[:sql].match?(/FROM "rule_actions"/) }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { get confirm_rule_url(rule_to_confirm) }
      count
    end
    few = action_queries.call(rule)

    10.times { |i| build.call("More above #{i}") }
    rule = family.rules.create!(name: "Applied last", resource_type: "transaction", active: true, actions: [ Rule::Action.new(action_type: "exclude_transaction") ])

    assert_equal few, action_queries.call(rule)
  end

  test "confirm doesn't warn about an AI action that will run" do
    rule = rules(:one)
    rule.actions.create!(action_type: "auto_categorize")
    use_ai_routes

    get confirm_rule_url(rule)

    assert_no_match I18n.t("rules.ai_unavailable.title", features: "").strip, response.body
    assert_match I18n.t("rules.confirm.ai_cost_title"), response.body
  end

  test "confirm says the active rules above run first" do
    family = @user.family
    family.rules.destroy_all
    build = ->(name, active) do
      family.rules.create!(name: name, resource_type: "transaction", active: active,
        actions: [ Rule::Action.new(action_type: "exclude_transaction") ])
    end
    build.call("Active above", true)
    build.call("Inactive above", false)
    rule = build.call("Applied", true)
    build.call("Below", true)

    get confirm_rule_url(rule)
    assert_response :success
    assert_match I18n.t("rules.confirm.rules_above_notice", count: 1), response.body

    get confirm_rule_url(family.rules.find_by!(name: "Active above"))
    assert_response :success
    assert_no_match "run first", response.body
  end

  test "confirm does not name Jev when the categorize route doesn't list it" do
    rule = rules(:one)
    rule.actions.create!(action_type: "auto_categorize")
    use_ai_routes

    get confirm_rule_url(rule)

    assert_response :success
    assert_no_match "jev-latest", response.body
  end

  test "should get confirm_all" do
    get confirm_all_rules_url
    assert_response :success
  end

  test "update destroys a condition group marked for destruction with its sub-conditions" do
    rule = @user.family.rules.create!(
      name: "Grouped rule",
      resource_type: "transaction",
      conditions: [
        Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Groceries"),
        Rule::Condition.new(
          condition_type: "compound", operator: "or",
          sub_conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Coffee") ]
        )
      ],
      actions: [ Rule::Action.new(action_type: "exclude_transaction") ]
    )
    plain = rule.conditions.find_by!(condition_type: "transaction_name")
    group = rule.conditions.find_by!(condition_type: "compound")
    sub = group.sub_conditions.sole

    assert_difference -> { Rule::Condition.count }, -2 do
      patch rule_url(rule), params: {
        rule: {
          conditions_attributes: {
            "0" => { id: plain.id, condition_type: "transaction_name", operator: "like", value: "Groceries", _destroy: "false" },
            "1" => {
              id: group.id, condition_type: "compound", operator: "or", _destroy: "1",
              sub_conditions_attributes: {
                "0" => { id: sub.id, condition_type: "transaction_name", operator: "like", value: "Coffee", _destroy: "false" }
              }
            }
          }
        }
      }
    end

    assert_redirected_to rules_url
    assert_not Rule::Condition.exists?(group.id)
    assert_not Rule::Condition.exists?(sub.id)
    assert_equal [ plain.id ], rule.reload.conditions.pluck(:id)
  end

  test "update saves apply immediately" do
    rule = create_category_rule("Groceries")

    patch rule_url(rule), params: { rule: { apply_immediately: "1" } }

    assert rule.reload.apply_immediately?
  end

  test "apply_all enqueues job and redirects" do
    assert_enqueued_with(job: ApplyAllRulesJob) do
      post apply_all_rules_url
    end

    assert_redirected_to rules_url
  end

  test "a rule a member creates is theirs and changes only accounts they can write" do
    member = users(:family_member)
    writable = create_transaction(account: accounts(:depository), name: "SecretProbe one")
    unshared = create_transaction(account: accounts(:investment), name: "SecretProbe three")
    sign_in member

    post rules_url, params: { rule: {
      name: "Member rule", resource_type: "transaction",
      conditions_attributes: { "0" => { condition_type: "transaction_name", operator: "like", value: "SecretProbe" } },
      actions_attributes: { "0" => { action_type: "set_transaction_name", value: "Renamed" } }
    } }
    rule = @user.family.rules.find_by!(name: "Member rule")
    assert_equal member, rule.user

    perform_enqueued_jobs(only: RuleJob) { post apply_rule_url(rule) }

    assert_equal "Renamed", writable.reload.name
    assert_equal "SecretProbe three", unshared.reload.name
  end

  test "a member can't change, run or delete a rule they don't own" do
    rule = @user.family.rules.create!(resource_type: "transaction", name: "Admin rule", user: @user, actions_attributes: [ { action_type: "exclude_transaction" } ])
    sign_in users(:family_member)

    patch rule_url(rule), params: { rule: { active: "1", name: "Changed" } }
    assert_no_enqueued_jobs(only: RuleJob) { post apply_rule_url(rule) }
    delete rule_url(rule)

    assert_equal I18n.t("rules.not_manageable"), flash[:alert]
    rule.reload
    assert_equal "Admin rule", rule.name
    assert_not rule.active?
  end

  test "only an admin can set a rule's owner" do
    rule = @user.family.rules.create!(resource_type: "transaction", name: "Owned", user: users(:family_member), actions_attributes: [ { action_type: "exclude_transaction" } ])

    sign_in users(:family_member)
    patch rule_url(rule), params: { rule: { user_id: @user.id, name: "Mine" } }
    rule.reload
    assert_equal "Mine", rule.name
    assert_equal users(:family_member), rule.user

    sign_in @user
    patch rule_url(rule), params: { rule: { user_id: @user.id } }
    assert_equal @user, rule.reload.user
  end

  test "only an admin can run or delete every rule" do
    sign_in users(:family_member)

    assert_no_enqueued_jobs(only: ApplyAllRulesJob) { post apply_all_rules_url }
    assert_no_difference("Rule.count") { delete destroy_all_rules_url }
  end

  test "the rules list says whose accounts a member's rule changes" do
    @user.family.rules.create!(resource_type: "transaction", user: users(:family_member), actions_attributes: [ { action_type: "exclude_transaction" } ])

    get rules_url

    assert_includes response.body, ERB::Util.html_escape(I18n.t("rules.rule.restricted_to", name: users(:family_member).display_name))
  end

  test "guest cannot create rule" do
    sign_in family_guest

    assert_no_difference "Rule.count" do
      post rules_url, params: { rule: { name: "Guest Rule", resource_type: "transaction" } }
    end

    assert_redirected_to accounts_url
  end

  test "guest cannot apply rule" do
    # Keep the fixture sync on yesterday to cover runs that cross midnight.
    families(:dylan_family).syncs.update_all(created_at: 1.day.ago)
    sign_in family_guest
    rule = rules(:one)

    assert_no_enqueued_jobs do
      post apply_rule_url(rule)
    end

    assert_redirected_to accounts_url
    assert_not rule.reload.active?
  end

  test "switching on an email rule records its baseline before queuing the run" do
    rule = email_rule_for(@user.family)

    assert_difference -> { NotificationDelivery.where(rule: rule).count }, 1 do
      assert_enqueued_with(job: RuleJob) { post apply_rule_url(rule) }
    end

    assert rule.reload.active?
  end

  test "apply leaves an email rule off and queues nothing when its baseline times out" do
    rule = email_rule_for(@user.family)
    Rule::SafeRegex.stubs(:with_timeout).raises(Rule::SafeRegex::TimeoutError)

    assert_no_enqueued_jobs(only: RuleJob) { post apply_rule_url(rule) }

    assert_redirected_to rules_url
    assert_equal I18n.t("rules.notification_baseline_timed_out"), flash[:alert]
    assert_nil flash[:notice]
    assert_not rule.reload.active?
  end

  test "the active toggle leaves an email rule off and says why when its baseline times out" do
    rule = email_rule_for(@user.family)
    Rule::SafeRegex.stubs(:with_timeout).raises(Rule::SafeRegex::TimeoutError)

    patch rule_url(rule), params: { rule: { active: "1" } }, as: :turbo_stream

    assert_response :success
    assert_equal I18n.t("rules.notification_baseline_timed_out"), flash[:alert]
    assert_nil flash[:notice]
    assert_not rule.reload.active?
  end

  # Rule::Action takes an email action's baseline in its commit callback, after
  # the update has saved. When that query times out the rule is switched off,
  # and the update must say so rather than report success.
  test "changing an action to an email action says the rule was switched off when its baseline times out" do
    rule = active_rule_without_email_for(@user.family)
    action = rule.actions.first
    Rule::SafeRegex.stubs(:with_timeout).raises(Rule::SafeRegex::TimeoutError)

    patch rule_url(rule), params: { rule: { actions_attributes: { "0" => { id: action.id, action_type: "send_email_notification" } } } }

    assert_equal I18n.t("rules.notification_baseline_timed_out"), flash[:alert]
    assert_nil flash[:notice]
    assert_equal "send_email_notification", action.reload.action_type
    assert_not rule.reload.active?
  end

  test "changing an action to an email action keeps the rule on and reports success when its baseline is recorded" do
    rule = active_rule_without_email_for(@user.family)
    action = rule.actions.first

    assert_difference -> { NotificationDelivery.where(rule: rule).count }, 1 do
      patch rule_url(rule), params: { rule: { actions_attributes: { "0" => { id: action.id, action_type: "send_email_notification" } } } }
    end

    assert_equal I18n.t("rules.update.success"), flash[:notice]
    assert_nil flash[:alert]
    assert rule.reload.active?
  end

  test "the active toggle switches an email rule on when its baseline is recorded" do
    rule = email_rule_for(@user.family)

    assert_difference -> { NotificationDelivery.where(rule: rule).count }, 1 do
      patch rule_url(rule), params: { rule: { active: "1" } }, as: :turbo_stream
    end

    assert_equal I18n.t("rules.update.success"), flash[:notice]
    assert_nil flash[:alert]
    assert rule.reload.active?
  end

  test "member can create rule" do
    sign_in users(:family_member)

    assert_difference "Rule.count", 1 do
      post rules_url, params: {
        rule: {
          name: "Member Rule",
          resource_type: "transaction",
          actions_attributes: {
            "0" => {
              action_type: "set_transaction_category",
              value: categories(:food_and_drink).id } } } }
    end

    assert_redirected_to confirm_rule_path(Rule.order(:created_at).last, reload_on_close: true)
  end

  test "clear_ai_cache enqueues job and records the request in the debug log" do
    assert_enqueued_with(job: ClearAiCacheJob, args: [ @user.family ]) do
      post clear_ai_cache_rules_url
    end

    assert_redirected_to rules_url

    entry = DebugLogEntry.where(category: ClearAiCacheJob::DEBUG_CATEGORY, level: "info").sole
    assert_equal "AI cache reset requested from the rules page", entry.message
    assert_equal @user, entry.user
    assert_equal @user.family, entry.family
  end

  test "clear_ai_cache records an error when the job cannot be enqueued" do
    ClearAiCacheJob.expects(:perform_later).with(@user.family).raises(StandardError, "queue is down")

    assert_raises(StandardError) { post clear_ai_cache_rules_url }

    entry = DebugLogEntry.where(category: ClearAiCacheJob::DEBUG_CATEGORY, level: "error").sole
    assert_match "AI cache reset could not be enqueued", entry.message
    assert_equal "StandardError", entry.metadata["error_class"]
  end

  # perform_later swallows ActiveJob::EnqueueError into a false return instead of
  # raising it, which would otherwise log the reset as requested and redirect
  # with a success notice while nothing was queued.
  test "clear_ai_cache records an error when the job is silently not enqueued" do
    ClearAiCacheJob.stubs(:perform_later).with(@user.family).returns(false)

    assert_raises(ActiveJob::EnqueueError) { post clear_ai_cache_rules_url }

    entry = DebugLogEntry.where(category: ClearAiCacheJob::DEBUG_CATEGORY, level: "error").sole
    assert_match "AI cache reset could not be enqueued", entry.message
    assert_equal "ActiveJob::EnqueueError", entry.metadata["error_class"]
    assert_empty DebugLogEntry.where(category: ClearAiCacheJob::DEBUG_CATEGORY, level: "info")
  end

  # When the adapter reports the failure, the yielded job carries the underlying
  # cause — the detail an operator actually needs. The fallback above can only
  # say that nothing was queued.
  test "clear_ai_cache surfaces the queue adapter's error when the job carries one" do
    failed_job = ClearAiCacheJob.new(@user.family)
    failed_job.enqueue_error = ActiveJob::EnqueueError.new("connection refused")
    ClearAiCacheJob.stubs(:perform_later).with(@user.family).yields(failed_job).returns(false)

    error = assert_raises(ActiveJob::EnqueueError) { post clear_ai_cache_rules_url }
    assert_equal "connection refused", error.message

    entry = DebugLogEntry.where(category: ClearAiCacheJob::DEBUG_CATEGORY, level: "error").sole
    assert_match "connection refused", entry.message
    assert_equal "connection refused", entry.metadata["error_message"]
  end

  test "rejects a null byte in a condition instead of returning a server error" do
    assert_no_difference "Rule.count" do
      post rules_url, params: {
        rule: {
          resource_type: "transaction",
          conditions_attributes: {
            "0" => { condition_type: "transaction_name", operator: "like", value: "cof\0fee" }
          },
          actions_attributes: {
            "0" => { action_type: "exclude_transaction" }
          }
        }
      }
    end

    assert_response :unprocessable_entity
    assert_select "p.text-destructive", text: /Conditions value is invalid/
  end

  test "rejects a null byte when updating an action" do
    rule = rules(:one)
    action = rule.actions.first

    patch rule_url(rule), params: {
      rule: {
        actions_attributes: {
          "0" => { id: action.id, action_type: "set_transaction_name", value: "bad\0value" }
        }
      }
    }

    assert_response :unprocessable_entity
    assert_equal action.value, action.reload.value
  end

  test "rejects a null byte in the condition operator" do
    assert_no_difference "Rule.count" do
      post rules_url, params: {
        rule: {
          resource_type: "transaction",
          conditions_attributes: {
            "0" => { condition_type: "transaction_name", operator: "like\0", value: "coffee" }
          },
          actions_attributes: { "0" => { action_type: "exclude_transaction" } }
        }
      }
    end

    assert_response :unprocessable_entity
    assert_equal "text/plain", response.media_type
    assert_match(/operator is invalid/i, response.body)
  end

  test "rejects a null byte in a nested condition operator" do
    assert_no_difference "Rule.count" do
      post rules_url, params: {
        rule: {
          resource_type: "transaction",
          conditions_attributes: {
            "0" => {
              condition_type: "compound", operator: "and",
              sub_conditions_attributes: {
                "0" => { condition_type: "transaction_name", operator: "like\0", value: "coffee" }
              }
            }
          },
          actions_attributes: { "0" => { action_type: "exclude_transaction" } }
        }
      }
    end

    assert_response :unprocessable_entity
    assert_equal "text/plain", response.media_type
    assert_match(/operator is invalid/i, response.body)
  end

  test "rejects a null byte in the condition type without selecting a different type" do
    post rules_url, params: {
      rule: {
        resource_type: "transaction",
        conditions_attributes: {
          "0" => { condition_type: "transaction_name\0", operator: "like", value: "coffee" }
        },
        actions_attributes: { "0" => { action_type: "exclude_transaction" } }
      }
    }

    assert_response :unprocessable_entity
    assert_equal "text/plain", response.media_type
    assert_match(/condition type is invalid/i, response.body)
  end

  test "rejects a null byte in the action type without failing to render" do
    assert_no_difference "Rule.count" do
      post rules_url, params: {
        rule: {
          resource_type: "transaction",
          actions_attributes: { "0" => { action_type: "exclude_transaction\0" } }
        }
      }
    end

    assert_response :unprocessable_entity
    assert_equal "text/plain", response.media_type
    assert_match(/action type is invalid/i, response.body)
  end

  test "rejects a null byte when updating the action type" do
    rule = rules(:one)
    action = rule.actions.first
    original_type = action.action_type

    patch rule_url(rule), params: {
      rule: { actions_attributes: { "0" => { id: action.id, action_type: "#{original_type}\0" } } }
    }

    assert_response :unprocessable_entity
    assert_equal "text/plain", response.media_type
    assert_match(/action type is invalid/i, response.body)
    assert_equal original_type, action.reload.action_type
  end

  test "rejects a null byte in the resource type without failing to render" do
    assert_no_difference "Rule.count" do
      post rules_url, params: {
        rule: {
          resource_type: "transaction\0",
          actions_attributes: { "0" => { action_type: "exclude_transaction" } }
        }
      }
    end

    assert_response :unprocessable_entity
    assert_equal "text/plain", response.media_type
    assert_match(/resource type is invalid/i, response.body)
  end

  # The edit form resubmits every condition and action id with its current
  # values, so these tests submit exactly what the rendered form holds (read back
  # from the edit page) rather than a hand-picked subset.
  test "editing an email rule's condition through the form does not email existing matches" do
    rule, tea = email_rule_with_baseline

    fields = edit_form_fields(rule)
    condition_value = fields.keys.find { |name| name.match?(/\Arule\[conditions_attributes\]\[\d+\]\[value\]\z/) }
    assert_equal "coffee", fields[condition_value]
    patch rule_url(rule), params: fields.merge(condition_value => "house")
    assert_redirected_to rules_url

    emailed = emailed_ids(rule) { perform_enqueued_jobs(only: RuleJob) { post apply_rule_url(rule) } }

    assert_equal [], emailed
    assert_includes NotificationDelivery.where(rule: rule).pluck(:transaction_id), tea.id
  end

  test "saving the form with unchanged conditions does not re-seed" do
    rule, _tea = email_rule_with_baseline
    coffee_bar = Entry.create!(account: @baseline_account, name: "Coffee bar", date: Date.current, amount: 5, currency: "USD", entryable: Transaction.new).transaction

    assert_no_difference -> { NotificationDelivery.where(rule: rule).count } do
      patch rule_url(rule), params: edit_form_fields(rule)
    end
    assert_redirected_to rules_url

    emailed = emailed_ids(rule) { perform_enqueued_jobs(only: RuleJob) { post apply_rule_url(rule) } }

    assert_equal [ coffee_bar.id ], emailed, "a match that arrived since the last run is still emailed"
  end

  private
    def create_category_rule(name)
      @user.family.rules.create!(
        name: name, resource_type: "transaction", active: true,
        conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: entries(:transaction).name) ],
        actions: [ Rule::Action.new(action_type: "set_transaction_category", value: categories(:food_and_drink).id) ]
      )
    end

    # A regex condition, so a stubbed timeout reaches the baseline query, and one
    # matching transaction, so a recorded baseline is visible as a delivery.
    # An active regex rule with one match and no email action yet.
    def active_rule_without_email_for(family)
      account = family.accounts.create!(name: "Baseline", balance: 1000, currency: "USD", accountable: Depository.new)
      create_transaction(date: Date.current, account: account, name: "Baseline match zq")

      Rule.create!(
        family: family, resource_type: "transaction", active: true,
        conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "matches_regex", value: "baseline match zq") ],
        actions: [ Rule::Action.new(action_type: "exclude_transaction") ]
      )
    end

    # An inactive email rule with one match that arrived after the rule was
    # created, so only switching it on records that match as delivered. (Creating
    # an email action records the matches it already has.)
    def email_rule_for(family)
      account = family.accounts.create!(name: "Baseline", balance: 1000, currency: "USD", accountable: Depository.new)
      rule = Rule.create!(
        family: family, resource_type: "transaction", active: false,
        conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "matches_regex", value: "baseline match zq") ],
        actions: [ Rule::Action.new(action_type: "send_email_notification") ]
      )
      create_transaction(date: Date.current, account: account, name: "Baseline match zq")
      rule
    end

    # An active email rule matching "Coffee shop", with its baseline taken, and a
    # "Tea house" transaction it does not match yet.
    def email_rule_with_baseline
      family = @user.family
      @baseline_account = family.accounts.create!(name: "Baseline test", balance: 1000, currency: "USD", accountable: Depository.new)
      Entry.create!(account: @baseline_account, name: "Coffee shop", date: 90.days.ago.to_date, amount: 10, currency: "USD", entryable: Transaction.new)
      tea = Entry.create!(account: @baseline_account, name: "Tea house", date: 60.days.ago.to_date, amount: 20, currency: "USD", entryable: Transaction.new).transaction

      rule = family.rules.create!(
        resource_type: "transaction",
        active: true,
        conditions_attributes: [ { condition_type: "transaction_name", operator: "like", value: "coffee" } ],
        actions_attributes: [ { action_type: "send_email_notification" } ]
      )
      # Rule::Action's create-time seed does not run today (its after_update_commit
      # names the same method and replaces it), so take that baseline here.
      rule.actions.first.send(:seed_notification_baseline)

      [ rule, tea ]
    end

    # The name/value pairs the browser would submit from the rule's edit form:
    # every input and select outside the Stimulus <template>s, checked radios
    # only, and a select's selected option.
    def edit_form_fields(rule)
      get edit_rule_url(rule)
      assert_response :success

      form = Nokogiri::HTML(response.body).at_css("form[action='#{rule_path(rule)}']")
      form.css("input, select").each_with_object({}) do |field, fields|
        next if field.ancestors("template").any? || field["name"].blank?
        next if %w[_method authenticity_token commit].include?(field["name"])
        next if field["type"] == "radio" && !field.has_attribute?("checked")

        fields[field["name"]] = if field.name == "select"
          (field.at_css("option[selected]") || field.at_css("option"))&.[]("value")
        else
          field["value"].to_s
        end
      end
    end

    def emailed_ids(rule)
      before = enqueued_jobs.size
      yield
      enqueued_jobs.drop(before)
        .select { |job| job[:job] == RuleEmailNotificationJob }
        .map { |job| ActiveJob::Arguments.deserialize(job[:args]) }
        .select { |rule_id, _| rule_id == rule.id }
        .flat_map(&:second)
        .sort
    end

    def create_health_rule(family, text, action: Rule::Action.new(action_type: "exclude_transaction"))
      family.rules.create!(resource_type: "transaction", active: true, name: "Rule #{SecureRandom.hex(3)}",
        conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: text) ],
        actions: [ action ])
    end

    def category_action(category)
      Rule::Action.new(action_type: "set_transaction_category", value: category.id)
    end

    def groceries
      @groceries ||= @user.family.categories.create!(name: "Similar groceries")
    end

    def dining
      @dining ||= @user.family.categories.create!(name: "Similar dining")
    end

    def create_similar_rule(name, value, category:, active: true)
      @user.family.rules.create!(name: name, resource_type: "transaction", active: active,
        conditions: [ Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: value) ],
        actions: [ Rule::Action.new(action_type: "set_transaction_category", value: category.id) ])
    end

    def similar_rule_params(value, category: nil, tags: nil, conditions: nil)
      actions = {}
      actions["0"] = { action_type: "set_transaction_category", value: category.id } if category
      actions["1"] = { action_type: "set_transaction_tags", value: tags.map(&:id) } if tags
      { rule: { resource_type: "transaction",
                conditions_attributes: conditions || { "0" => { condition_type: "transaction_name", operator: "like", value: value } },
                actions_attributes: actions } }
    end

    def woolworths_or_metro_group
      { condition_type: "compound", operator: "or", sub_conditions_attributes: {
        "0" => { condition_type: "transaction_name", operator: "like", value: "woolworths" },
        "1" => { condition_type: "transaction_name", operator: "like", value: "metro express" }
      } }
    end

    def assert_new_group_conditions_rendered
      assert_select "input[name='rule[conditions_attributes][0][sub_conditions_attributes][0][value]'][value='woolworths']"
      assert_select "input[name='rule[conditions_attributes][0][sub_conditions_attributes][1][value]'][value='metro express']"
      assert_select "[name^='rule[conditions_attributes][0][sub_conditions_attributes][2]']", count: 0
    end

    def edit_params(rule, value, category:)
      { rule: { conditions_attributes: { "0" => { id: rule.conditions.first.id, condition_type: "transaction_name", operator: "like", value: value } },
                actions_attributes: { "0" => { id: rule.actions.first.id, action_type: "set_transaction_category", value: category.id } } } }
    end
end
