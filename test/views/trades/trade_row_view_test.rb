require "test_helper"

class TradeRowViewTest < ActionView::TestCase
  setup do
    @btc = Security.create!(ticker: "CRYPTO:BTC", exchange_operating_mic: Provider::BinancePublic::BINANCE_MIC, name: "Bitcoin")
  end

  test "a cash-neutral wallet transfer shows the units moved and their value instead of a zero amount" do
    entry = wallet_transfer(qty: BigDecimal("0.00102413"), price: 50_000)

    html = render(partial: "trades/trade", locals: { entry: entry })

    assert_includes html, "+0.00102413 BTC"
    assert_includes html, "≈ $51.21"
    assert_not_includes html, "$0.00"
  end

  test "an outgoing wallet transfer shows negative units" do
    entry = wallet_transfer(qty: BigDecimal("-0.5"), price: 40_000)

    html = render(partial: "trades/trade", locals: { entry: entry })

    assert_includes html, "-0.5 BTC"
    assert_includes html, "≈ $20,000.00"
  end

  test "a transfer priced in another currency shows its value in the account's currency" do
    entry = wallet_transfer(qty: BigDecimal("0.5"), price: 40_000, currency: "EUR", exchange_rate: 1.1)

    html = render(partial: "trades/trade", locals: { entry: entry })

    assert_includes html, "≈ $22,000.00"
  end

  test "a transfer with no rate to the account's currency shows its units alone" do
    entry = wallet_transfer(qty: BigDecimal("0.5"), price: 40_000, currency: "EUR")
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)

    html = render(partial: "trades/trade", locals: { entry: entry })

    assert_includes html, "+0.5 BTC"
    assert_not_includes html, "≈"
  end

  test "a quantity with 18 decimals is rounded on the row and kept whole in its tooltip" do
    entry = wallet_transfer(qty: BigDecimal("-0.058860579485956665"), price: 1_000)

    html = render(partial: "trades/trade", locals: { entry: entry })

    assert_includes html, ">-0.05886058 BTC<"
    assert_includes html, 'title="-0.058860579485956665 BTC"'
  end

  test "a trade that moved cash keeps showing its amount" do
    entry = accounts(:investment).entries.create!(
      name: "Buy AAPL",
      date: Date.current,
      amount: 2140,
      currency: "USD",
      entryable: Trade.new(qty: 10, price: 214, currency: "USD", security: securities(:aapl), investment_activity_label: "Buy")
    )

    html = render(partial: "trades/trade", locals: { entry: entry })

    assert_includes html, "-$2,140.00"
    assert_not_includes html, "≈"
  end

  private
    def wallet_transfer(qty:, price:, currency: "USD", exchange_rate: nil)
      trade = Trade.new(qty: qty, price: price, currency: currency, security: @btc, investment_activity_label: "Transfer")
      trade.exchange_rate = exchange_rate if exchange_rate

      accounts(:crypto).entries.create!(name: "Wallet transfer", date: Date.current, amount: 0, currency: "USD", entryable: trade)
    end
end
