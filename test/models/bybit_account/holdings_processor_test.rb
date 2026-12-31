# frozen_string_literal: true

require "test_helper"

class BybitAccount::HoldingsProcessorTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @family.update!(currency: "USD")
    @item = BybitItem.create!(family: @family, name: "Bybit", api_key: "k", api_secret: "s")
    @bybit_account = @item.bybit_accounts.create!(
      name: "Bybit", account_id: "combined", account_type: "combined", currency: "USD", current_balance: 0,
      raw_payload: { "assets" => [
        asset("BTC", "0.5", "60000"),
        asset("DUST", "0.000000000000000123", "2"),
        asset("UNPRICED", "7", nil),
        asset("EUR", "500", "1.1")
      ] }
    )
    @account = Account.create!(family: @family, name: "Bybit", balance: 0, currency: "USD", accountable: Crypto.create!(subtype: "exchange"))
    @account_provider = AccountProvider.create!(account: @account, provider: @bybit_account)
  end

  test "imports one holding per priced coin, dust included, and none for fiat or unpriced coins" do
    BybitAccount::HoldingsProcessor.new(@bybit_account).process

    holdings = @account.holdings.where(account_provider_id: @account_provider.id).index_by { |holding| holding.security.ticker }
    assert_equal %w[CRYPTO:BTC CRYPTO:DUST], holdings.keys.sort
    btc = holdings["CRYPTO:BTC"]
    assert_equal [ "0.5".to_d, 30_000.to_d, 60_000.to_d, "USD" ], [ btc.qty, btc.amount, btc.price, btc.currency ]
    assert_equal "bybit_BTC_#{Date.current}", btc.external_id
    assert_equal "0.000000000000000123".to_d, holdings["CRYPTO:DUST"].qty
  end

  test "values holdings in the family currency" do
    @family.update!(currency: "EUR")
    @account.update!(currency: "EUR")
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: Date.current, rate: 0.9)

    BybitAccount::HoldingsProcessor.new(@bybit_account).process

    btc = @account.holdings.joins(:security).find_by!(securities: { ticker: "CRYPTO:BTC" })
    assert_equal [ 27_000.to_d, 54_000.to_d, "EUR" ], [ btc.amount, btc.price, btc.currency ]
  end

  test "keeps a past snapshot the user locked" do
    yesterday = Date.current - 1
    security = Onchain::SecurityResolver.resolve(symbol: "BTC", canonicalize: false)
    locked = @account.holdings.create!(security: security, qty: 1, amount: 1, currency: "USD", date: yesterday, price: 1,
                                       external_id: "bybit_BTC_#{yesterday}", account_provider_id: @account_provider.id)
    locked.update_columns(security_locked: true, updated_at: yesterday.in_time_zone + 2.hours)
    @bybit_account.update!(raw_transactions_payload: { "deposits" => {
      "d1" => { "id" => "d1", "coin" => "BTC", "amount" => "1", "status" => 3, "successAt" => ((yesterday.in_time_zone + 15.hours).to_f * 1000).to_i.to_s }
    } })
    @account.entries.create!(date: yesterday, name: "Deposit", amount: 0, currency: "USD", external_id: "bybit_deposit_d1", source: "bybit",
                             entryable: Trade.new(security: security, qty: 1, price: 1, currency: "USD", investment_activity_label: "Transfer"))

    BybitAccount::HoldingsProcessor.new(@bybit_account).discard_overtaken_snapshots

    assert Holding.exists?(locked.id)
  end

  private

    def asset(symbol, balance, price_usd)
      { "symbol" => symbol, "balance" => balance, "price_usd" => price_usd, "price_status" => price_usd ? "exact" : "missing" }
    end
end
