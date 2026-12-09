# frozen_string_literal: true

class CreateWebullItemsAndAccounts < ActiveRecord::Migration[8.1]
  def change
    create_table :webull_items, id: :uuid do |t|
      t.references :family, null: false, foreign_key: true, type: :uuid
      t.string :name

      t.string :institution_id
      t.string :institution_name
      t.string :institution_domain
      t.string :institution_url
      t.string :institution_color

      t.string :status, default: "good"
      t.boolean :scheduled_for_deletion, default: false
      t.boolean :pending_account_setup, default: false

      t.datetime :sync_start_date

      t.jsonb :raw_payload
      t.jsonb :raw_institution_payload

      t.string :app_key
      t.text :app_secret
      t.text :access_token
      t.string :access_token_status
      t.datetime :access_token_expires_at

      t.timestamps
    end

    add_index :webull_items, :status

    create_table :webull_accounts, id: :uuid do |t|
      t.references :webull_item, null: false, foreign_key: true, type: :uuid

      t.string :name
      t.string :account_id
      t.string :account_number

      t.string :currency
      t.decimal :current_balance, precision: 19, scale: 4
      t.string :account_status
      t.string :account_type
      t.string :provider

      t.jsonb :institution_metadata
      t.jsonb :raw_payload

      t.decimal :cash_balance, precision: 19, scale: 4, default: 0.0
      t.jsonb :raw_holdings_payload, default: []
      t.jsonb :raw_activities_payload, default: []
      t.datetime :last_holdings_sync
      t.datetime :last_activities_sync

      t.date :sync_start_date

      t.timestamps
    end

    # Unique per item: two connections can see the same provider account.
    add_index :webull_accounts,
              [ :webull_item_id, :account_id ],
              unique: true,
              name: "index_webull_accounts_on_item_and_account_id"
  end
end
