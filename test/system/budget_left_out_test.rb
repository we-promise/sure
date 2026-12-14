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
end
