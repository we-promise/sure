class AddTagFillAndOptionalTargetToGoals < ActiveRecord::Migration[8.1]
  def change
    add_reference :goal_accounts, :fill_tag, type: :uuid, index: true,
                  foreign_key: { to_table: :tags, on_delete: :nullify }
    add_column :goal_accounts, :fill_released_amount, :decimal, precision: 19, scale: 4, null: false, default: 0

    add_check_constraint :goal_accounts, "fill_released_amount >= 0",
                         name: "chk_goal_accounts_fill_released_non_negative"
    # A NULL allocation claims the whole account. A filled link must never read
    # as one, including after the foreign key clears its tag.
    add_check_constraint :goal_accounts, "fill_tag_id IS NULL OR allocated_amount IS NOT NULL",
                         name: "chk_goal_accounts_fill_has_allocation"

    change_column_null :goals, :target_amount, true
    add_check_constraint :goals, "kind <> 'maintained' OR target_amount IS NOT NULL",
                         name: "chk_goals_maintained_has_target"
  end
end
