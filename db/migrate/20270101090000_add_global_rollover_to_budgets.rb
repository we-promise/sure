class AddGlobalRolloverToBudgets < ActiveRecord::Migration[8.1]
  def change
    add_column :budgets, :global_rollover, :boolean, null: false, default: false
    add_column :budgets, :rolled_over_amount, :decimal, precision: 19, scale: 4, null: false, default: 0
  end
end
