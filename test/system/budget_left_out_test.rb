require "application_system_test_case"

class BudgetLeftOutTest < ApplicationSystemTestCase
  include ActionView::RecordIdentifier

  setup do
    sign_in @user = users(:family_admin)
    @business = @user.family.categories.create!(name: "Side business", color: "#6172F3")
    @budget = Budget.find_or_bootstrap(@user.family, start_date: Date.current, user: @user)
    @budget.update!(budgeted_spending: 1_000, expected_income: 2_000)
    @line = @budget.budget_categories.find_by!(category: @business)
    @line.update!(budgeted_spending: 200)
  end

  test "the move dialog offers no line left out of the budget, also one left out after the page loaded" do
    food = @budget.budget_categories.find_by!(category: categories(:food_and_drink))
    food.update!(budgeted_spending: 100)
    @budget.budget_categories.reject { |line| line.subcategory? || line.id.in?([ food.id, @line.id ]) }
           .each { |line| line.update!(left_out: true) }

    visit budget_budget_categories_path(@budget)
    within "##{dom_id(@line, :form)}" do
      find("label", text: I18n.t("budget_categories.budget_category_form.left_out_label")).click
      assert_text I18n.t("budget_categories.budget_category_form.left_out_note")
    end

    within "##{dom_id(food, :form)}" do
      find("button[aria-label='#{I18n.t("budget_categories.move.button_title")}']").click
    end

    assert_text I18n.t("budget_categories.move.no_destination")
  end

  test "the move dialog keeps blocked destinations disabled when the list is redrawn while it's open" do
    food = @budget.budget_categories.find_by!(category: categories(:food_and_drink))
    food.update!(budgeted_spending: 100)

    visit budget_budget_categories_path(@budget)
    within "##{dom_id(food, :form)}" do
      find("button[aria-label='#{I18n.t("budget_categories.move.button_title")}']").click
    end
    assert_selector "select#to_id option[value='#{@line.id}']:not([disabled])", visible: :all

    # A Leave out save of another line that comes back while the dialog is open.
    switch_left_out(@line, true)

    assert_selector "select#to_id option[value='#{@line.id}'][disabled]", visible: :all
    assert_selector "select#to_id option[value='#{food.id}'][disabled]", visible: :all
  end

  test "the move dialog keeps the chosen destination when the list is redrawn, and drops it once that line is left out" do
    food = @budget.budget_categories.find_by!(category: categories(:food_and_drink))
    food.update!(budgeted_spending: 100)
    kept, revived, *others = @budget.budget_categories.reject { |line| line.subcategory? || line.id.in?([ food.id, @line.id ]) }
    [ revived, *others ].each { |line| line.update!(left_out: true) }

    visit budget_budget_categories_path(@budget)
    within "##{dom_id(food, :form)}" do
      find("button[aria-label='#{I18n.t("budget_categories.move.button_title")}']").click
    end
    first_offered = find("select#to_id").value
    chosen = first_offered == @line.id ? kept : @line
    find("select#to_id option[value='#{chosen.id}']").select_option

    switch_left_out(revived, false)
    assert_selector "select#to_id option[value='#{revived.id}']:not([disabled])", visible: :all
    assert_equal chosen.id, find("select#to_id").value

    switch_left_out(chosen, true)
    assert_selector "select#to_id option[value='#{chosen.id}'][disabled]", visible: :all
    assert_equal "", find("select#to_id").value
    assert_selector "[data-budget-move-target='submit'][disabled]"

    find("select#to_id option[value='#{revived.id}']").select_option
    assert_selector "[data-budget-move-target='submit']:not([disabled])"
  end

  test "leaving a line out takes away its amount and lists it apart on the budget page" do
    visit budget_budget_categories_path(@budget)

    within "##{dom_id(@line, :form)}" do
      find("label", text: I18n.t("budget_categories.budget_category_form.left_out_label")).click

      assert_text I18n.t("budget_categories.budget_category_form.left_out_note")
      assert_no_selector "input[name='budget_category[rollover_enabled]']"
    end
    assert @line.reload.left_out?
    assert_equal 200, @line.budgeted_spending

    visit budget_path(@budget)

    within "[data-budget-filter-target='leftOut']" do
      assert_text "Side business"
    end
  end

  test "Confirm right after Leave out keeps the change" do
    visit budget_budget_categories_path(@budget)

    page.execute_script("#{left_out_js(@line, true)} #{confirm_js}")

    assert_selector "[data-budget-filter-target='leftOut']", text: "Side business"
    assert @line.reload.left_out?
  end

  test "Confirm right after an amount keeps it" do
    visit budget_budget_categories_path(@budget)

    page.execute_script("#{amount_js(@line, 350)} #{confirm_js}")

    assert_current_path budget_path(@budget)
    assert_equal 350, @line.reload.budgeted_spending
  end

  test "Confirm right after an amount over the budget saves it and stays on the page" do
    visit budget_budget_categories_path(@budget)

    page.execute_script("#{amount_js(@line, 5_000)} #{confirm_js}")

    assert_selector "##{dom_id(@budget, :confirm_button)} button[disabled]"
    assert_not page.has_current_path?(budget_path(@budget), wait: 2)
    assert_equal 5_000, @line.reload.budgeted_spending
  end

  test "Enter in an amount field saves it, and the saves and Confirm after it still go through" do
    food = @budget.budget_categories.find_by!(category: categories(:food_and_drink))
    visit budget_budget_categories_path(@budget)

    fill_in dom_id(@line, :budgeted_spending), with: "350\n"
    fill_in dom_id(food, :budgeted_spending), with: "120"
    click_on I18n.t("budget_categories.confirm_button.confirm")

    assert_current_path budget_path(@budget)
    assert_equal [ 350, 120 ], [ @line, food ].map { |line| line.reload.budgeted_spending }
  end

  test "a save that fails calls Confirm off, also for the next save" do
    visit budget_budget_categories_path(@budget)

    page.execute_script(<<~JS)
      document.addEventListener("turbo:before-fetch-request", (event) => { event.detail.url = new URL("http://127.0.0.1:1/") }, { once: true });
      #{amount_js(@line, 350)} #{confirm_js}
    JS
    page.execute_script(amount_js(@line, 400))

    assert_not page.has_current_path?(budget_path(@budget), wait: 2)
    assert_equal 400, @line.reload.budgeted_spending
  end

  test "an amount typed right before Leave out is saved first" do
    visit budget_budget_categories_path(@budget)

    page.execute_script("#{amount_js(@line, 350)} #{left_out_js(@line, true)}")

    within "##{dom_id(@line, :form)}" do
      assert_text I18n.t("budget_categories.budget_category_form.left_out_note")
    end
    assert @line.reload.left_out?
    assert_equal 350, @line.budgeted_spending
  end

  test "amounts typed in quick succession are all saved and stay on screen" do
    lines = [ "Hosting", "Software", "Travel" ].map do |name|
      category = @user.family.categories.create!(name: name, color: "#6172F3", parent: @business)
      @budget.budget_categories.create!(category: category, budgeted_spending: 0, currency: "USD")
    end
    visit budget_budget_categories_path(@budget)

    # Each save redraws the line's siblings, whose amounts are still waiting.
    page.execute_script(lines.zip([ 30, 40, 50 ]).map { |line, amount| amount_js(line, amount) }.join(" "))

    # The parent holds all three once the last is saved: its own 200 and 120.
    assert_field dom_id(@line, :budgeted_spending), with: "320.0"
    assert_equal [ 30, 40, 50 ], lines.map { |line| find_field(dom_id(line, :budgeted_spending)).value.to_f }
    assert_equal [ 30, 40, 50 ], lines.map { |line| line.reload.budgeted_spending }
  end

  private
    # A Leave out save made behind an open dialog.
    def switch_left_out(line, value)
      page.execute_script(left_out_js(line, value))
    end

    # Run in one script with the next step, these leave a save no time to finish.
    def left_out_js(line, value)
      change_js(dom_id(line, :left_out), "checked", value)
    end

    def amount_js(line, amount)
      change_js(dom_id(line, :budgeted_spending), "value", amount)
    end

    def change_js(id, property, value)
      "{ const input = document.getElementById('#{id}'); input.#{property} = #{value}; input.dispatchEvent(new Event('change', { bubbles: true })); }"
    end

    def confirm_js
      "document.querySelector('##{dom_id(@budget, :confirm_button)} button').click();"
    end
end
