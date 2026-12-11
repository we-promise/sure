class AddHoldingsClosedOnToSimplefinAccounts < ActiveRecord::Migration[8.1]
  def change
    add_column :simplefin_accounts, :holdings_closed_on, :date
  end
end
