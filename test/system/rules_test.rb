require "application_system_test_case"

class RulesTest < ApplicationSystemTestCase
  setup do
    sign_in @user = users(:family_admin)
  end

  test "shows queued processed modified and blocked counts for recent rule runs" do
    rule = @user.family.rules.create!(
      name: "Whole Foods Testing",
      resource_type: "transaction",
      effective_date: 1.year.ago.to_date,
      conditions: [
        Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Whole Foods")
      ],
      actions: [
        Rule::Action.new(action_type: "set_transaction_category", value: categories(:food_and_drink).id)
      ]
    )

    rule.rule_runs.create!(
      rule_name: rule.name,
      execution_type: "manual",
      status: "success",
      transactions_queued: 20,
      transactions_processed: 20,
      transactions_modified: 10,
      pending_jobs_count: 0,
      executed_at: Time.current
    )

    visit rules_path

    assert_selector "th", text: /queued\s+processed\s+modified\s+blocked/i
    assert_selector "td", text: "20 / 20 / 10 / 10"
  end

  test "reorders rules with the keyboard" do
    family = @user.family
    family.rules.destroy_all
    first = family.rules.create!(name: "First rule", resource_type: "transaction",
      actions: [ Rule::Action.new(action_type: "exclude_transaction") ])
    second = family.rules.create!(name: "Second rule", resource_type: "transaction",
      actions: [ Rule::Action.new(action_type: "exclude_transaction") ])

    visit rules_path

    grip = find("[data-sortable-list-id='rule:#{first.id}'] button[data-action*='handleKeyDown']")
    grip.send_keys(:enter)
    grip.send_keys(:arrow_down)
    grip.send_keys(:enter)

    assert_selector "[data-sortable-list-target='item']:first-child[data-sortable-list-id='rule:#{second.id}']"
    # The order is saved by a fetch Capybara cannot wait on, so poll for it.
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + Capybara.default_max_wait_time
    sleep 0.05 until family.rules.ordered.pluck(:id) == [ second.id, first.id ] ||
      Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    assert_equal [ second.id, first.id ], family.rules.ordered.pluck(:id)
  end

  test "rules page renders gracefully when a condition has an unsupported condition_type" do
    @user.update!(locale: "de")
    rule = @user.family.rules.create!(
      name: "Legacy bad rule",
      resource_type: "transaction",
      conditions: [
        Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "x")
      ],
      actions: [
        Rule::Action.new(action_type: "set_transaction_category", value: categories(:food_and_drink).id)
      ]
    )

    # Simulate a legacy row written before the inclusion validation existed.
    rule.conditions.first.update_columns(condition_type: "name")

    visit rules_path

    assert_selector "h3", text: "Legacy bad rule"
    assert_text "Nicht unterstützt (name)"
  end

  test "fixed split summary follows edits to the exact amount condition" do
    rule = @user.family.rules.create!(
      name: "Fixed split",
      resource_type: "transaction",
      conditions: [
        Rule::Condition.new(condition_type: "transaction_amount", operator: "=", value: "100")
      ],
      actions: [
        Rule::Action.new(
          action_type: "split_transaction",
          value: {
            splits: [
              { type: "fixed", name: "A", share: "70" },
              { type: "fixed", name: "B", share: "30" }
            ]
          }.to_json
        )
      ]
    )

    visit edit_rule_path(rule)

    within "dialog" do
      summary = find("[data-rule--split-action-target='summary']")
      assert_selector "[data-rule--split-action-target='summary'].text-success", text: "100.00 / 100.00"

      find("[data-rules-target='conditionsList'] input[name$='[value]']").fill_in(with: "120")

      assert_selector "[data-rule--split-action-target='summary'].text-destructive", text: "100.00 / 120.00"
      assert_no_selector "[data-rule--split-action-target='summary'].text-success"
      assert_equal "100.00 / 120.00", summary.text
    end
  end

  test "fixed split summary ignores an exact amount inside a removed group" do
    rule = @user.family.rules.create!(
      name: "Grouped fixed split",
      resource_type: "transaction",
      conditions: [
        Rule::Condition.new(
          condition_type: "compound", operator: "and",
          sub_conditions: [ Rule::Condition.new(condition_type: "transaction_amount", operator: "=", value: "100") ]
        )
      ],
      actions: [
        Rule::Action.new(
          action_type: "split_transaction",
          value: {
            splits: [
              { type: "fixed", name: "A", share: "70" },
              { type: "fixed", name: "B", share: "30" }
            ]
          }.to_json
        )
      ]
    )

    visit edit_rule_path(rule)

    within "dialog" do
      assert_selector "[data-rule--split-action-target='summary'].text-success", text: "100.00 / 100.00"

      condition_group_row.find(:xpath, "./div/button").click

      assert_no_selector "[data-rule--split-action-target='summary'].text-success"
      assert_equal "100.00", find("[data-rule--split-action-target='summary']").text
    end
  end

  test "split rows save category, merchant and tags picked in the rule form" do
    merchant = @user.family.merchants.create!(name: "Split Landlord")
    rule = @user.family.rules.create!(
      name: "Percentage split",
      resource_type: "transaction",
      conditions: [
        Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "rent")
      ],
      actions: [
        Rule::Action.new(
          action_type: "split_transaction",
          value: {
            splits: [
              { type: "percentage", name: "Mine", share: "50" },
              { type: "percentage", name: "Theirs", share: "50" }
            ]
          }.to_json
        )
      ]
    )

    visit edit_rule_path(rule)

    within "dialog" do
      first_row = all("[data-rule--split-action-target='row']", minimum: 2).first

      within first_row do
        find("select[aria-label='Split category']").select(categories(:food_and_drink).name)
        find("select[aria-label='Split merchant']").select(merchant.name)
        find("button[aria-label='Split tags']").click
        find("[role='option'][data-tag-name='#{tags(:one).name}']").click
        # Wait for the picked tag to land in the trigger, then close the menu so it can't sit
        # over the submit button on a slower runner.
        find("[data-tag-select-target='selectionContainer']", text: tags(:one).name)
        find("button[aria-label='Split tags']").click
        assert_no_selector "[data-tag-select-target='menu']", visible: true
      end

      click_button "Update Rule"
    end

    assert_text "Rule updated", wait: 10

    mine = JSON.parse(rule.reload.actions.sole.value)["splits"].first
    assert_equal categories(:food_and_drink).id, mine["category_id"]
    assert_equal merchant.id, mine["merchant_id"]
    assert_equal [ tags(:one).id ], mine["tag_ids"]
  end

  test "creates a transaction rule through the modal with dynamically added condition and action" do
    visit new_rule_path(resource_type: "transaction")

    within "dialog" do
      click_on "Add condition"
      find("[data-rules-target='conditionsList'] input[name$='[value]']").fill_in(with: "Coffee")
      click_on "Add action"
      within("[data-rules-target='actionsList']") { pick_category(categories(:food_and_drink).name) }
      click_on "Create Rule"
    end

    # A successful create lands on the confirmation dialog; before the
    # nested-attribute keys were numeric, the submit failed validation with
    # "must have at least one action" because strong params dropped the rows.
    assert_text "Confirm changes"

    rule = Rule.order(:created_at).last
    assert_equal "transaction_name", rule.conditions.first.condition_type
    assert_equal "Coffee", rule.conditions.first.value
    assert_equal "set_transaction_category", rule.actions.first.action_type
    assert_equal categories(:food_and_drink).id, rule.actions.first.value
  end

  test "picks category and merchant in the rule form with the transaction form's searchable pickers" do
    merchant = @user.family.merchants.create!(name: "Corner Bakery", type: "FamilyMerchant")
    subcategory = categories(:subcategory)

    visit new_rule_path(resource_type: "transaction")

    within "dialog" do
      click_on "Add condition"
      within "[data-rules-target='conditionsList']" do
        find("select[name$='[condition_type]'] option[value='transaction_category']").select_option
        pick_category(subcategory.name)

        # Back to a text condition and again to a picker: each field replaces the last.
        find("select[name$='[condition_type]'] option[value='transaction_name']").select_option
        assert_no_selector "[data-rule-value-picker]"
        find("select[name$='[condition_type]'] option[value='transaction_category']").select_option
        pick_category(subcategory.name)
      end

      click_on "Add action"
      within "[data-rules-target='actionsList']" do
        find("select[name$='[action_type]'] option[value='set_transaction_merchant']").select_option
        find("[data-rule-value-picker='merchant'] button[data-merchant-select-target='button']").click
        find("input[data-merchant-select-target='search']").fill_in(with: "bakery")
        find("[data-merchant-select-target='option'][data-merchant-name='#{merchant.name}']").click
      end

      click_on "Create Rule"
    end

    assert_text "Confirm changes"

    rule = Rule.order(:created_at).last
    condition = rule.conditions.sole
    assert_equal [ "transaction_category", subcategory.id ], [ condition.condition_type, condition.value ]
    action = rule.actions.sole
    assert_equal [ "set_transaction_merchant", merchant.id ], [ action.action_type, action.value ]
  end

  test "moves a group with its rules and the rules inside it with the keyboard" do
    family = @user.family
    family.rules.destroy_all
    loose = create_exclude_rule("Loose rule")
    group = family.rule_groups.create!(name: "Food")
    first_in_group = create_exclude_rule("First in group", group: group)
    second_in_group = create_exclude_rule("Second in group", group: group)

    visit rules_path

    group_grip = find("[data-sortable-list-id='group:#{group.id}'] summary button[data-action*='handleKeyDown']")
    group_grip.send_keys(:enter)
    group_grip.send_keys(:arrow_up)
    group_grip.send_keys(:enter)
    wait_for_order(family, [ first_in_group.id, second_in_group.id, loose.id ])

    rule_grip = find("[data-sortable-list-id='#{second_in_group.id}'] button[data-action*='handleKeyDown']")
    rule_grip.send_keys(:enter)
    rule_grip.send_keys(:arrow_up)
    rule_grip.send_keys(:enter)
    wait_for_order(family, [ second_in_group.id, first_in_group.id, loose.id ])
  end

  test "drags a group past a rule and a rule inside its group with the mouse" do
    family = @user.family
    family.rules.destroy_all
    group = family.rule_groups.create!(name: "Food")
    first_in_group = create_exclude_rule("First in group", group: group)
    second_in_group = create_exclude_rule("Second in group", group: group)
    loose = create_exclude_rule("Loose rule")

    visit rules_path

    drag("[data-sortable-list-id='group:#{group.id}']", onto: "[data-sortable-list-id='rule:#{loose.id}']", side: :bottom)
    wait_for_order(family, [ loose.id, first_in_group.id, second_in_group.id ])

    # The drag starts on a rule of the nested list; only that list moves it.
    drag("[data-sortable-list-id='#{second_in_group.id}']", onto: "[data-sortable-list-id='#{first_in_group.id}']", side: :top)
    wait_for_order(family, [ loose.id, second_in_group.id, first_in_group.id ])
  end

  test "searches and filters rules and turns sorting off meanwhile" do
    family = @user.family
    family.rules.destroy_all
    group = family.rule_groups.create!(name: "Housing")
    groceries = create_exclude_rule("Groceries", active: false)
    rent = create_exclude_rule("Rent", group: group)

    visit rules_path
    find("input[name='q']").fill_in(with: "rent")

    assert_selector "[data-sortable-list-id='#{rent.id}']"
    assert_no_selector "[data-sortable-list-id='rule:#{groceries.id}']"
    assert_text "Sorting is off while a search or filter is active"
    assert_selector "[data-sortable-list-id='#{rent.id}'][draggable='false'] button[data-action*='handleKeyDown']:disabled", visible: :all
    assert_current_path(/q=rent/)

    click_on "Filter"
    click_on "Reset"
    assert_no_current_path(/q=rent/)
    click_on "Filter"
    within("#rule-filters-menu") do
      click_on "Status"
      choose "Inactive"
      click_on "Done"
    end

    assert_selector "[data-sortable-list-id='rule:#{groceries.id}']"
    assert_no_selector "[data-sortable-list-id='group:#{group.id}']"
    assert_current_path(/status=inactive/)

    within("[data-rules-filter-target='badge'][data-filter-param='status']") do
      assert_text(/Status:\s+Inactive/)
      find("button[aria-label='Remove filter Status']").click
    end

    assert_selector "[data-sortable-list-id='group:#{group.id}']"
    assert_no_current_path(/status=/)
  end

  test "folds a group and keeps it folded after a reload" do
    family = @user.family
    group = family.rule_groups.create!(name: "Food")
    rule = create_exclude_rule("Folded rule", group: group)

    visit rules_path
    find("[data-sortable-list-id='group:#{group.id}'] [data-rules-group-header]").click

    assert_no_selector "[data-sortable-list-id='#{rule.id}']"
    visit rules_path
    assert_selector "[data-sortable-list-id='group:#{group.id}'] details:not([open])"
    assert_no_selector "[data-sortable-list-id='#{rule.id}']"
  end

  test "keeps a folded group folded when switching another rule refreshes the page" do
    group = @user.family.rule_groups.create!(name: "Food")
    folded = create_exclude_rule("Folded rule", group: group)
    loose = create_exclude_rule("Loose rule")

    visit rules_path
    find("[data-sortable-list-id='group:#{group.id}'] [data-rules-group-header]").click
    assert_no_selector "[data-sortable-list-id='#{folded.id}']"

    # The switch saves the rule and refreshes the page with a morph.
    find("##{ActionView::RecordIdentifier.dom_id(loose)} input[type='checkbox'][name='rule[active]']", visible: :all).execute_script("this.click()")
    assert_text "Rule updated"

    assert_selector "[data-sortable-list-id='group:#{group.id}'] details:not([open])"
    assert_no_selector "[data-sortable-list-id='#{folded.id}']"
    visit rules_path
    assert_selector "[data-sortable-list-id='group:#{group.id}'] details:not([open])"
  end

  test "folds a rule outside a group to its title and keeps it folded after a reload" do
    rule = create_exclude_rule("Loose rule")

    visit rules_path
    within("[data-sortable-list-id='rule:#{rule.id}']") do
      assert_text "THEN"
      find("button[aria-controls='#{ActionView::RecordIdentifier.dom_id(rule, :details)}']").click
      assert_text "Loose rule"
      assert_no_text "THEN"
    end

    visit rules_path
    within("[data-sortable-list-id='rule:#{rule.id}']") do
      assert_selector "button[aria-expanded='false']"
      assert_no_text "THEN"
    end
  end

  test "keeps a rule with long text inside a phone-width screen" do
    @user.family.rules.destroy_all
    rule = @user.family.rules.create!(
      name: "Gift card promotion savings plan with a very long descriptive name",
      resource_type: "transaction",
      conditions: [
        Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "EXAMPLEMARKETPLACEPAYMENTSEUROPESARL")
      ],
      actions: [
        Rule::Action.new(action_type: "set_transaction_category", value: categories(:food_and_drink).id)
      ]
    )

    page.current_window.resize_to(320, 640)
    visit rules_path

    row = find("##{ActionView::RecordIdentifier.dom_id(rule)}")
    # Search, filters and the group controls sit above the list and push the
    # row below the fold of a phone screen, where Selenium does not count it
    # as visible.
    scroll_to(row)
    viewport_width = page.evaluate_script("document.documentElement.clientWidth")

    row_right = row.native.rect.x + row.native.rect.width
    assert_operator row_right, :<=, viewport_width

    [ "h3", "span.truncate", "button[aria-haspopup]", "label" ].each do |selector|
      element = row.find(selector, match: :first, visible: :all)
      assert_operator element.native.rect.x + element.native.rect.width, :<=, row_right, "#{selector} runs past the rule row"
    end
    assert_operator row.find("h3").evaluate_script("this.scrollWidth - this.clientWidth"), :<=, 0, "rule name overflows"

    # On a phone the toggle and menu sit next to the rule name.
    name = row.find("h3").native.rect
    menu = row.find("button[aria-haspopup]").native.rect
    assert_operator menu.y, :<, name.y + name.height
    assert_operator menu.x, :>=, name.x + name.width

    new_rule = find("a", text: I18n.t("rules.index.new_rule"))
    assert_operator new_rule.native.rect.x + new_rule.native.rect.width, :<=, viewport_width
  end

  test "a category made in one rule picker can be picked in the others, and is empty resets the picker" do
    visit new_rule_path(resource_type: "transaction")

    within "dialog" do
      click_on "Add action"
      within "[data-rules-target='actionsList']" do
        find("[data-rule-value-picker='category'] button[data-category-select-target='button']").click
        find("input[data-category-select-target='search']").fill_in(with: "Coffee shops")
        find("[data-category-select-target='createForm']").click
        assert_selector "[data-rule-value-picker='category'] [data-category-select-target='selectionContainer']", text: "Coffee shops"
      end

      click_on "Add condition"
      within "[data-rules-target='conditionsList']" do
        find("select[name$='[condition_type]'] option[value='transaction_category']").select_option
        pick_category("Coffee shops")
        assert_equal Category.find_by!(name: "Coffee shops").id, find("[data-rule-value-picker] input[type='hidden']", visible: :all).value

        find("select[name$='[operator]'] option[value='is_null']").select_option
        find("select[name$='[operator]'] option[value='=']").select_option
        assert_equal "", find("[data-rule-value-picker] input[type='hidden']", visible: :all).value
        assert_selector "[data-category-select-target='selectionContainer']", text: I18n.t("transactions.form.category_prompt")
      end
    end
  end

  test "categories made in one rule picker reach new rows unselected, as parents and under their parent" do
    visit new_rule_path(resource_type: "transaction")

    within "dialog" do
      click_on "Add condition"
      within "[data-rules-target='conditionsList']" do
        find("select[name$='[condition_type]'] option[value='transaction_category']").select_option
        create_category("Travel")
        create_category("Coffee", parent: categories(:food_and_drink))
      end

      # The new action row comes from the form's action template.
      click_on "Add action"
      within "[data-rules-target='actionsList']" do
        picker = find("[data-rule-value-picker='category']")
        assert_equal "", picker.find("input[type='hidden']", visible: :all).value
        picker.find("button[data-category-select-target='button']").click

        travel = picker.find("[data-category-select-target='option'][data-category-name='Travel']")
        assert_equal "false", travel["aria-selected"]
        assert_no_selector "[data-category-select-target='option'][aria-selected='true']", visible: :all

        # A subcategory sits right after its parent's group, not at the end.
        ids = picker.all("[data-category-select-target='option']", visible: :all).map { |option| option["data-category-name"] }
        assert_equal ids.index(categories(:subcategory).name) + 1, ids.index("Coffee")

        # A new top-level category can be a parent here too.
        find("input[data-category-select-target='search']").fill_in(with: "Flights")
        find("[data-category-select-target='createAsSubcategory']").click
        assert_selector "[data-category-select-target='parentOption'][data-parent-name='Travel']"
      end
    end
  end

  test "removing a saved condition group deletes it and its sub-conditions on save" do
    rule = rule_with_condition_group(sub_values: [ "Coffee" ])
    group = rule.conditions.find_by!(condition_type: "compound")
    sub_ids = group.sub_conditions.pluck(:id)

    visit edit_rule_path(rule)

    within "dialog" do
      condition_group_row.find(:xpath, "./div/button").click
      assert_no_text I18n.t("rule.conditions.condition_group.of_the_following_conditions")
      submit_renamed_rule(rule)
    end

    rule.reload
    assert_equal 0, rule.conditions.where(condition_type: "compound").count
    assert_empty Rule::Condition.where(id: sub_ids)
    assert_equal [ "Groceries" ], rule.conditions.pluck(:value)
  end

  test "saving anyway after a similar rule warning keeps a removed condition group deleted" do
    existing = create_exclude_rule("Exclude groceries")
    existing.conditions.create!(condition_type: "transaction_name", operator: "like", value: "Groceries")
    rule = rule_with_condition_group(sub_values: [ "Coffee" ])

    visit edit_rule_path(rule)
    within "dialog" do
      condition_group_row.find(:xpath, "./div/button").click
      click_button "Update Rule"
    end

    assert_selector "[data-similar-rule='#{existing.id}']"
    within "dialog" do
      assert_no_text I18n.t("rule.conditions.condition_group.of_the_following_conditions")
      assert_selector "[data-rules-target='conditionsList'] > li.hidden > input[name$='[_destroy]'][value='true']", visible: :all
      click_button "Save anyway"
    end

    assert_text "Rule updated", wait: 10
    assert_equal [ "Groceries" ], rule.reload.conditions.pluck(:value)
  end

  test "removing an unsaved condition group leaves the saved conditions unchanged" do
    rule = rule_with_condition_group(sub_values: [ "Coffee" ])
    before = rule.conditions.order(:id).pluck(:id, :condition_type)

    visit edit_rule_path(rule)

    within "dialog" do
      click_on "Add condition group"
      assert_selector "[data-rules-target='conditionsList'] > li.border", count: 2
      all("[data-rules-target='conditionsList'] > li.border").last.find(:xpath, "./div/button").click
      assert_selector "[data-rules-target='conditionsList'] > li.border", count: 1
      submit_renamed_rule(rule)
    end
    assert_equal before, rule.reload.conditions.order(:id).pluck(:id, :condition_type)
    assert_equal 1, rule.conditions.find_by!(condition_type: "compound").sub_conditions.count
  end

  test "removing one sub-condition of a saved condition group keeps the group" do
    rule = rule_with_condition_group(sub_values: [ "Coffee", "Tea" ])
    group = rule.conditions.find_by!(condition_type: "compound")

    visit edit_rule_path(rule)

    within "dialog" do
      within condition_group_row do
        sub = find("[data-rule--conditions-target='subConditionsList'] > li", match: :first)
        sub.find("button[data-action*='rule--conditions#remove']").click
      end
      submit_renamed_rule(rule)
    end
    assert Rule::Condition.exists?(group.id)
    assert_equal [ "Tea" ], group.reload.sub_conditions.pluck(:value)
  end

  private
    def create_category(name, parent: nil)
      find("[data-rule-value-picker='category'] button[data-category-select-target='button']").click
      find("input[data-category-select-target='search']").fill_in(with: name)
      if parent
        find("[data-category-select-target='createAsSubcategory']").click
        find("[data-category-select-target='parentOption'][data-parent-name='#{parent.name}']").click
      else
        find("[data-category-select-target='createForm']").click
      end
      assert_selector "[data-category-select-target='selectionContainer']", text: name
    end

    def pick_category(name)
      find("[data-rule-value-picker='category'] button[data-category-select-target='button']").click
      find("input[data-category-select-target='search']").fill_in(with: name.first(4))
      find("[data-category-select-target='option'][data-category-name='#{name}']").click
    end

    def create_exclude_rule(name, group: nil, active: true)
      @user.family.rules.create!(name: name, resource_type: "transaction", rule_group: group, active: active,
        actions: [ Rule::Action.new(action_type: "exclude_transaction") ])
    end

    # Selenium cannot drive native HTML drag and drop, so the drag events are
    # dispatched with the pointer near the top or bottom edge of the target.
    def drag(source, onto:, side:)
      page.execute_script(<<~JS, source, onto, side.to_s)
        const [sourceSelector, targetSelector, side] = arguments;
        const source = document.querySelector(sourceSelector);
        const target = document.querySelector(targetSelector);
        const box = target.getBoundingClientRect();
        const pointer = { clientX: box.left + box.width / 2, clientY: side === "top" ? box.top + 2 : box.bottom - 2 };
        const dataTransfer = new DataTransfer();
        const fire = (element, type, extra = {}) =>
          element.dispatchEvent(new DragEvent(type, { bubbles: true, cancelable: true, dataTransfer, ...extra }));
        fire(source, "dragstart");
        fire(target, "dragover", pointer);
        fire(target, "drop", pointer);
        fire(source, "dragend");
      JS
    end

    # The order is saved by a fetch Capybara cannot wait on, so poll for it.
    def wait_for_order(family, ids)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + Capybara.default_max_wait_time
      sleep 0.05 until family.rules.ordered.pluck(:id) == ids ||
        Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      assert_equal ids, family.rules.ordered.pluck(:id)
    end

    def rule_with_condition_group(sub_values:)
      @user.family.rules.create!(
        name: "Grouped rule",
        resource_type: "transaction",
        conditions: [
          Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: "Groceries"),
          Rule::Condition.new(
            condition_type: "compound", operator: "or",
            sub_conditions: sub_values.map { |value| Rule::Condition.new(condition_type: "transaction_name", operator: "like", value: value) }
          )
        ],
        actions: [
          Rule::Action.new(action_type: "set_transaction_category", value: categories(:food_and_drink).id)
        ]
      )
    end

    def condition_group_row
      find("[data-rules-target='conditionsList'] > li.border")
    end

    # Renames the rule in the same submit and waits for the new name to be
    # saved, so the assertions that follow read the saved state rather than
    # racing the request.
    def submit_renamed_rule(rule)
      fill_in "rule[name]", with: "Grouped rule saved"
      click_button "Update Rule"
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 15
      sleep 0.05 until rule.reload.name == "Grouped rule saved" ||
        Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      assert_equal "Grouped rule saved", rule.name
    end
end
