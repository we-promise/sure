class CreateRuleRunModifications < ActiveRecord::Migration[8.1]
  def change
    create_table :rule_run_modifications, primary_key: %i[rule_run_id transaction_id] do |t|
      t.uuid :rule_run_id, null: false
      t.uuid :transaction_id, null: false
    end
    add_foreign_key :rule_run_modifications, :rule_runs, on_delete: :cascade
  end
end
