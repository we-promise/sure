class AddIgnoredToAkahuAccounts < ActiveRecord::Migration[8.1]
  def change
    add_column :akahu_accounts, :ignored, :boolean, default: false, null: false
  end
end
