# frozen_string_literal: true

require "test_helper"

class KrakenAccount::HoldingsProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @family.update!(currency: "USD")
    @item = KrakenItem.create!(
      family: @family,
      name: "Kraken",
      api_key: "k",
      api_secret: "s"
    )
    @kraken_account = @item.kraken_accounts.create!(
      name: "Kraken",
      account_id: "combined",
      account_type: "combined",
      currency: "USD",
      current_balance: 30_000,
      raw_payload: {
        "assets" => [
          { "symbol" => "BTC", "price_symbol" => "BTC", "balance" => "0.5", "price_usd" => "60000.0", "source" => "spot" }
        ]
      }
    )
    @account = Account.create!(
      family: @family,
      name: "Kraken",
      balance: 0,
      currency: "USD",
      accountable: Crypto.create!(subtype: "exchange")
    )
    @account_provider = AccountProvider.create!(account: @account, provider: @kraken_account)
    @security = Security.create!(ticker: "CRYPTO:BTC", name: "BTC", exchange_operating_mic: "XKRA", offline: true)
    KrakenAccount::SecurityResolver.stubs(:resolve).returns(@security)
  end

  test "imports holdings with account_provider_id" do
    import_adapter = mock
    import_adapter.expects(:import_holding).with(
      has_entries(
        security: @security,
        quantity: 0.5.to_d,
        amount: 30_000.to_d,
        currency: "USD",
        price: 60_000.to_d,
        external_id: "kraken_BTC_spot_#{Date.current}",
        account_provider_id: @account_provider.id,
        source: "kraken"
      )
    )
    Account::ProviderImportAdapter.stubs(:new).returns(import_adapter)

    KrakenAccount::HoldingsProcessor.new(@kraken_account).process
  end

  test "sums priced wallet lines of one asset into one holding at their balance-weighted price" do
    @kraken_account.update!(raw_payload: { "assets" => [
      { "symbol" => "ETH.B", "price_symbol" => "ETH", "balance" => "3.0", "price_usd" => "2500.0", "source" => "spot" },
      { "symbol" => "ETH", "price_symbol" => "ETH", "balance" => "1.0", "price_usd" => "2504.0", "source" => "spot" },
      { "symbol" => "DOT28.S", "price_symbol" => "DOT28", "balance" => "100.0", "price_usd" => nil, "source" => "spot" },
      { "symbol" => "DOT", "price_symbol" => "DOT", "balance" => "2.0", "price_usd" => "5.0", "source" => "spot" }
    ] })
    import_adapter = mock
    import_adapter.expects(:import_holding).once.with(
      has_entries(quantity: 4.to_d, amount: 10_004.to_d, price: 2501.to_d, external_id: "kraken_ETH_spot_#{Date.current}")
    )
    import_adapter.expects(:import_holding).once.with(
      has_entries(quantity: 2.to_d, amount: 10.to_d, external_id: "kraken_DOT_spot_#{Date.current}")
    )
    Account::ProviderImportAdapter.stubs(:new).returns(import_adapter)

    KrakenAccount::HoldingsProcessor.new(@kraken_account).process
  end

  # Fiat at the exchange is cash the ledger already moved. Held as a holding
  # too it is valued twice, and it can never be reversed into history because
  # no trade ever moves it.
  test "does not import a fiat balance as a holding" do
    @kraken_account.update!(raw_payload: { "assets" => [
      { "symbol" => "EUR", "price_symbol" => "EUR", "balance" => "500", "price_usd" => "1.1", "source" => "spot" },
      { "symbol" => "ZUSD", "price_symbol" => "USD", "balance" => "50", "price_usd" => "1.0", "source" => "spot" }
    ] })
    import_adapter = mock
    import_adapter.expects(:import_holding).never
    Account::ProviderImportAdapter.stubs(:new).returns(import_adapter)

    KrakenAccount::HoldingsProcessor.new(@kraken_account).process
  end

  test "does not overwrite a different provider holding with the same security/date/currency" do
    binance_item = BinanceItem.create!(family: @family, name: "Binance", api_key: "b", api_secret: "s")
    binance_account = binance_item.binance_accounts.create!(name: "Binance", account_type: "combined", currency: "USD")
    binance_provider = AccountProvider.create!(account: @account, provider: binance_account)
    existing = @account.holdings.create!(
      security: @security,
      qty: 0.25,
      amount: 15_000,
      currency: "USD",
      date: Date.current,
      price: 60_000,
      account_provider_id: binance_provider.id
    )

    assert_no_difference -> { @account.holdings.count } do
      KrakenAccount::HoldingsProcessor.new(@kraken_account).process
    end

    assert_equal binance_provider.id, existing.reload.account_provider_id
    assert_nil existing.external_id
    assert_nil @account.holdings.find_by(external_id: "kraken_BTC_spot_#{Date.current}")
  end

  test "drops a past snapshot taken before a trade later that day" do
    yesterday = Date.current - 1
    overtaken = snapshot_holding(date: yesterday, taken_at: yesterday.in_time_zone + 2.hours)
    untouched_day = snapshot_holding(date: yesterday - 1, taken_at: (yesterday - 1).in_time_zone + 2.hours)
    @kraken_account.update!(raw_transactions_payload: { "ledgers" => {
      "L1" => ledger("receive", "XXBT", yesterday.in_time_zone + 15.hours),
      "L2" => ledger("spend", "ZEUR", yesterday.in_time_zone + 15.hours)
    } })
    trade_entry("kraken_ledger_L1", yesterday)

    KrakenAccount::HoldingsProcessor.new(@kraken_account).discard_overtaken_snapshots

    assert_not Holding.exists?(overtaken.id)
    assert Holding.exists?(untouched_day.id)
  end

  test "drops a past snapshot taken before a trade from the trades history" do
    yesterday = Date.current - 1
    overtaken = snapshot_holding(date: yesterday, taken_at: yesterday.in_time_zone + 2.hours)
    @kraken_account.update!(raw_transactions_payload: { "trades" => {
      "T1" => { "type" => "buy", "pair" => "XXBTZEUR", "time" => (yesterday.in_time_zone + 9.hours).to_f }
    } })
    trade_entry("kraken_trade_T1", yesterday)

    KrakenAccount::HoldingsProcessor.new(@kraken_account).discard_overtaken_snapshots

    assert_not Holding.exists?(overtaken.id)
  end

  test "reads the ledger type regardless of case" do
    yesterday = Date.current - 1
    overtaken = snapshot_holding(date: yesterday, taken_at: yesterday.in_time_zone + 2.hours)
    @kraken_account.update!(raw_transactions_payload: { "ledgers" => {
      "L1" => ledger("Receive", "XXBT", yesterday.in_time_zone + 15.hours)
    } })
    trade_entry("kraken_ledger_L1", yesterday)

    KrakenAccount::HoldingsProcessor.new(@kraken_account).discard_overtaken_snapshots

    assert_not Holding.exists?(overtaken.id)
  end

  test "keeps another security's snapshot on the day one security traded" do
    yesterday = Date.current - 1
    eth = Security.create!(ticker: "CRYPTO:ETH", name: "ETH", exchange_operating_mic: "XKRA", offline: true)
    overtaken = snapshot_holding(date: yesterday, taken_at: yesterday.in_time_zone + 2.hours)
    unmoved = snapshot_holding(date: yesterday, taken_at: yesterday.in_time_zone + 2.hours, security: eth)
    @kraken_account.update!(raw_transactions_payload: { "trades" => {
      "T1" => { "type" => "buy", "pair" => "XXBTZEUR", "time" => (yesterday.in_time_zone + 9.hours).to_f }
    } })
    trade_entry("kraken_trade_T1", yesterday)

    KrakenAccount::HoldingsProcessor.new(@kraken_account).discard_overtaken_snapshots

    assert_not Holding.exists?(overtaken.id)
    assert Holding.exists?(unmoved.id)
  end

  test "keeps a past snapshot whose later trade is not imported" do
    yesterday = Date.current - 1
    snapshot = snapshot_holding(date: yesterday, taken_at: yesterday.in_time_zone + 2.hours)
    @kraken_account.update!(raw_transactions_payload: { "trades" => {
      "T1" => { "type" => "buy", "pair" => "XXBTZEUR", "time" => (yesterday.in_time_zone + 9.hours).to_f }
    } })

    KrakenAccount::HoldingsProcessor.new(@kraken_account).discard_overtaken_snapshots

    assert Holding.exists?(snapshot.id)
  end

  test "keeps a past snapshot taken after that day's last trade" do
    yesterday = Date.current - 1
    current = snapshot_holding(date: yesterday, taken_at: yesterday.in_time_zone + 20.hours)
    @kraken_account.update!(raw_transactions_payload: {
      "trades" => { "T1" => { "type" => "buy", "pair" => "XXBTZEUR", "time" => (yesterday.in_time_zone + 15.hours).to_f } },
      "ledgers" => { "L1" => ledger("receive", "XXBT", yesterday.in_time_zone + 16.hours) }
    })
    trade_entry("kraken_trade_T1", yesterday)
    trade_entry("kraken_ledger_L1", yesterday)

    KrakenAccount::HoldingsProcessor.new(@kraken_account).discard_overtaken_snapshots

    assert Holding.exists?(current.id)
  end

  test "keeps a past snapshot when only staking rewards or transfers moved after it" do
    yesterday = Date.current - 1
    snapshot = snapshot_holding(date: yesterday, taken_at: yesterday.in_time_zone + 2.hours)
    @kraken_account.update!(raw_transactions_payload: { "ledgers" => {
      "L1" => ledger("staking", "XXBT", yesterday.in_time_zone + 15.hours),
      "L2" => ledger("transfer", "XXBT", yesterday.in_time_zone + 16.hours)
    } })
    trade_entry("kraken_ledger_L1", yesterday)
    trade_entry("kraken_ledger_L2", yesterday)

    KrakenAccount::HoldingsProcessor.new(@kraken_account).discard_overtaken_snapshots

    assert Holding.exists?(snapshot.id)
  end

  test "keeps a past snapshot the user locked" do
    yesterday = Date.current - 1
    locked = snapshot_holding(date: yesterday, taken_at: yesterday.in_time_zone + 2.hours)
    locked.update_columns(security_locked: true, updated_at: yesterday.in_time_zone + 2.hours)
    @kraken_account.update!(raw_transactions_payload: { "ledgers" => {
      "L1" => ledger("receive", "XXBT", yesterday.in_time_zone + 15.hours)
    } })
    trade_entry("kraken_ledger_L1", yesterday)

    KrakenAccount::HoldingsProcessor.new(@kraken_account).discard_overtaken_snapshots

    assert Holding.exists?(locked.id)
  end

  test "does not log raw asset payloads when holding import fails" do
    raw_asset = {
      "symbol" => "BTC",
      "price_symbol" => "BTC",
      "balance" => "0.5",
      "price_usd" => "60000.0",
      "source" => "spot",
      "account_balance_detail" => "sensitive payload"
    }
    @kraken_account.update!(raw_payload: { "assets" => [ raw_asset ] })
    failing_adapter = mock
    failing_adapter.stubs(:import_holding).raises(StandardError, "boom")
    Account::ProviderImportAdapter.stubs(:new).returns(failing_adapter)

    Rails.logger.expects(:error)
      .with("KrakenAccount::HoldingsProcessor - failed asset symbol=BTC: boom")

    KrakenAccount::HoldingsProcessor.new(@kraken_account).process
  end

  private

    def snapshot_holding(date:, taken_at:, security: @security)
      holding = @account.holdings.create!(
        security: security,
        qty: 0.5,
        amount: 30_000,
        currency: "USD",
        date: date,
        price: 60_000,
        external_id: "kraken_#{security.ticker.delete_prefix("CRYPTO:")}_spot_#{date}",
        account_provider_id: @account_provider.id
      )
      holding.update_columns(updated_at: taken_at)
      holding
    end

    def trade_entry(external_id, date, security: @security)
      @account.entries.create!(
        date: date,
        name: "Buy BTC",
        amount: 100,
        currency: "USD",
        external_id: external_id,
        source: "kraken",
        entryable: Trade.new(security: security, qty: 0.01, price: 10_000, currency: "USD")
      )
    end

    def ledger(type, asset, time)
      { "type" => type, "asset" => asset, "amount" => "1.0", "fee" => "0", "time" => time.to_f }
    end
end
