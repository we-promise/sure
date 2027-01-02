# What an eval run measured, which its dataset and model name alone don't say. Runs from before have none.
class AddMeasurementDetailsToEvalRuns < ActiveRecord::Migration[8.1]
  def change
    change_table :eval_runs, bulk: true do |t|
      t.string :dataset_version
      t.string :dataset_digest
      t.string :reasoning_effort
      t.string :reasoning_effort_sent
      t.string :answering_models, array: true, default: [], null: false
    end
  end
end
