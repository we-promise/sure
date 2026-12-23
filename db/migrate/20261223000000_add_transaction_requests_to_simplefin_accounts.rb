class AddTransactionRequestsToSimplefinAccounts < ActiveRecord::Migration[8.1]
  def change
    add_column :simplefin_accounts, :transaction_requests, :jsonb, default: {}, null: false
  end
end
