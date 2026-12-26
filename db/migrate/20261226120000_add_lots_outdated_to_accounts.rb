class AddLotsOutdatedToAccounts < ActiveRecord::Migration[8.1]
  def change
    # Set when the cost basis method changes, until a full recalculation
    # stores the lots under the new one.
    add_column :accounts, :lots_outdated, :boolean, default: false, null: false
  end
end
