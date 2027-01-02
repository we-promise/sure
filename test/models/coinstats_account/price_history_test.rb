require "test_helper"

class CoinstatsAccount::PriceHistoryTest < ActiveSupport::TestCase
  setup do
    @item = CoinstatsItem.create!(family: families(:dylan_family), name: "CoinStats", api_key: "test_api_key_123")
    @security = Security.create!(ticker: "CRYPTO:ETH", offline: true)
    @coinstats_account = create_wallet_coin("ethereum")
    import_movement(@coinstats_account, 3.days.ago.to_date)
  end

  test "stores daily prices from the day before the first transaction up to yesterday" do
    store chart(5 => 90, 4 => 100, 3 => 110, 2 => 120, 1 => 130, 0 => 140)

    assert_equal({ 4 => 100, 3 => 110, 2 => 120, 1 => 130 }, stored_prices)
    assert_equal [ "USD" ], @security.prices.distinct.pluck(:currency)
  end

  test "keeps prices stored already" do
    @security.prices.create!(date: 2.days.ago.to_date, price: 121, currency: "USD", provisional: true, carried_forward: true)

    store chart(4 => 100, 3 => 110, 2 => 120, 1 => 130)

    assert_equal({ 4 => 100, 3 => 110, 2 => 121, 1 => 130 }, stored_prices)
  end

  test "leaves a coin that a securities provider quotes to the provider" do
    @security.prices.create!(date: 2.days.ago.to_date, price: 121, currency: "USD")

    store chart(4 => 100, 3 => 110, 2 => 120, 1 => 130)

    assert_equal({ 2 => 121 }, stored_prices)
    assert_not price_history.needed?
  end

  test "is needed again only once older transactions turn up" do
    assert price_history.needed?

    store chart(4 => 100)
    assert_not price_history.needed?

    import_movement(@coinstats_account, 1.day.ago.to_date)
    assert_not price_history.needed?

    import_movement(@coinstats_account, 6.days.ago.to_date)
    assert price_history.needed?

    store chart(7 => 80, 6 => 85, 5 => 90, 4 => 100)
    assert_equal({ 7 => 80, 6 => 85, 5 => 90, 4 => 100 }, stored_prices)
    assert_not price_history.needed?
  end

  test "is not asked for again when the coin has no chart" do
    import_holding

    store []

    assert_empty stored_prices
    assert_not price_history.needed?
  end

  # It has no prices to make the shared security its own with, and another coin's would
  # value it from then on.
  test "a coin with no prices to store doesn't wait on a shared security for another coin's" do
    holding = import_holding

    # The 10-day-old price is from before the coin was linked to the wallet.
    store chart(10 => 0.02, 4 => 0.0000001, 3 => 0.0000002)

    assert_equal "CRYPTO:ETH:ETHEREUM", holding.reload.security.ticker
    assert_empty stored_prices
  end

  test "stays on the security of its own when asked again" do
    holding = import_holding
    store []
    own_security = holding.reload.security
    Account::ProviderImportAdapter.new(@coinstats_account.account).import_trade(
      security: own_security, quantity: 1, price: 100, amount: 0, currency: "USD", date: 10.days.ago.to_date,
      external_id: "coinstats_older", source: "coinstats", activity_label: "Transfer"
    )
    assert price_history.needed?

    store []

    assert_equal "CRYPTO:ETH:ETHEREUM", holding.reload.security.ticker
    assert_equal [ own_security ], @coinstats_account.account.trades.map(&:security).uniq
  end

  test "takes stored prices in another currency for another coin's" do
    @security.prices.create!(date: 3.days.ago.to_date, price: 95, currency: "EUR")
    holding = import_holding

    store chart(4 => 100, 3 => 110, 2 => 120, 1 => 130)

    assert_equal "CRYPTO:ETH:ETHEREUM", holding.reload.security.ticker
    assert_equal [ "EUR" ], @security.prices.distinct.pluck(:currency)
  end

  test "adds no prices to a security the user picked" do
    holding = import_holding
    holding.update!(security_locked: true)

    store chart(4 => 100, 3 => 110, 2 => 120, 1 => 130)

    assert_equal @security, holding.reload.security
    assert_empty stored_prices
    assert_not price_history.needed?
  end

  test "is not needed for exchange accounts or coins that never moved" do
    assert_not CoinstatsAccount::PriceHistory.new(create_wallet_coin("bitcoin")).needed?

    @coinstats_account.update!(raw_payload: { source: "exchange", portfolio_id: "portfolio_123" })
    assert_not price_history.needed?
  end

  test "gives a coin its own security when another coin's prices are stored under its symbol" do
    store_prices(5, days_ago: [ 4, 3, 2 ])
    holding = import_holding

    store chart(4 => 100, 3 => 110, 2 => 120, 1 => 130)

    own_security = holding.reload.security
    assert_equal [ "CRYPTO:ETH:ETHEREUM", true ], [ own_security.ticker, own_security.offline? ]
    assert_equal({ 4 => 100, 3 => 110, 2 => 120, 1 => 130 }, stored_prices(own_security))
    assert_equal({ 4 => 5, 3 => 5, 2 => 5 }, stored_prices)
    assert_equal [ own_security ], @coinstats_account.account.trades.map(&:security).uniq
    assert_equal [ own_security, false ], [ holding.provider_security, holding.security_locked? ]
    assert_not price_history.needed?
  end

  test "takes stored prices it can't compare for another coin's" do
    store_prices(5, days_ago: [ 10 ])
    holding = import_holding

    store chart(4 => 100, 3 => 110, 2 => 120, 1 => 130)

    assert_equal "CRYPTO:ETH:ETHEREUM", holding.reload.security.ticker
    assert_equal({ 10 => 5 }, stored_prices)
  end

  test "compares stored prices with the whole chart and with the price now" do
    store_prices(52, days_ago: [ 10 ])
    store_prices(141, days_ago: [ 0 ])
    @coinstats_account.update!(raw_payload: @coinstats_account.raw_payload.merge("price" => 140))
    holding = import_holding

    store chart(10 => 50, 4 => 100, 3 => 110)

    assert_equal @security, holding.reload.security
    assert_equal({ 10 => 52, 4 => 100, 3 => 110, 0 => 141 }, stored_prices)
  end

  test "takes a price stored for today that is far from the coin's for another coin's" do
    store_prices(5, days_ago: [ 0 ])
    @coinstats_account.update!(raw_payload: @coinstats_account.raw_payload.merge("price" => 140))
    holding = import_holding

    store chart(4 => 100, 3 => 110)

    assert_equal "CRYPTO:ETH:ETHEREUM", holding.reload.security.ticker
  end

  test "asks again when there is no holding to move to a security of its own yet" do
    store_prices(5, days_ago: [ 4, 3, 2 ])

    store chart(4 => 100, 3 => 110, 2 => 120, 1 => 130)
    assert price_history.needed?
    assert_equal({ 4 => 5, 3 => 5, 2 => 5 }, stored_prices)

    holding = import_holding
    store chart(4 => 100, 3 => 110, 2 => 120, 1 => 130)
    assert_equal "CRYPTO:ETH:ETHEREUM", holding.reload.security.ticker
    assert_not price_history.needed?
  end

  test "gives a coin without a chart its own security too" do
    store_prices(5, days_ago: [ 4, 3, 2 ])
    holding = import_holding

    store []

    assert_equal "CRYPTO:ETH:ETHEREUM", holding.reload.security.ticker
  end

  test "keeps sharing a security whose prices are this coin's" do
    store_prices(104, days_ago: [ 4, 3 ])
    @security.prices.create!(date: 2.days.ago.to_date, price: 5, currency: "USD")
    holding = import_holding

    store chart(4 => 100, 3 => 110, 2 => 120, 1 => 130)

    assert_equal @security, holding.reload.security
  end

  test "keeps a security the user picked" do
    store_prices(5, days_ago: [ 4, 3, 2 ])
    holding = import_holding
    holding.update!(security_locked: true)

    store chart(4 => 100, 3 => 110, 2 => 120, 1 => 130)

    assert_equal @security, holding.reload.security
    assert_equal({ 4 => 5, 3 => 5, 2 => 5 }, stored_prices)
  end

  test "leaves out prices the column would round far off" do
    store chart(4 => 0.0301, 3 => 0.00016, 2 => 0.0000001, 1 => nil)

    assert_equal({ 4 => BigDecimal("0.0301") }, stored_prices)
  end

  private
    def create_wallet_coin(coin_id)
      account = @item.family.accounts.create!(accountable: Crypto.new, name: coin_id, balance: 0, currency: "USD")
      @item.coinstats_accounts.create!(
        name: coin_id, currency: "USD", account_id: coin_id, raw_payload: { address: "0x123abc", blockchain: "ethereum" }
      ).tap { |coinstats_account| AccountProvider.create!(account: account, provider: coinstats_account) }
    end

    def import_movement(coinstats_account, date)
      Account::ProviderImportAdapter.new(coinstats_account.account).import_trade(
        security: @security, quantity: 1, price: 100, amount: 0, currency: "USD", date: date,
        external_id: "coinstats_#{date}", source: "coinstats", activity_label: "Transfer"
      )
    end

    def price_history
      CoinstatsAccount::PriceHistory.new(CoinstatsAccount.find(@coinstats_account.id))
    end

    def store(chart)
      price_history.store(chart)
    end

    def chart(prices_by_days_ago)
      prices_by_days_ago.map { |days, usd| [ days.days.ago.utc.change(hour: 9).to_i, usd, 0.05, 1 ] }
    end

    def import_holding
      Account::ProviderImportAdapter.new(@coinstats_account.account).import_holding(
        security: @security, quantity: 1, price: 140, amount: 140, currency: "USD", date: Date.current,
        external_id: "coinstats_holding_#{Date.current}", source: "coinstats", account_provider_id: @coinstats_account.account_provider.id
      )
    end

    def store_prices(price, days_ago:)
      days_ago.each { |days| @security.prices.create!(date: days.days.ago.to_date, price: price, currency: "USD", provisional: true, carried_forward: true) }
    end

    def stored_prices(security = @security)
      security.prices.order(:date).to_h { |price| [ (Date.current - price.date).to_i, price.price ] }
    end
end
