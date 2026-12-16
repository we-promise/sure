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

  private
    # A Leave out save made behind an open dialog, as another tab or a slow
    # response would make it.
    def switch_left_out(line, value)
      page.execute_script(<<~JS)
        const input = document.querySelector("##{dom_id(line, :form)} input[type=checkbox][name='budget_category[left_out]']");
        input.checked = #{value};
        input.form.requestSubmit();
      JS
    end
end
