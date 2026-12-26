class AddExcludeFromAutoMatchToAccounts < ActiveRecord::Migration[8.1]
  def change
    add_column :accounts, :exclude_from_auto_match, :boolean, default: false, null: false
  end
end
