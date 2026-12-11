class AddUniqueSampleIndexToEvalResults < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  # A run scores a sample once, but the runners only dedupe in memory. A retried
  # run or another writer could otherwise record a second row and double-count
  # the sample in the metrics, so the database enforces it too.
  def change
    add_index :eval_results, [ :eval_run_id, :eval_sample_id ],
      unique: true,
      algorithm: :concurrently,
      if_not_exists: true
  end
end
