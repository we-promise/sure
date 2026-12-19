class AddOrderEmails < ActiveRecord::Migration[8.1]
  def change
    change_table :purchases, bulk: true do |t|
      t.string :inbound_email_message_id
      t.string :order_number
      t.decimal :shipping_cost, precision: 19, scale: 4
      t.string :merchant_domain
      t.text :error
    end
    add_index :purchases, "family_id, lower(merchant), lower(order_number)", name: "index_purchases_on_family_merchant_order_number"
    # One purchase per forwarded email and user, however many times the email is routed.
    add_index :purchases, %i[user_id inbound_email_message_id], unique: true, where: "inbound_email_message_id IS NOT NULL"
    add_column :purchase_items, :seller, :string

    create_table :purchase_inbox_routes, id: :uuid do |t|
      t.references :user, null: false, foreign_key: { on_delete: :cascade }, type: :uuid
      t.string :kind, null: false
      t.string :value, null: false
      t.timestamps
    end
    add_index :purchase_inbox_routes, "kind, lower(value)", unique: true, name: "index_purchase_inbox_routes_on_kind_and_value"
  end
end
