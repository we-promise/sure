class AddLeftOutToBudgetCategories < ActiveRecord::Migration[8.1]
  def change
    # A budget line the person left out of this budget's totals; reports and
    # the income statement still count its category.
    add_column :budget_categories, :left_out, :boolean, default: false, null: false
  end
end
