# frozen_string_literal: true

class CreateOpenfeedItemsAndAccounts < ActiveRecord::Migration[8.1]
  def change
    create_table :openfeed_items, id: :uuid do |t|
      t.references :family, null: false, foreign_key: true, type: :uuid
      t.string :name, null: false

      # Institution metadata
      t.string :institution_id
      t.string :institution_name
      t.string :institution_domain
      t.string :institution_url
      t.string :institution_color

      # Status and lifecycle
      t.string :status, default: "good", null: false
      t.boolean :scheduled_for_deletion, default: false, null: false
      t.boolean :pending_account_setup, default: false, null: false

      # Raw data storage
      t.jsonb :raw_payload
      t.jsonb :raw_institution_payload

      # App registration and sign-in
      t.string :app_id
      t.string :client_id
      t.text :app_private_key
      t.text :dpop_private_key
      t.text :refresh_token
      t.text :access_token
      t.datetime :access_token_expires_at
      t.string :grant_id

      t.timestamps
    end

    add_index :openfeed_items, :status

    create_table :openfeed_accounts, id: :uuid do |t|
      # The unique index below also covers lookups by connection.
      t.references :openfeed_item, null: false, foreign_key: true, type: :uuid, index: false

      # Account identification
      t.string :name, null: false
      t.string :account_id, null: false

      # Account details
      t.string :currency, null: false
      t.decimal :current_balance, precision: 19, scale: 4
      t.decimal :available_balance, precision: 19, scale: 4
      t.datetime :balance_fetched_at
      t.string :account_status
      t.string :account_type
      t.string :provider

      # Setup state - accounts the user chose to skip stay hidden from setup prompts
      t.boolean :ignored, default: false, null: false

      # Metadata and raw data
      t.jsonb :institution_metadata
      t.jsonb :raw_payload
      t.jsonb :raw_transactions_payload
      t.jsonb :raw_account_details_payload
      t.datetime :account_details_fetched_at

      # Sync settings
      t.date :sync_start_date

      t.timestamps
    end

    # Unique per item: two connections can see the same provider account.
    add_index :openfeed_accounts,
              [ :openfeed_item_id, :account_id ],
              unique: true,
              name: "index_openfeed_accounts_on_item_and_account_id"
  end
end
