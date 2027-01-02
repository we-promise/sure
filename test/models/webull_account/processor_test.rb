# frozen_string_literal: true

require "test_helper"

class WebullAccount::ProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @webull_item = @family.webull_items.create!(name: "Webull", app_key: "key", app_secret: "secret")
    @webull_account = @webull_item.webull_accounts.create!(
      account_id: "ACC1",
      name: "Webull Cash ••0001",
      currency: "USD",
      current_balance: 1500,
      cash_balance: 250
    )
    @account = @family.accounts.create!(name: "Webull", balance: 0, currency: "USD", accountable: Investment.new)
    AccountProvider.create!(account: @account, provider: @webull_account)
    @webull_account.reload
  end

  test "anchors the balance on Webull's net liquidation value" do
    WebullAccount::Processor.new(@webull_account).process

    @account.reload
    assert_equal 1500, @account.balance.to_d
    assert_equal 250, @account.cash_balance.to_d
  end

  test "falls back to positions plus cash without a reported total" do
    @webull_account.update!(current_balance: nil, raw_holdings_payload: [
      { "symbol" => "VTI", "quantity" => "2", "last_price" => "250", "market_value" => "500" }
    ])

    WebullAccount::Processor.new(@webull_account).process

    assert_equal 750, @account.reload.balance.to_d
  end

  test "is a no-op when the account is not linked" do
    @webull_account.account_provider.destroy
    @webull_account.reload

    assert_nothing_raised { WebullAccount::Processor.new(@webull_account).process }
  end

  test "imports positions as holdings with cost basis" do
    @webull_account.update!(last_holdings_sync: Time.current, raw_holdings_payload: [
      { "symbol" => "AAPL", "symbol_name" => "Apple Inc", "quantity" => "10", "last_price" => "150",
        "market_value" => "1500", "cost_price" => "120", "currency" => "USD", "instrument_type" => "EQUITY" }
    ])

    WebullAccount::HoldingsProcessor.new(@webull_account).process

    holding = @account.reload.holdings.joins(:security).find_by(securities: { ticker: "AAPL" })
    assert_not_nil holding
    assert_equal 10, holding.qty.to_d
    assert_equal 1500, holding.amount.to_d
    assert_equal 120, holding.cost_basis.to_d
  end

  test "skips option and crypto positions" do
    @webull_account.update!(last_holdings_sync: Time.current, raw_holdings_payload: [
      { "symbol" => "AAPL", "quantity" => "1", "last_price" => "5", "instrument_type" => "OPTION" },
      { "symbol" => "BTCUSD", "quantity" => "1", "last_price" => "90000", "instrument_type" => "CRYPTO" }
    ])

    WebullAccount::HoldingsProcessor.new(@webull_account).process

    assert_empty @account.reload.holdings
  end

  test "does not restate a snapshot from an earlier day" do
    @webull_account.update!(last_holdings_sync: 2.days.ago, raw_holdings_payload: [
      { "symbol" => "AAPL", "quantity" => "10", "last_price" => "150", "market_value" => "1500" }
    ])

    WebullAccount::HoldingsProcessor.new(@webull_account).process

    assert_empty @account.reload.holdings
  end

  test "zeroes a position Webull no longer lists" do
    travel_to 1.day.ago do
      @webull_account.update!(last_holdings_sync: Time.current, raw_holdings_payload: [
        { "symbol" => "AAPL", "quantity" => "10", "last_price" => "150", "market_value" => "1500" }
      ])
      WebullAccount::HoldingsProcessor.new(@webull_account).process
    end
    assert_equal 1, @account.reload.current_holdings.count

    @webull_account.update!(last_holdings_sync: Time.current, raw_holdings_payload: [])
    WebullAccount::Processor.new(@webull_account).process

    assert_empty @account.reload.current_holdings
    assert_equal 0, @account.holdings.find_by!(date: Date.current).qty.to_d
  end

  test "keeps a locked cost basis when zeroing a position" do
    travel_to 1.day.ago do
      @webull_account.update!(last_holdings_sync: Time.current, raw_holdings_payload: [
        { "symbol" => "AAPL", "quantity" => "10", "last_price" => "150", "market_value" => "1500" }
      ])
      WebullAccount::HoldingsProcessor.new(@webull_account).process
    end
    aapl = @account.holdings.first.security
    @account.holdings.create!(security: aapl, date: Date.current, qty: 10, price: 150, amount: 1500, currency: "USD")
      .set_manual_cost_basis!(BigDecimal("99"))

    @webull_account.update!(last_holdings_sync: Time.current, raw_holdings_payload: [])
    WebullAccount::HoldingsProcessor.new(@webull_account).process

    holding = @account.holdings.find_by!(date: Date.current)
    assert_equal 0, holding.qty.to_d
    assert holding.cost_basis_locked?
  end

  test "imports filled orders as trades with signed quantities and fees" do
    @webull_account.update!(raw_activities_payload: [
      { "kind" => "order", "external_id" => "webull_order_1", "symbol" => "AAPL", "side" => "BUY",
        "filled_quantity" => "10", "filled_price" => "100", "filled_time" => "2026-03-02T15:30:00.000Z",
        "commission" => { "actual_commission" => "0.5" }, "fees" => [ { "actual_value" => "0.02" } ] },
      { "kind" => "order", "external_id" => "webull_order_2", "symbol" => "AAPL", "side" => "SELL",
        "filled_quantity" => "4", "filled_price" => "110", "filled_time_at" => "1772640000000" },
      { "kind" => "order", "external_id" => "webull_order_3", "symbol" => "AAPL", "side" => "BUY",
        "filled_quantity" => "1", "filled_price" => "100", "place_time_at" => "1772726400000" },
      { "kind" => "order", "external_id" => "webull_order_4", "symbol" => "AAPL", "side" => "SHORT",
        "filled_quantity" => "2", "filled_price" => "105", "filled_time_at" => "1772640000000" },
      { "kind" => "order", "external_id" => "webull_order_5", "symbol" => "AAPL", "side" => "BUY",
        "filled_quantity" => "1", "filled_price" => "0", "filled_time_at" => "1772640000000" }
    ])

    result = WebullAccount::ActivitiesProcessor.new(@webull_account).process

    assert_equal 3, result[:trades]
    assert_nil @account.entries.find_by(external_id: "webull_order_3")
    assert_nil @account.entries.find_by(external_id: "webull_order_5")
    buy = @account.entries.find_by(external_id: "webull_order_1", source: "webull")
    sell = @account.entries.find_by(external_id: "webull_order_2", source: "webull")
    assert_equal BigDecimal("1000.52"), buy.amount.to_d
    assert_equal 10, buy.entryable.qty.to_d
    assert_equal BigDecimal("0.52"), buy.entryable.fee.to_d
    assert_equal Date.new(2026, 3, 2), buy.date
    assert_equal(-440, sell.amount.to_d)
    assert_equal(-4, sell.entryable.qty.to_d)
    short = @account.entries.find_by(external_id: "webull_order_4", source: "webull")
    assert_equal(-210, short.amount.to_d)
    assert_equal(-2, short.entryable.qty.to_d)
    assert_equal "Sell", short.entryable.investment_activity_label
  end

  test "keeps a fill spanning days as one trade dated at its last execution" do
    order = { "kind" => "order", "external_id" => "webull_order_1", "symbol" => "AAPL", "side" => "BUY", "status" => "PARTIAL_FILLED",
              "filled_quantity" => "4", "filled_price" => "100", "filled_time_at" => "2026-03-02T15:30:00.000Z" }
    @webull_account.update!(raw_activities_payload: [ order ])
    WebullAccount::ActivitiesProcessor.new(@webull_account).process

    @webull_account.update!(raw_activities_payload: [
      order.merge("status" => "FILLED", "filled_quantity" => "10", "filled_price" => "103", "filled_time_at" => "2026-03-04T15:30:00.000Z")
    ])
    WebullAccount::ActivitiesProcessor.new(@webull_account).process

    entries = @account.entries.where(external_id: "webull_order_1", source: "webull")
    assert_equal 1, entries.count
    assert_equal Date.new(2026, 3, 4), entries.first.date
    assert_equal 10, entries.first.entryable.qty.to_d
    assert_equal 103, entries.first.entryable.price.to_d
  end

  test "imports cash activity with Sure's sign convention and skips trade settlements" do
    @webull_account.update!(raw_activities_payload: [
      { "kind" => "cash", "external_id" => "webull_cash_1", "activity_type" => "DIVIDENDS", "activity_sub_type" => "INCOME",
        "symbol" => "VTI", "net_amount" => "3.21", "trade_date" => "2026-03-05" },
      { "kind" => "cash", "external_id" => "webull_cash_2", "activity_type" => "TAX", "activity_sub_type" => "GP_TAX_WITHHELD",
        "net_amount" => "-0.48", "trade_date" => "2026-03-05" },
      { "kind" => "cash", "external_id" => "webull_cash_3", "activity_type" => "TRADE", "activity_sub_type" => "BUY",
        "symbol" => "VTI", "net_amount" => "-1000", "trade_date" => "2026-03-03" },
      { "kind" => "cash", "external_id" => "webull_cash_4", "activity_type" => "DEPOSIT", "activity_sub_type" => "ACH_REVERSE",
        "net_amount" => "-500", "trade_date" => "2026-03-06" },
      { "kind" => "cash", "external_id" => "webull_cash_5", "activity_type" => "FEES", "activity_sub_type" => "ADJUSTMENT",
        "net_amount" => "25", "trade_date" => "2026-03-06" }
    ])

    result = WebullAccount::ActivitiesProcessor.new(@webull_account).process

    assert_equal 4, result[:transactions]
    dividend = @account.entries.find_by(external_id: "webull_cash_1")
    tax = @account.entries.find_by(external_id: "webull_cash_2")
    assert_equal BigDecimal("-3.21"), dividend.amount.to_d
    assert_equal "Dividend", dividend.entryable.investment_activity_label
    assert_equal BigDecimal("0.48"), tax.amount.to_d
    assert_nil @account.entries.find_by(external_id: "webull_cash_3")
    assert_equal 500, @account.entries.find_by(external_id: "webull_cash_4").amount.to_d
    assert_equal(-25, @account.entries.find_by(external_id: "webull_cash_5").amount.to_d)
  end

  test "labels the cash activity types Webull reports" do
    labels = {
      %w[DIVIDENDS INCOME] => "Dividend",
      %w[DEPOSIT WIRE] => "Contribution",
      %w[TAX GP_TAX_WITHHELD] => "Fee",
      %w[TRADE BUY] => nil,
      %w[OPTION_EA OPTION_EXERCISE] => "Other"
    }

    labels.each do |(type, sub_type), label|
      actual = WebullAccount::ActivitiesProcessor.cash_label({ activity_type: type, activity_sub_type: sub_type })
      label.nil? ? assert_nil(actual, "#{type} #{sub_type}") : assert_equal(label, actual, "#{type} #{sub_type}")
    end
  end
end
