class MakeBunqAccountIdUniquePerItem < ActiveRecord::Migration[8.1]
  # A joint monetary account is shared, so two connections — including connections
  # of two different families — can both be given the same bunq account id. The
  # uniqueness belongs to the connection, not to the whole table.
  def change
    remove_index :bunq_accounts, :bunq_account_id, unique: true
    add_index :bunq_accounts, [ :bunq_item_id, :bunq_account_id ], unique: true,
              name: "index_bunq_accounts_on_bunq_item_and_account_id"
    # The composite index serves bunq_item_id lookups on its own.
    remove_index :bunq_accounts, :bunq_item_id
  end
end
