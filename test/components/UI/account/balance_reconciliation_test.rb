require "test_helper"

class UI::Account::BalanceReconciliationTest < ActiveSupport::TestCase
  setup do
    @account = accounts(:crypto)
  end

  test "a wallet day shows coins received as transfers, apart from the market change" do
    items = items_for(start_non_cash_balance: 5295.95, non_cash_inflows: 57.53, net_market_flows: 8.05, balance: 5361.53)

    assert_equal [ "Start balance", "Transfers", "Market changes", "Final balance" ], items.map { |i| i[:label] }
    assert_equal 57.53, value(items, "Transfers")
    assert_equal 8.05, value(items, "Market changes")
  end

  test "coins sent show as negative transfers" do
    items = items_for(start_non_cash_balance: 1000, non_cash_outflows: 300, net_market_flows: 20, balance: 720)

    assert_equal(-300, value(items, "Transfers"))
  end

  test "a day with only buys or sells shows no transfers line" do
    items = items_for(start_cash_balance: 1000, cash_outflows: 500, non_cash_inflows: 500, balance: 1000)

    assert_includes items.map { |i| i[:label] }, "Buys"
    assert_not_includes items.map { |i| i[:label] }, "Transfers"
  end

  test "a day with a buy and a transfer shows the transfer on its own" do
    btc = Security.create!(ticker: "CRYPTO:BTC", exchange_operating_mic: Provider::BinancePublic::BINANCE_MIC, name: "Bitcoin")
    @account.entries.create!(
      name: "Received BTC", date: Date.current, amount: 0, currency: "USD",
      entryable: Trade.new(qty: BigDecimal("0.002"), price: 50_000, currency: "USD", security: btc, investment_activity_label: "Transfer")
    )

    # A 500 buy and a 100 transfer: the stored holdings inflow mixes both.
    items = items_for(start_cash_balance: 1000, cash_outflows: 500, non_cash_inflows: 600, balance: 1100)

    assert_equal(-500, value(items, "Buys"))
    assert_equal 100, value(items, "Transfers")
  end

  private
    def items_for(**attributes)
      balance = @account.balances.create!(
        { date: Date.current, currency: "USD", cash_balance: 0, start_cash_balance: 0, start_non_cash_balance: 0 }.merge(attributes)
      ).reload

      UI::Account::BalanceReconciliation.new(balance: balance, account: @account).reconciliation_items
    end

    def value(items, label)
      items.find { |i| i[:label] == label }[:value].amount
    end
end
