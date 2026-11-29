# frozen_string_literal: true

class CreateBunqItemsAndAccounts < ActiveRecord::Migration[8.1]
  def change
    # Create provider items table (stores per-family connection credentials)
    create_table :bunq_items, id: :uuid do |t|
      t.references :family, null: false, foreign_key: true, type: :uuid
      t.string :name

      # Institution metadata
      t.string :institution_id
      t.string :institution_name
      t.string :institution_domain
      t.string :institution_url
      t.string :institution_color

      # Status and lifecycle
      t.string :status, default: "good"
      t.boolean :scheduled_for_deletion, default: false
      t.boolean :pending_account_setup, default: false

      # Sync settings
      t.datetime :sync_start_date

      # Raw data storage
      t.jsonb :raw_payload
      t.jsonb :raw_institution_payload

      # Provider-specific credential fields
      t.text :api_key
      t.string :api_base_url

      # bunq API context. bunq authenticates in three steps — installation,
      # device-server registration and session-server — and each step yields a
      # token the next one needs. The RSA key pair created at installation signs
      # the session request (and payments, which this read-only provider never
      # makes), so the private key has to outlive the request that created it.
      t.text :private_key
      t.text :server_public_key
      t.text :installation_token
      t.string :installation_id
      t.string :device_server_id
      t.text :session_token
      t.string :bunq_user_id

      t.timestamps
    end

    add_index :bunq_items, :status

    # Create provider accounts table (stores individual account data from provider)
    create_table :bunq_accounts, id: :uuid do |t|
      t.references :bunq_item, null: false, foreign_key: true, type: :uuid

      # Account identification
      t.string :name
      t.string :bunq_account_id
      t.string :account_number

      # Account details
      t.string :currency
      t.decimal :current_balance, precision: 19, scale: 4
      t.string :account_status
      t.string :account_type
      t.string :provider

      # Metadata and raw data
      t.jsonb :institution_metadata
      t.jsonb :raw_payload
      t.jsonb :raw_transactions_payload

      # Sync settings
      t.date :sync_start_date

      t.timestamps
    end

    add_index :bunq_accounts, :bunq_account_id, unique: true
  end
end
