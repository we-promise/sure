class AddTransactionRequestTimesToSimplefinAccounts < ActiveRecord::Migration[8.1]
  def change
    add_column :simplefin_accounts, :transaction_request_times, :jsonb, default: {}, null: false
  end
end
