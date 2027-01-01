# frozen_string_literal: true

class CreateOpenBankingIoItemsAndAccounts < ActiveRecord::Migration[8.1]
  def change
    create_table :open_banking_io_items, id: :uuid do |t|
      t.references :family, null: false, foreign_key: true, type: :uuid
      t.string :name, null: false
      t.string :status, null: false, default: "good"
      t.boolean :scheduled_for_deletion, null: false, default: false
      t.boolean :pending_account_setup, null: false, default: false
      t.date :sync_start_date
      t.text :api_key, null: false
      t.text :private_key
      t.text :private_key_v3
      t.text :key_user

      t.timestamps
    end

    create_table :open_banking_io_accounts, id: :uuid do |t|
      t.references :open_banking_io_item, null: false, foreign_key: true, type: :uuid, index: false
      t.string :account_id, null: false
      t.string :name, null: false
      t.string :account_type
      t.string :currency, null: false
      t.decimal :current_balance, precision: 19, scale: 4
      t.boolean :ignored, null: false, default: false
      t.jsonb :institution_metadata
      t.jsonb :raw_payload
      t.jsonb :raw_transactions_payload

      t.timestamps

      t.index [ :open_banking_io_item_id, :account_id ], unique: true
    end
  end
end
