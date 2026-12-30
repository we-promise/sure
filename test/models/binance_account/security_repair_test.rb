# frozen_string_literal: true

require "test_helper"

class BinanceAccount::SecurityRepairTest < ActiveSupport::TestCase
  setup do
    stub_securities_providers("binance_public")
    @family = families(:dylan_family)
    @item = BinanceItem.create!(family: @family, name: "Binance", api_key: "k", api_secret: "s")
    @ba = @item.binance_accounts.create!(name: "Binance", account_type: "combined", currency: "USD")
    @account = Account.create!(family: @family, name: "Binance", balance: 0, currency: "USD",
                               accountable: Crypto.create!(subtype: "exchange"))
    @account_provider = AccountProvider.create!(account: @account, provider: @ba)
    @spot = { "BTCUSDT" => [ { "id" => 42 } ] }
  end

  test "moves a cached trade off a quoted pair" do
    pair = Security.create!(ticker: "BTCBRL", name: "BTC / BRL")
    entry = create_trade(pair)

    repair

    assert_equal "CRYPTO:BTC", entry.reload.entryable.security.ticker
  end

  test "brings back online the unpriced fallback a cached trade is on" do
    fallback = Security.create!(ticker: "CRYPTO:BTC", name: "BTC", exchange_operating_mic: "XBNC", offline: true)
    entry = create_trade(fallback)

    repair

    assert_equal fallback, entry.reload.entryable.security
    assert_not fallback.reload.offline?
    assert_equal "binance_public", fallback.price_provider
  end

  test "moves a cached trade from an unpriced fallback to the priced asset" do
    fallback = Security.create!(ticker: "CRYPTO:BTC", name: "BTC", exchange_operating_mic: "XBNC", offline: true)
    asset = Security.create!(ticker: "CRYPTO:BTC", name: "BTC", exchange_operating_mic: Onchain::SecurityResolver::EXCHANGE_MIC,
                             price_provider: "binance_public")
    entry = create_trade(fallback)

    repair

    assert_equal asset, entry.reload.entryable.security
  end

  test "moves the holding history so the position is not counted twice" do
    pair = Security.create!(ticker: "BTCUSD", name: "BTC")
    asset = Security.create!(ticker: "CRYPTO:BTC", name: "BTC", exchange_operating_mic: Onchain::SecurityResolver::EXCHANGE_MIC,
                             price_provider: "binance_public")
    create_trade(pair)
    moved = create_holding(pair, 2.days.ago.to_date, provider: true)
    calculated = create_holding(pair, 3.days.ago.to_date)
    duplicate = create_holding(pair, Date.current, provider: true)
    current = create_holding(asset, Date.current, provider: true, external_id: "binance_BTC_spot_today")
    shadowed = create_holding(asset, 2.days.ago.to_date)

    repair

    assert_equal asset, moved.reload.security
    assert_equal asset, moved.provider_security
    assert current.reload.persisted?
    assert_not Holding.exists?(duplicate.id)
    assert_not Holding.exists?(calculated.id)
    assert_not Holding.exists?(shadowed.id)
    assert_not @account.holdings.exists?(security: pair)
  end

  test "moves the holdings of an asset that was never traded" do
    pair = Security.create!(ticker: "ETHBRL", name: "ETH / BRL")
    holding = create_holding(pair, 1.day.ago.to_date, provider: true, external_id: "binance_ETH_spot_#{1.day.ago.to_date}")

    repair

    assert_equal "CRYPTO:ETH", holding.reload.security.ticker
  end

  test "leaves a holding the user mapped to a security alone" do
    pair = Security.create!(ticker: "ETHBRL", name: "ETH / BRL")
    holding = create_holding(pair, 1.day.ago.to_date, provider: true, external_id: "binance_ETH_spot_#{1.day.ago.to_date}")
    holding.update!(security_locked: true)

    repair

    assert_equal pair, holding.reload.security
  end

  test "undoes the trade moves when the holding cleanup fails" do
    pair = Security.create!(ticker: "BTCBRL", name: "BTC / BRL")
    entry = create_trade(pair)
    BinanceAccount::SecurityRepair.any_instance.stubs(:move_holdings).raises(ActiveRecord::StatementInvalid, "boom")

    assert_raises(ActiveRecord::StatementInvalid) { repair }

    assert_equal pair, entry.reload.entryable.security
  end

  test "moves a calculated holding that carries a cost the user entered" do
    pair = Security.create!(ticker: "BTCUSD", name: "BTC")
    create_trade(pair)
    locked = create_holding(pair, 2.days.ago.to_date)
    locked.set_manual_cost_basis!(8)
    unlocked = create_holding(pair, 3.days.ago.to_date)

    repair

    assert_equal "CRYPTO:BTC", locked.reload.security.ticker
    assert locked.cost_basis_locked?
    assert_equal 8, locked.cost_basis
    assert_not Holding.exists?(unlocked.id)
  end

  test "keeps the cost the user entered on a calculated row a provider row replaces" do
    pair = Security.create!(ticker: "BTCUSD", name: "BTC")
    asset = asset_security("BTC")
    create_trade(pair)
    moved = create_holding(pair, 2.days.ago.to_date, provider: true)
    replaced = create_holding(asset, 2.days.ago.to_date)
    replaced.set_manual_cost_basis!(8)

    repair

    assert_not Holding.exists?(replaced.id)
    assert_equal asset, moved.reload.security
    assert moved.cost_basis_locked?
    assert_equal 8, moved.cost_basis
  end

  test "keeps a row the user tied to the asset over the one it would replace" do
    pair = Security.create!(ticker: "BTCUSD", name: "BTC")
    asset = asset_security("BTC")
    create_trade(pair)
    duplicate = create_holding(pair, 2.days.ago.to_date, provider: true)
    tied = create_holding(asset, 2.days.ago.to_date)
    tied.update!(security_locked: true)

    repair

    assert tied.reload.security_locked?
    assert_equal asset, tied.security
    assert_not Holding.exists?(duplicate.id)
  end

  private
    def asset_security(symbol)
      Security.create!(ticker: "CRYPTO:#{symbol}", name: symbol, exchange_operating_mic: Onchain::SecurityResolver::EXCHANGE_MIC,
                       price_provider: "binance_public")
    end

    def repair
      BinanceAccount::SecurityRepair.new(@ba, spot: @spot, futures: {}, p2p: []).run
    end

    def create_trade(security)
      @account.entries.create!(date: 5.days.ago.to_date, name: "Buy BTC", amount: 10, currency: "USD",
        external_id: "binance_spot_BTCUSDT_42", source: "binance",
        entryable: Trade.new(security: security, qty: 1, price: 10, currency: "USD", investment_activity_label: "Buy"))
    end

    def create_holding(security, date, provider: false, external_id: nil)
      external_id ||= "binance_BTC_spot_#{date}" if provider
      @account.holdings.create!(
        security: security, date: date, qty: 1, price: 10, amount: 10, currency: "USD",
        account_provider_id: provider ? @account_provider.id : nil,
        provider_security: provider ? security : nil,
        external_id: external_id
      )
    end
end
