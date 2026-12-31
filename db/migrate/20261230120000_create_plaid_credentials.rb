class CreatePlaidCredentials < ActiveRecord::Migration[8.1]
  def change
    create_table :plaid_credentials, id: :uuid do |t|
      t.references :family, type: :uuid, null: false, index: false, foreign_key: true
      t.references :owner, type: :uuid, foreign_key: { to_table: :users, on_delete: :nullify }
      t.string :name, null: false
      t.string :plaid_region, null: false, default: "us"
      t.string :environment, null: false, default: "production"
      t.string :client_id, null: false
      t.text :secret, null: false
      t.timestamps
    end

    add_index :plaid_credentials, [ :family_id, :name ], unique: true

    # Nullable and not backfilled: an item without a key set keeps using the
    # instance's Plaid keys, as every existing item does.
    add_reference :plaid_items, :plaid_credential, type: :uuid, foreign_key: true
  end
end
