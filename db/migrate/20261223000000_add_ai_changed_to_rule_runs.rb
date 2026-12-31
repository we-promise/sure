class AddAiChangedToRuleRuns < ActiveRecord::Migration[8.1]
  def change
    add_column :rule_runs, :ai_changed, :boolean, default: false, null: false

    # A run still waiting on its AI jobs at deploy time keeps its pending toast:
    # job_transactions_modified is positive whenever a job already changed something.
    reversible do |dir|
      dir.up do
        execute <<~SQL.squish
          UPDATE rule_runs SET ai_changed = TRUE
          WHERE job_transactions_modified > 0
        SQL
      end
    end
  end
end
