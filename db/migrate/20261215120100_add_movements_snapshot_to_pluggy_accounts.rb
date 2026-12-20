class AddMovementsSnapshotToPluggyAccounts < ActiveRecord::Migration[8.1]
  # See AddHoldingsSnapshotToPluggyAccounts: the columns may already exist.
  def up
    add_column :pluggy_accounts, :raw_activities_payload, :jsonb, null: false, default: [], if_not_exists: true
    add_column :pluggy_accounts, :last_activities_sync, :datetime, if_not_exists: true
    add_column :pluggy_accounts, :activities_fetch_pending, :boolean, null: false, default: false, if_not_exists: true
  end

  def down
    remove_column :pluggy_accounts, :raw_activities_payload, if_exists: true
    remove_column :pluggy_accounts, :last_activities_sync, if_exists: true
    remove_column :pluggy_accounts, :activities_fetch_pending, if_exists: true
  end
end
