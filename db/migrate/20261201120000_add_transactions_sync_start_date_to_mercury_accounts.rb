class AddTransactionsSyncStartDateToMercuryAccounts < ActiveRecord::Migration[8.1]
  def change
    add_column :mercury_accounts, :transactions_sync_start_date, :date
  end
end
