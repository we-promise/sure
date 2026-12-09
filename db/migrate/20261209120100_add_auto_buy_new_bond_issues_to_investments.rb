class AddAutoBuyNewBondIssuesToInvestments < ActiveRecord::Migration[8.1]
  def change
    add_column :investments, :auto_buy_new_bond_issues, :boolean, null: false, default: false
  end
end
