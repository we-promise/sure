class MovePluggyOntoProviderKit < ActiveRecord::Migration[8.1]
  def change
    # The provider kit reads a provider account's upstream id from account_id.
    rename_column :pluggy_accounts, :pluggy_account_id, :account_id

    # Nullable, as on plaid_items: ProviderItemOwnable stamps the connecting
    # user on create and on the next save of an older connection.
    add_reference :pluggy_items, :owner, type: :uuid, null: true, index: true
    add_foreign_key :pluggy_items, :users, column: :owner_id, on_delete: :nullify
  end
end
