class AddMatchKindsAppliedToTransfers < ActiveRecord::Migration[8.1]
  def change
    add_column :transfers, :match_kinds_applied, :boolean, default: false, null: false
    # The legs' kinds before the match set them ({ "inflow" =>, "outflow" => }),
    # restored when a pending match's kinds come off again.
    add_column :transfers, :kinds_before_match, :jsonb
  end
end
