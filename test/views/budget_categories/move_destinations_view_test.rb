require "test_helper"

class BudgetCategoriesMoveDestinationsViewTest < ActionView::TestCase
  setup do
    @family = families(:empty)
    @business = @family.categories.create!(name: "Business", color: "#6172F3")
    @software = @family.categories.create!(name: "Business software", color: "#6172F3", parent: @business)
    @groceries = @family.categories.create!(name: "Groceries", color: "#4da568")
    @budget = Budget.find_or_bootstrap(@family, start_date: Date.current)
  end

  test "marks left-out lines and subcategories without a parent line as not movable" do
    @budget.budget_categories.find_by!(category: @business).update!(left_out: true)

    render_destinations

    assert_select "option[value=?][data-movable=false]", line(@business).id
    assert_select "option[value=?][data-movable=false]", line(@software).id
    assert_select "option[value=?][data-movable=true]", line(@groceries).id
  end

  test "marks a subcategory whose parent has no line in the budget yet as not movable" do
    BudgetCategory.where(budget_id: @budget.id, category: @business).delete_all

    render_destinations

    assert_select "option[value=?][data-movable=false]", line(@software).id
    assert_select "option[value=?][data-movable=true]", line(@groceries).id
  end

  private
    def render_destinations
      budget = Budget.find(@budget.id)
      render partial: "budget_categories/move_destinations", locals: { budget_categories: budget.budget_categories.includes(:category) }
    end

    def line(category)
      BudgetCategory.find_by!(budget_id: @budget.id, category: category)
    end
end
