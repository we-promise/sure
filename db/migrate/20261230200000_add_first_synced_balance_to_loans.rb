class AddFirstSyncedBalanceToLoans < ActiveRecord::Migration[8.1]
  def change
    add_column :loans, :first_synced_balance, :decimal, precision: 19, scale: 4
    add_column :loans, :first_synced_on, :date
  end
end
