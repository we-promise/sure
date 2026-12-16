class AddHoldingsSnapshotToPluggyAccounts < ActiveRecord::Migration[8.1]
  # A database that ran the Pluggy provider before its investment columns
  # had migrations of their own already has them, with a cash_balance
  # nothing reads.
  def up
    add_column :pluggy_accounts, :raw_holdings_payload, :jsonb, null: false, default: [], if_not_exists: true
    add_column :pluggy_accounts, :last_holdings_sync, :datetime, if_not_exists: true
    remove_column :pluggy_accounts, :cash_balance, if_exists: true
  end

  def down
    remove_column :pluggy_accounts, :raw_holdings_payload, if_exists: true
    remove_column :pluggy_accounts, :last_holdings_sync, if_exists: true
  end
end
