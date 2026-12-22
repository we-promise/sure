# frozen_string_literal: true

# Review follow-up for the GoCardless provider (#4231). A separate migration
# rather than an edit to the create migration, because installs already run
# this branch.
class HardenGocardlessConnections < ActiveRecord::Migration[8.1]
  def change
    # Account ids are only unique within a consent. Connecting the same bank
    # twice (or in another family) must not raise RecordNotUnique.
    remove_index :gocardless_accounts, :account_id, unique: true, name: "index_gocardless_accounts_on_account_id"
    add_index :gocardless_accounts, %i[gocardless_item_id account_id], unique: true,
              name: "index_gocardless_accounts_on_item_and_account_id"

    # How much history the agreement granted, so the first fetch asks for all of it.
    add_column :gocardless_items, :max_historical_days, :integer
    # The bearer token, kept encrypted on the item instead of plaintext in the cache.
    add_column :gocardless_items, :access_token, :text
    add_column :gocardless_items, :access_token_expires_at, :datetime

    # Scaffold columns nothing reads or writes.
    remove_column :gocardless_accounts, :account_number, :string
    remove_column :gocardless_items, :raw_institution_payload, :jsonb
    remove_column :gocardless_items, :institution_color, :string
    remove_column :gocardless_items, :institution_domain, :string
    remove_column :gocardless_items, :sync_start_date, :datetime
  end
end
