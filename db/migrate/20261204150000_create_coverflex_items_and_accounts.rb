# frozen_string_literal: true

class CreateCoverflexItemsAndAccounts < ActiveRecord::Migration[8.1]
  def change
    create_table :coverflex_items, id: :uuid do |t|
      t.references :family, null: false, foreign_key: true, type: :uuid
      t.string :name, null: false
      t.string :email, null: false
      t.string :status, null: false, default: "good"
      t.boolean :scheduled_for_deletion, null: false, default: false
      t.boolean :pending_account_setup, null: false, default: false
      t.text :session_blob, null: false
      t.timestamps
    end

    add_index :coverflex_items, :status

    create_table :coverflex_accounts, id: :uuid do |t|
      t.references :coverflex_item, null: false, foreign_key: true, type: :uuid
      t.string :account_id, null: false
      t.string :name, null: false
      t.string :currency, null: false
      t.decimal :current_balance, precision: 19, scale: 4
      t.jsonb :raw_payload
      t.jsonb :raw_transactions_payload
      t.timestamps
    end

    add_index :coverflex_accounts, [ :coverflex_item_id, :account_id ],
              unique: true,
              name: "index_coverflex_accounts_on_item_and_account_id"
  end
end
