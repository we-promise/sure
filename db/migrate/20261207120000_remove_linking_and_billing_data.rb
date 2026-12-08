# Drops the storage of the removed bank/broker/crypto linking integrations,
# billing and sync schedules. Data in these tables is lost for good.
class RemoveLinkingAndBillingData < ActiveRecord::Migration[8.1]
  DROPPED_TABLES = %i[
    akahu_accounts
    akahu_items
    binance_accounts
    binance_items
    brex_accounts
    brex_items
    coinbase_accounts
    coinbase_items
    coinspot_accounts
    coinspot_items
    coinstats_accounts
    coinstats_items
    enable_banking_accounts
    enable_banking_items
    financekit_account_lineages
    financekit_accounts
    financekit_balance_observations
    financekit_batches
    financekit_conflicts
    financekit_items
    financekit_transactions
    fio_accounts
    fio_items
    ibkr_accounts
    ibkr_items
    indexa_capital_accounts
    indexa_capital_items
    kraken_accounts
    kraken_items
    lunchflow_accounts
    lunchflow_items
    mercury_accounts
    mercury_items
    monobank_accounts
    monobank_items
    onchain_wallet_accounts
    onchain_wallet_items
    plaid_accounts
    plaid_items
    questrade_accounts
    questrade_items
    redbark_accounts
    redbark_items
    sharesight_accounts
    sharesight_items
    simplefin_accounts
    simplefin_items
    snaptrade_accounts
    snaptrade_items
    sophtron_accounts
    sophtron_items
    subscriptions
    sync_schedules
    trade_republic_accounts
    trade_republic_items
    trading212_accounts
    trading212_items
    truelayer_accounts
    truelayer_items
    up_accounts
    up_items
    wise_accounts
    wise_items
  ].freeze

  DROPPED_SETTINGS = %w[
    brand_fetch_client_id
    brand_fetch_high_res_logos
    plaid_eu_secret
    plaid_secret
    syncs_include_pending
  ].freeze

  def up
    remove_foreign_key :accounts, :plaid_accounts, if_exists: true
    remove_foreign_key :accounts, :simplefin_accounts, if_exists: true

    remove_column :accounts, :plaid_account_id, if_exists: true
    remove_column :accounts, :simplefin_account_id, if_exists: true
    remove_column :accounts, :enable_category_matcher, if_exists: true
    remove_column :entries, :plaid_id, if_exists: true
    remove_column :families, :stripe_customer_id, if_exists: true

    # Preserve account history while detaching links to records about to be dropped.
    execute "UPDATE holdings SET account_provider_id = NULL WHERE account_provider_id IS NOT NULL"
    execute "DELETE FROM account_providers"

    execute <<~SQL.squish
      UPDATE syncs SET parent_id = NULL
      WHERE syncable_type IN ('Family', 'Account')
        AND parent_id IN (SELECT id FROM syncs WHERE syncable_type NOT IN ('Family', 'Account'))
    SQL
    execute "DELETE FROM syncs WHERE syncable_type NOT IN ('Family', 'Account')"

    DROPPED_TABLES.each { |table| drop_table table, if_exists: true, force: :cascade }

    execute <<~SQL.squish
      UPDATE accounts SET logo_selection = 'automatic' WHERE logo_selection <> 'automatic'
    SQL
    execute <<~SQL.squish
      DELETE FROM settings WHERE var IN (#{DROPPED_SETTINGS.map { |var| connection.quote(var) }.join(", ")})
    SQL
  end

  def down
    raise ActiveRecord::IrreversibleMigration
  end
end
