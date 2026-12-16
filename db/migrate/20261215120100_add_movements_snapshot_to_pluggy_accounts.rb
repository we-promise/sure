class AddMovementsSnapshotToPluggyAccounts < ActiveRecord::Migration[8.1]
  def change
    add_column :pluggy_accounts, :raw_activities_payload, :jsonb, null: false, default: []
    add_column :pluggy_accounts, :last_activities_sync, :datetime
    add_column :pluggy_accounts, :activities_fetch_pending, :boolean, null: false, default: false
  end
end
