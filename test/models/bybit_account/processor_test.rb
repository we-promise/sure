# frozen_string_literal: true

require "test_helper"

class BybitAccount::ProcessorTest < ActiveSupport::TestCase
  TRADED_AT = Time.zone.parse("2025-06-10 09:30:00")

  setup do
    @family = families(:dylan_family)
    @family.update!(currency: "USD")
    @item = BybitItem.create!(family: @family, name: "Bybit", api_key: "k", api_secret: "s")
    @bybit_account = @item.bybit_accounts.create!(
      name: "Bybit", account_id: "combined", account_type: "combined", currency: "USD", current_balance: 1000,
      raw_payload: { "assets" => [], "instruments" => { "ALTUSDT" => %w[ALT USDT], "ALTBTC" => %w[ALT BTC], "ALTEUR" => %w[ALT EUR] } },
      raw_transactions_payload: {}
    )
    @account = Account.create!(family: @family, name: "Bybit", balance: 0, currency: "USD", accountable: Crypto.create!(subtype: "exchange"))
    @account_provider = AccountProvider.create!(account: @account, provider: @bybit_account)
    Security.any_instance.stubs(:import_provider_prices)
  end

  test "a coin-for-stablecoin buy is two opposite trades that move no cash" do
    history(executions: [ execution("e1", side: "Buy", symbol: "ALTUSDT", qty: "200", value: "50", fee: "0.2", fee_coin: "ALT") ])

    process

    bought = entry("bybit_exec_e1_in")
    paid = entry("bybit_exec_e1_out")
    assert_equal [ "199.8".to_d, 50.to_d, "USD", "Buy" ], [ bought.trade.qty, bought.amount, bought.currency, bought.trade.investment_activity_label ]
    assert_equal security("ALT"), bought.trade.security
    assert_equal [ -50.to_d, -50.to_d, "Sell" ], [ paid.trade.qty, paid.amount, paid.trade.investment_activity_label ]
    assert_equal security("USDT"), paid.trade.security
    assert_equal 0, bought.amount + paid.amount
    assert_equal TRADED_AT.to_date, bought.date
    assert_equal "Buy 199.8 ALT", bought.name
  end

  test "a sell for a stablecoin nets the quote-coin fee out of what is received" do
    history(executions: [ execution("e1", side: "Sell", symbol: "ALTUSDT", qty: "100", value: "30", fee: "0.03", fee_coin: "USDT") ])

    process

    assert_equal [ -100.to_d, "-29.97".to_d ], [ entry("bybit_exec_e1_out").trade.qty, entry("bybit_exec_e1_out").amount ]
    assert_equal [ "29.97".to_d, "29.97".to_d ], [ entry("bybit_exec_e1_in").trade.qty, entry("bybit_exec_e1_in").amount ]
  end

  test "a coin-for-coin trade is valued at a coin's price that day" do
    security("BTC").prices.create!(date: TRADED_AT.to_date, price: 60_000, currency: "USD")
    history(executions: [ execution("e1", side: "Buy", symbol: "ALTBTC", qty: "1000", value: "0.01", fee: "0", fee_coin: "ALT") ])

    process

    assert_equal 600.to_d, entry("bybit_exec_e1_in").amount
    assert_equal [ "-0.01".to_d, -600.to_d ], [ entry("bybit_exec_e1_out").trade.qty, entry("bybit_exec_e1_out").amount ]
  end

  test "a coin-for-coin trade with no price for either coin waits and is logged" do
    history(executions: [ execution("e1", side: "Buy", symbol: "ALTBTC", qty: "1000", value: "0.01") ])

    assert_difference -> { DebugLogEntry.where(provider_key: "bybit").count }, 1 do
      process
    end
    assert_not @account.entries.exists?(source: "bybit")
  end

  test "a trade against fiat is one trade whose amount is the fiat" do
    history(executions: [ execution("e1", side: "Buy", symbol: "ALTEUR", qty: "10", value: "20", fee: "0.01", fee_coin: "ALT") ])

    process

    bought = entry("bybit_exec_e1_in")
    assert_equal [ "9.99".to_d, 20.to_d, "EUR" ], [ bought.trade.qty, bought.amount, bought.currency ]
    assert_not @account.entries.exists?(external_id: "bybit_exec_e1_out")
  end

  test "a convert is a swap like a trade" do
    security("FTM").prices.create!(date: TRADED_AT.to_date, price: "0.5", currency: "USD")
    history(converts: [ { "exchangeTxId" => "c1", "fromCoin" => "FTM", "toCoin" => "S", "fromAmount" => "40", "toAmount" => "40",
                          "exchangeStatus" => "success", "createdAt" => ms(TRADED_AT) } ])

    process

    assert_equal [ 40.to_d, 20.to_d ], [ entry("bybit_convert_c1_in").trade.qty, entry("bybit_convert_c1_in").amount ]
    assert_equal security("S"), entry("bybit_convert_c1_in").trade.security
    assert_equal [ -40.to_d, -20.to_d ], [ entry("bybit_convert_c1_out").trade.qty, entry("bybit_convert_c1_out").amount ]
  end

  test "a coin deposit moves units at that day's price and no cash" do
    security("ALT").prices.create!(date: TRADED_AT.to_date, price: "0.25", currency: "USD")
    history(deposits: [ { "id" => "d1", "coin" => "ALT", "amount" => "80", "status" => 3, "successAt" => ms(TRADED_AT) } ])

    process

    deposit = entry("bybit_deposit_d1")
    assert_equal [ 80.to_d, 0.to_d, "0.25".to_d, Trade::TRANSFER_LABEL ], [ deposit.trade.qty, deposit.amount, deposit.trade.price, deposit.trade.investment_activity_label ]
    assert_equal "Deposit 80 ALT", deposit.name
  end

  test "a withdrawal and its fee leave as two unit movements" do
    history(withdrawals: [ { "withdrawId" => "w1", "coin" => "ALT", "amount" => "50", "withdrawFee" => "1", "status" => "success", "createTime" => ms(TRADED_AT) } ])

    process

    assert_equal -50.to_d, entry("bybit_withdrawal_w1").trade.qty
    fee = entry("bybit_withdrawal_w1_fee")
    assert_equal [ -1.to_d, 0.to_d, "Fee" ], [ fee.trade.qty, fee.amount, fee.trade.investment_activity_label ]
  end

  test "a movement with no price yet is priced once one is found" do
    history(deposits: [ { "id" => "d1", "coin" => "ALT", "amount" => "80", "status" => 3, "successAt" => ms(TRADED_AT) } ])
    process
    assert entry("bybit_deposit_d1").trade.extra.dig("bybit", "price_missing")

    security("ALT").prices.create!(date: TRADED_AT.to_date, price: "0.3", currency: "USD")
    process

    trade = entry("bybit_deposit_d1").trade
    assert_equal "0.3".to_d, trade.price
    assert_nil trade.extra.dig("bybit", "price_missing")
  end

  test "a fiat deposit is cash in" do
    history(deposits: [ { "id" => "d1", "coin" => "EUR", "amount" => "100", "status" => 3, "successAt" => ms(TRADED_AT) } ])

    process

    deposit = entry("bybit_deposit_d1")
    assert_instance_of Transaction, deposit.entryable
    assert_equal [ -100.to_d, "EUR", "funds_movement" ], [ deposit.amount, deposit.currency, deposit.transaction.kind ]
  end

  test "importing twice creates each entry once" do
    history(executions: [ execution("e1", side: "Buy", symbol: "ALTUSDT", qty: "200", value: "50") ],
            deposits: [ { "id" => "d1", "coin" => "ALT", "amount" => "1", "status" => 3, "successAt" => ms(TRADED_AT) } ])

    process
    assert_no_difference -> { @account.entries.count } do
      process
    end
  end

  test "sets the account balance in the family currency and flags a stale rate" do
    @family.update!(currency: "EUR")
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: Date.current - 3, rate: 0.9)

    process

    @account.reload
    assert_equal 900.to_d, @account.balance
    assert_equal 0.to_d, @account.cash_balance
    assert_equal "EUR", @account.currency
    assert_equal true, @bybit_account.reload.extra.dig("bybit", "stale_rate")
    assert_includes @item.stale_rate_accounts, @bybit_account
  end

  test "drops a past snapshot overtaken by a trade once the trade is imported" do
    yesterday = Date.current - 1
    traded_at = yesterday.in_time_zone + 15.hours
    history(executions: [ execution("e1", side: "Buy", symbol: "ALTUSDT", qty: "200", value: "50").merge("execTime" => ms(traded_at)) ])
    snapshot = @account.holdings.create!(security: security("ALT"), qty: 5, amount: 1, currency: "USD", date: yesterday, price: "0.2",
                                         external_id: "bybit_ALT_#{yesterday}", account_provider_id: @account_provider.id)
    untouched = @account.holdings.create!(security: security("ETH"), qty: 1, amount: 1, currency: "USD", date: yesterday, price: 1,
                                          external_id: "bybit_ETH_#{yesterday}", account_provider_id: @account_provider.id)
    snapshot.update_columns(updated_at: yesterday.in_time_zone + 2.hours)
    untouched.update_columns(updated_at: yesterday.in_time_zone + 2.hours)

    process

    assert_not Holding.exists?(snapshot.id)
    assert Holding.exists?(untouched.id)
  end

  test "moves the opening anchor before the first imported entry" do
    old = 3.years.ago
    account = Account.create_from_bybit_account(@item.bybit_accounts.create!(name: "Old", account_id: "old", account_type: "combined", currency: "USD", current_balance: 0))
    bybit_account = @item.bybit_accounts.find_by!(account_id: "old")
    bybit_account.update!(raw_payload: @bybit_account.raw_payload, raw_transactions_payload: {
      "executions" => { "e1" => execution("e1", side: "Buy", symbol: "ALTEUR", qty: "1", value: "1").merge("execTime" => ms(old)) }
    })
    AccountProvider.create!(account: account, provider: bybit_account)

    BybitAccount::Processor.new(bybit_account.reload).process

    account = Account.find(account.id)
    assert_equal old.to_date.prev_day, account.opening_anchor_date
    assert_equal 0, account.opening_anchor_balance
  end

  private

    def process
      BybitAccount::Processor.new(@bybit_account.reload).process
    end

    def history(**histories)
      @bybit_account.update!(raw_transactions_payload: histories.transform_keys(&:to_s).transform_values { |rows|
        rows.index_by { |row| row["execId"] || row["exchangeTxId"] || row["withdrawId"] || row["id"] }
      })
    end

    def entry(external_id)
      @account.entries.find_by!(external_id: external_id)
    end

    def security(symbol)
      Onchain::SecurityResolver.resolve(symbol: symbol, canonicalize: false)
    end

    def ms(time)
      (time.to_f * 1000).to_i.to_s
    end

    def execution(id, side:, symbol:, qty:, value:, fee: "0", fee_coin: "ALT")
      { "execId" => id, "symbol" => symbol, "side" => side, "execQty" => qty, "execValue" => value,
        "execFee" => fee, "feeCurrency" => fee_coin, "execTime" => ms(TRADED_AT) }
    end
end
