class AddTransactionsSyncedAtToPluggyAccounts < ActiveRecord::Migration[8.1]
  def change
    add_column :pluggy_accounts, :transactions_synced_at, :datetime
  end
end
