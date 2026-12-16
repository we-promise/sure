class AddPaymentMatchingAndOrderEmailsToPurchases < ActiveRecord::Migration[8.1]
  def change
    # Payment matching. A receipt's purchase is on its transaction from the upload: matched.
    change_table :purchases, bulk: true do |t|
      t.string :status, null: false, default: "matched"
      t.jsonb :review_reasons, null: false, default: []
      t.uuid :match_candidate_entry_ids, array: true, null: false, default: []
      t.uuid :rejected_entry_ids, array: true, null: false, default: []
      t.datetime :matched_at
    end
    add_index :purchases, [ :family_id, :status ]
    add_index :purchases, [ :family_id, :ordered_on ]

    # Order emails.
    change_table :purchases, bulk: true do |t|
      t.string :inbound_email_message_id
      t.string :order_number
      t.decimal :shipping_cost, precision: 19, scale: 4
      t.string :merchant_domain
      t.date :match_deadline_on
      t.datetime :unmatched_notified_at
      t.string :pending_notification
      t.text :error
    end
    add_index :purchases, "family_id, lower(merchant), lower(order_number)", name: "index_purchases_on_family_merchant_order_number"
    # One purchase per forwarded email and user, however many times the email is routed.
    add_index :purchases, %i[user_id inbound_email_message_id], unique: true, where: "inbound_email_message_id IS NOT NULL"
    add_index :purchases, :pending_notification, where: "pending_notification IS NOT NULL"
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
