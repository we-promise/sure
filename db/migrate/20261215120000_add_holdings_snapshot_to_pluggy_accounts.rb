class AddHoldingsSnapshotToPluggyAccounts < ActiveRecord::Migration[8.1]
  def change
    add_column :pluggy_accounts, :raw_holdings_payload, :jsonb, null: false, default: []
    add_column :pluggy_accounts, :last_holdings_sync, :datetime
  end
end
