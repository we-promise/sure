# Some December 2025 schema loads recorded CreateRuleRuns without these
# columns. Restore them before ConsolidateAiPlumbing reads pending_jobs_count.
class RestoreMissingRuleRunColumns < ActiveRecord::Migration[8.1]
  def up
    add_column :rule_runs, :rule_name, :string, if_not_exists: true
    add_column :rule_runs, :transactions_queued, :integer, null: false, default: 0, if_not_exists: true
    add_column :rule_runs, :pending_jobs_count, :integer, null: false, default: 0, if_not_exists: true
  end

  def down
    # These columns belong to CreateRuleRuns and may already contain data.
  end
end
