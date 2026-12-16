class AddMatchableToReceiptScans < ActiveRecord::Migration[8.1]
  def change
    # No review reason that keeps the reading from being matched to a bank entry.
    add_column :receipt_scans, :matchable, :boolean, null: false, default: true
  end
end
