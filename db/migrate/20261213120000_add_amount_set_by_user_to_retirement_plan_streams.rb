class AddAmountSetByUserToRetirementPlanStreams < ActiveRecord::Migration[8.1]
  def change
    add_column :retirement_plan_streams, :amount_set_by_user, :boolean, default: false, null: false
  end
end
