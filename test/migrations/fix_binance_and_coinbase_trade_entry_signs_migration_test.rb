# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261230090000_fix_binance_and_coinbase_trade_entry_signs")

class FixBinanceAndCoinbaseTradeEntrySignsMigrationTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @account = accounts(:investment)
    @security = Security.create!(ticker: "CRYPTO:BTC", name: "BTC", offline: true)
  end

  test "flips Binance and Coinbase trades whose amount disagrees with the quantity" do
    binance_buy = trade_entry("binance", "binance_spot_BTCUSDT_1", qty: 0.1, amount: -4000)
    binance_sell = trade_entry("binance", "binance_futures_BTCUSDT_2", qty: -0.1, amount: 4100, label: "Sell")
    coinbase_buy = trade_entry("coinbase", "coinbase_txn_abc", qty: 0.01, amount: -500)
    legacy_sell = trade_entry("coinbase", "coinbase_sell_def", qty: -0.01, amount: 520, label: "Sell")

    run_migration

    assert_equal 4000, binance_buy.reload.amount
    assert_equal(-4100, binance_sell.reload.amount)
    assert_equal 500, coinbase_buy.reload.amount
    assert_equal(-520, legacy_sell.reload.amount)
  end

  test "flips Coinbase buys and sells stored without a label, and only those that disagree" do
    buy = trade_entry("coinbase", "coinbase_txn_abc", qty: 0.01, amount: -500, label: nil, name: "Buy 0.01 CRYPTO:BTC")
    legacy_buy = trade_entry("coinbase", "coinbase_buy_abc", qty: 0.01, amount: -500, label: nil)
    legacy_sell = trade_entry("coinbase", "coinbase_sell_abc", qty: -0.01, amount: 520, label: nil)
    right = trade_entry("coinbase", "coinbase_txn_def", qty: -0.01, amount: -520, label: nil, name: "Sell 0.01 CRYPTO:BTC")

    run_migration

    assert_equal [ 500, 500, -520, -520 ], [ buy, legacy_buy, legacy_sell, right ].map { |entry| entry.reload.amount }
  end

  test "leaves a reward whose label the user cleared before unlocking it" do
    reward = trade_entry("coinbase", "coinbase_txn_reward", qty: 0.001, amount: -66, label: "Dividend", name: "Received 0.001 CRYPTO:BTC (Staking reward)")
    reward.trade.update!(investment_activity_label: "")
    reward.mark_user_modified!
    reward.unlock_for_sync!

    run_migration

    assert_equal(-66, reward.reload.amount)
  end

  test "leaves transfers and rows with no amount or quantity" do
    transfer = trade_entry("coinbase", "coinbase_txn_send", qty: 0.01, amount: -500, label: "Transfer")
    free = trade_entry("coinbase", "coinbase_txn_free", qty: 0.01, amount: 0)
    cash_only = trade_entry("coinbase", "coinbase_txn_cash", qty: 0, amount: -500)

    run_migration

    assert_equal [ -500, 0, -500 ], [ transfer, free, cash_only ].map { |entry| entry.reload.amount }
  end

  test "keeps the magnitude, currency, quantity, price and fee" do
    buy = trade_entry("binance", "binance_spot_BTCEUR_1", qty: 0.1, amount: BigDecimal("-4000.1234"), currency: "EUR", fee: 4)
    before = buy.attributes.except("amount")
    trade_before = buy.trade.attributes

    run_migration

    assert_equal BigDecimal("4000.1234"), buy.reload.amount
    assert_equal before, buy.attributes.except("amount")
    assert_equal trade_before, buy.trade.attributes
  end

  test "queues one full balance rebuild for each corrected account, and none for the others" do
    trade_entry("coinbase", "coinbase_txn_a", qty: 0.01, amount: -500)
    trade_entry("coinbase", "coinbase_txn_b", qty: 0.01, amount: -500)
    trade_entry("coinbase", "coinbase_txn_c", qty: 0.01, amount: 500, account: accounts(:crypto))

    assert_difference -> { @account.syncs.count } => 1, -> { Sync.count } => 1 do
      assert_enqueued_jobs(1, only: SyncJob) { 2.times { run_migration } }
    end
    assert_nil @account.syncs.ordered.first.window_start_date
  end

  test "a sync already running, which may have read the inverted rows, is followed by another" do
    trade_entry("coinbase", "coinbase_txn_a", qty: 0.01, amount: -500)
    running = @account.syncs.create!(status: "syncing", syncing_at: Time.current)

    run_migration

    assert running.reload.full_resync_requested
  end

  test "a running sync that finishes before it can be asked to run again is followed by a new one" do
    trade_entry("coinbase", "coinbase_txn_a", qty: 0.01, amount: -500)
    running = @account.syncs.create!(status: "syncing", syncing_at: Time.current)
    Sync.any_instance.stubs(:request_full_resync_while_running)
      .with { running.update_columns(status: "completed") }.returns(false)

    assert_difference -> { @account.syncs.count }, 1 do
      run_migration
    end
    assert @account.syncs.ordered.first.pending?
  end

  test "keeps the correction when no sync can be queued" do
    buy = trade_entry("coinbase", "coinbase_txn_a", qty: 0.01, amount: -500)
    Account.any_instance.stubs(:sync_later).raises(RedisClient::CannotConnectError)

    run_migration

    assert_equal 500, buy.reload.amount
  end

  test "the queued sync rebuilds the whole balance history" do
    account = crypto_account
    trade_entry("coinbase", "coinbase_txn_buy", qty: 0.01, amount: -400, account: account, date: 20.days.ago.to_date)
    trade_entry("coinbase", "coinbase_txn_sell", qty: -0.004, amount: 160, label: "Sell", account: account, date: 10.days.ago.to_date)
    account.syncs.ordered.first.perform
    assert_equal [ -240, 160, 0 ], cash_on(account, 25, 15, 5)

    perform_enqueued_jobs(only: SyncJob) { run_migration }

    assert_equal [ 240, -160, 0 ], cash_on(account, 25, 15, 5)
    assert_equal [ 240, 240, 240, 240 ], [ 25, 15, 5, 0 ].map { |days| account.balances.find_by!(date: days.days.ago.to_date).end_balance }
    assert_equal [ 240, 0 ], [ account.reload.balance, account.cash_balance ]
  end

  test "leaves an entry that already agrees, so it can run twice" do
    buy = trade_entry("binance", "binance_spot_BTCUSDT_1", qty: 0.1, amount: 4000)

    run_migration
    run_migration

    assert_equal 4000, buy.reload.amount
  end

  test "leaves an entry the user edited" do
    buy = trade_entry("coinbase", "coinbase_txn_abc", qty: 0.01, amount: -500, user_modified: true)

    run_migration

    assert_equal(-500, buy.reload.amount)
  end

  test "leaves Coinbase income, Binance P2P and other providers' trades" do
    reward = trade_entry("coinbase", "coinbase_txn_reward", qty: 0.001, amount: -66, label: "Dividend")
    p2p = trade_entry("binance", "binance_p2p_123", qty: 0.1, amount: -4000)
    kraken = trade_entry("kraken", "kraken_trade_xyz", qty: 0.1, amount: -4000)

    run_migration

    assert_equal(-66, reward.reload.amount)
    assert_equal(-4000, p2p.reload.amount)
    assert_equal(-4000, kraken.reload.amount)
  end

  private
    def trade_entry(source, external_id, qty:, amount:, label: "Buy", user_modified: false, account: @account, date: Date.current, currency: "USD", fee: 0, name: "Trade")
      account.entries.create!(
        date: date,
        name: name,
        amount: amount,
        currency: currency,
        source: source,
        external_id: external_id,
        user_modified: user_modified,
        entryable: Trade.new(security: @security, qty: qty, price: 40_000, currency: currency, fee: fee, investment_activity_label: label)
      )
    end

    # A linked wallet holding 0.006 BTC at a constant price of 40,000.
    def crypto_account
      Account::MarketDataImporter.any_instance.stubs(:import_all)
      (31.days.ago.to_date..Date.current).each { |date| @security.prices.create!(date: date, price: 40_000, currency: "USD") }
      family = families(:dylan_family)
      account = family.accounts.create!(name: "Coinbase BTC", balance: 240, cash_balance: 0, currency: "USD", accountable: Crypto.new(subtype: "exchange"))
      wallet = CoinbaseItem.create!(family: family, name: "Coinbase", api_key: "k", api_secret: "s")
        .coinbase_accounts.create!(name: "BTC", account_id: "btc", currency: "BTC", current_balance: 0.006)
      link = AccountProvider.create!(account: account, provider: wallet)
      account.reload.set_opening_anchor_balance(balance: 0, date: 30.days.ago.to_date)
      account.holdings.create!(security: @security, date: Date.current, qty: 0.006, price: 40_000, amount: 240, currency: "USD", account_provider: link)
      account
    end

    def cash_on(account, *days)
      days.map { |ago| account.balances.find_by!(date: ago.days.ago.to_date).end_cash_balance }
    end

    def run_migration
      ActiveRecord::Migration.suppress_messages do
        FixBinanceAndCoinbaseTradeEntrySigns.new.up
      end
    end
end
