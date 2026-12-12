require "test_helper"

class Balance::CashNeutralTransfersTest < ActiveSupport::TestCase
  setup do
    @account = accounts(:crypto)
    @btc = Security.create!(ticker: "CRYPTO:BTC", exchange_operating_mic: Provider::BinancePublic::BINANCE_MIC, name: "Bitcoin")
  end

  test "nets the day's received and sent units at their own price" do
    transfer(qty: BigDecimal("0.002"), price: 50_000)
    transfer(qty: BigDecimal("-0.001"), price: 50_000)

    assert_equal Money.new(50, "USD"), Balance::CashNeutralTransfers.new(@account).net_on(Date.current)
  end

  test "ignores trades that moved cash" do
    transfer(qty: BigDecimal("0.002"), price: 50_000, amount: 100)

    assert_equal Money.new(0, "USD"), Balance::CashNeutralTransfers.new(@account).net_on(Date.current)
  end

  test "skips an entry the balance calculation drops for lack of an exchange rate" do
    # Entry in EUR with no EUR->USD rate: SyncCache leaves it out, so the
    # breakdown must not count it either, even though its trade is in USD.
    transfer(qty: BigDecimal("0.002"), price: 50_000, entry_currency: "EUR")
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)

    assert_equal Money.new(0, "USD"), Balance::CashNeutralTransfers.new(@account).net_on(Date.current)
  end

  test "values a foreign-priced transfer at its stored rate, as the activity row does" do
    entry = transfer(qty: BigDecimal("0.002"), price: 50_000, trade_currency: "EUR", exchange_rate: 1.2)
    ExchangeRate.expects(:find_or_fetch_rate).never

    assert_equal Money.new(120, "USD"), Balance::CashNeutralTransfers.new(@account).net_on(Date.current)
    assert_equal Money.new(120, "USD"), entry.entryable.units_value_money
  end

  private
    def transfer(qty:, price:, amount: 0, entry_currency: "USD", trade_currency: "USD", exchange_rate: nil)
      trade = Trade.new(qty: qty, price: price, currency: trade_currency, security: @btc, investment_activity_label: "Transfer")
      trade.exchange_rate = exchange_rate if exchange_rate

      @account.entries.create!(
        name: "Wallet transfer",
        date: Date.current,
        amount: amount,
        currency: entry_currency,
        entryable: trade
      )
    end
end
