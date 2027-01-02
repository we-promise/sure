class AddRegularSyncResumeAtToSimplefinItems < ActiveRecord::Migration[8.1]
  def change
    add_column :simplefin_items, :regular_sync_resume_at, :datetime
    add_column :simplefin_items, :regular_sync_resume_account_ids, :jsonb, default: [], null: false
    add_column :simplefin_items, :regular_sync_resume_discovered_account_ids, :jsonb, default: [], null: false
    add_column :simplefin_items, :regular_sync_resume_attempts, :integer, default: 0, null: false
  end
end
