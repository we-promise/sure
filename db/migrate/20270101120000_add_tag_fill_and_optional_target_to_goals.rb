class AddTagFillAndOptionalTargetToGoals < ActiveRecord::Migration[8.1]
  def change
    add_reference :goal_accounts, :fill_tag, type: :uuid, index: true,
                  foreign_key: { to_table: :tags, on_delete: :nullify }
    # A NULL allocation claims the whole account. A filled link must never read
    # as one, including after the foreign key clears its tag.
    add_check_constraint :goal_accounts, "fill_tag_id IS NULL OR allocated_amount IS NOT NULL",
                         name: "chk_goal_accounts_fill_has_allocation"

    change_column_null :goals, :target_amount, true
    add_check_constraint :goals, "kind <> 'maintained' OR target_amount IS NOT NULL",
                         name: "chk_goals_maintained_has_target"
  end
end
