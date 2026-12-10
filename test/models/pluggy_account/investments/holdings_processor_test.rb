require "test_helper"

# Pluggy's investments payload never sends a `price` field. The per-unit
# price is `value` (verified: quantity * value == amount for both stocks and
# fixed-income). Fixed-income holdings (CDB/LCI/LCA) carry no `code` or `isin`
# either -- only a unique holding `id` and a shared `name`/`issuer`. See
# app/models/pluggy_account/investments/holdings_processor.rb.
class PluggyAccount::Investments::HoldingsProcessorTest < ActiveSupport::TestCase
  test "imports a tickered holding using value as the unit price and the payload amount" do
    recorded = []
    fake_adapter = Object.new
    fake_adapter.define_singleton_method(:import_holding) { |**opts| recorded << opts; true }
    fake_account = OpenStruct.new(currency: "BRL", holdings: Holding.none)

    acct = pluggy_accounts(:one)
    acct.stubs(:current_account).returns(fake_account)
    acct.stubs(:account_provider).returns(OpenStruct.new(id: 42))
    acct.stubs(:raw_holdings_payload).returns([
      { "id" => "k1", "code" => "KNCR11", "isin" => "BRKNCRCTF000",
        "quantity" => 10, "value" => 107.6, "amount" => 1076, "currencyCode" => "BRL" }
    ])
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:import_adapter).returns(fake_adapter)
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:resolve_security).returns(securities(:aapl))

    PluggyAccount::Investments::HoldingsProcessor.new(acct).process

    assert_equal 1, recorded.size, "tickered holding (value, no price) should be imported"
    assert_equal 10, recorded.first[:quantity]
    assert_in_delta 107.6, recorded.first[:price], 0.0001, "price should come from value, not the absent price field"
    assert_in_delta 1076, recorded.first[:amount], 0.01, "amount should come from the payload"
    assert_equal "pluggy", recorded.first[:source]
    assert_equal 42, recorded.first[:account_provider_id]
  end

  test "imports a ticker-less fixed-income CDB using its holding id as the security ticker" do
    recorded = []
    fake_adapter = Object.new
    fake_adapter.define_singleton_method(:import_holding) { |**opts| recorded << opts; true }
    fake_account = OpenStruct.new(currency: "BRL", holdings: Holding.none)

    acct = pluggy_accounts(:one)
    acct.stubs(:current_account).returns(fake_account)
    acct.stubs(:account_provider).returns(OpenStruct.new(id: 42))
    # code AND isin are both nil -- only the per-holding `id` identifies it.
    # If gate 1 still required a code/isin, recorded.size would stay 0.
    acct.stubs(:raw_holdings_payload).returns([
      { "id" => "cdb-a38a", "code" => nil, "isin" => nil,
        "name" => "CDB BANCO", "subtype" => "CDB", "type" => "FIXED_INCOME",
        "quantity" => 100, "value" => 10, "amount" => 1005, "currencyCode" => "BRL",
        "status" => "ACTIVE" }
    ])
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:import_adapter).returns(fake_adapter)
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:resolve_security).returns(securities(:aapl))

    PluggyAccount::Investments::HoldingsProcessor.new(acct).process

    assert_equal 1, recorded.size, "ticker-less CDB with a holding id should be imported"
    assert_equal 100, recorded.first[:quantity]
    assert_in_delta 10, recorded.first[:price], 0.0000001
    assert_in_delta 1005, recorded.first[:amount], 0.001, "amount should come from the payload, not qty*value"
    assert_equal "pluggy", recorded.first[:source]
  end

  test "a position's cost basis is what was applied over its units" do
    recorded = []
    fake_adapter = Object.new
    fake_adapter.define_singleton_method(:import_holding) { |**opts| recorded << opts; true }

    acct = pluggy_accounts(:one)
    acct.stubs(:current_account).returns(OpenStruct.new(currency: "BRL", holdings: Holding.none))
    acct.stubs(:account_provider).returns(OpenStruct.new(id: 42))
    acct.stubs(:raw_holdings_payload).returns([
      { "id" => "cdb-1", "type" => "FIXED_INCOME", "quantity" => 5000, "value" => 11, "amount" => 55000, "amountOriginal" => 50000, "purchaseDate" => "2025-11-03T03:00:00.000Z", "currencyCode" => "BRL" },
      { "id" => "f1", "code" => "FUND1", "quantity" => 10, "value" => 3, "amount" => 30, "amountOriginal" => 20, "purchaseDate" => "2025-01-01T03:00:00.000Z", "currencyCode" => "BRL" },
      { "id" => "f2", "code" => "FUND1", "quantity" => 30, "value" => 3, "amount" => 90, "amountOriginal" => 60, "purchaseDate" => "2025-02-01T03:00:00.000Z", "currencyCode" => "BRL" },
      { "id" => "k1", "code" => "KNCR11", "quantity" => 10, "value" => 107.6, "amount" => 1076, "currencyCode" => "BRL" }
    ])
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:import_adapter).returns(fake_adapter)
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:resolve_security).returns(securities(:aapl))

    PluggyAccount::Investments::HoldingsProcessor.new(acct).process

    assert_equal [ BigDecimal("10"), BigDecimal("2"), nil ], recorded.map { |opts| opts[:cost_basis] }
  end

  test "skips a holding with no code, isin, or holding id" do
    fake_adapter = mock("adapter")
    fake_adapter.expects(:import_holding).never
    acct = pluggy_accounts(:one)
    acct.stubs(:current_account).returns(OpenStruct.new(currency: "BRL", holdings: Holding.none))
    acct.stubs(:raw_holdings_payload).returns([ { "quantity" => 100, "value" => 10 } ])
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:import_adapter).returns(fake_adapter)
    assert_nothing_raised { PluggyAccount::Investments::HoldingsProcessor.new(acct).process }
  end

  test "skips a holding nothing gives a value for (no amount, no value, no price)" do
    fake_adapter = mock("adapter")
    fake_adapter.expects(:import_holding).never
    acct = pluggy_accounts(:one)
    acct.stubs(:current_account).returns(OpenStruct.new(currency: "BRL", holdings: Holding.none))
    acct.stubs(:raw_holdings_payload).returns([
      { "id" => "noprice", "code" => "ZZZZ", "quantity" => 5, "currencyCode" => "BRL" }
    ])
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:import_adapter).returns(fake_adapter)
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:resolve_security).returns(securities(:aapl))
    assert_nothing_raised { PluggyAccount::Investments::HoldingsProcessor.new(acct).process }
  end

  test "a position with an amount but no units or unit price is still imported" do
    recorded = []
    fake_adapter = Object.new
    fake_adapter.define_singleton_method(:import_holding) { |**opts| recorded << opts; true }
    acct = pluggy_accounts(:one)
    acct.stubs(:current_account).returns(OpenStruct.new(currency: "BRL", holdings: Holding.none))
    acct.stubs(:raw_holdings_payload).returns([
      { "id" => "only-amount", "amount" => 500, "currencyCode" => "BRL" },
      { "id" => "no-value", "quantity" => 4, "amount" => 200, "currencyCode" => "BRL" },
      { "id" => "no-units", "value" => 25, "amount" => 100, "currencyCode" => "BRL" },
      { "id" => "redeemed", "status" => "TOTAL_WITHDRAWAL", "quantity" => 0, "value" => 0, "amount" => 0, "currencyCode" => "BRL" }
    ])
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:import_adapter).returns(fake_adapter)
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:resolve_security).returns(securities(:aapl))

    PluggyAccount::Investments::HoldingsProcessor.new(acct, date: Date.new(2026, 12, 7)).process

    assert_equal [ [ 1, 500 ], [ 4, 50 ], [ 4, 25 ], [ 0, 0 ] ], recorded.map { |r| [ r[:quantity].to_d, r[:price].to_d ] }
    assert_equal [ 500, 200, 100, 0 ], recorded.map { |r| r[:amount].to_d }, "a position redeemed in full is booked at zero, closing it"
    assert recorded.all? { |r| r[:date] == Date.new(2026, 12, 7) }, "booked on the day the caller sums them"
  end

  test "a position that fails to import is counted and logged for support" do
    fake_adapter = Object.new
    fake_adapter.define_singleton_method(:import_holding) { |**| raise ActiveRecord::RecordInvalid }
    acct = pluggy_accounts(:one)
    acct.stubs(:current_account).returns(OpenStruct.new(currency: "BRL", holdings: Holding.none))
    acct.stubs(:raw_holdings_payload).returns([ { "id" => "bad", "quantity" => 1, "value" => 10, "currencyCode" => "BRL" } ])
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:import_adapter).returns(fake_adapter)
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:resolve_security).returns(securities(:aapl))

    failed = nil
    assert_difference -> { DebugLogEntry.where(provider_key: "pluggy").count }, +1 do
      failed = PluggyAccount::Investments::HoldingsProcessor.new(acct).process
    end
    assert_equal 1, failed
  end

  test "a position Pluggy no longer reports is removed from today, keeping its history and other providers' holdings" do
    account = accounts(:investment)
    acct = pluggy_accounts(:one)
    provider = AccountProvider.create!(account: account, provider: acct)
    account.holdings.delete_all
    today = Date.current
    booked_today = account.holdings.create!(security: securities(:aapl), date: today, qty: 10, price: 100, amount: 1000, currency: "USD", account_provider: provider)
    history = account.holdings.create!(security: securities(:aapl), date: today - 1, qty: 10, price: 99, amount: 990, currency: "USD", account_provider: provider)
    manual = account.holdings.create!(security: securities(:msft), date: today, qty: 1, price: 400, amount: 400, currency: "USD")
    acct.update!(raw_holdings_payload: [])

    assert_equal 0, PluggyAccount::Investments::HoldingsProcessor.new(acct.reload, date: today).process

    assert_not Holding.exists?(booked_today.id), "redeemed since this morning's sync"
    assert Holding.exists?(history.id)
    assert Holding.exists?(manual.id)
  end

  test "a position reported only by its amount keeps the units it was last booked with" do
    account = accounts(:investment)
    acct = pluggy_accounts(:one)
    provider = AccountProvider.create!(account: account, provider: acct)
    account.holdings.delete_all
    account.holdings.create!(security: securities(:aapl), date: Date.current - 1, qty: 1000, price: 1, amount: 1000, currency: "BRL", account_provider: provider)
    recorded = []
    fake_adapter = Object.new
    fake_adapter.define_singleton_method(:import_holding) { |**opts| recorded << opts; true }
    acct.update!(raw_holdings_payload: [ { "id" => "cdb-1", "amount" => 1100, "currencyCode" => "BRL" } ])
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:import_adapter).returns(fake_adapter)
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:resolve_security).returns(securities(:aapl))

    PluggyAccount::Investments::HoldingsProcessor.new(acct.reload).process

    assert_equal [ 1000, 1.1 ], [ recorded.first[:quantity].to_d, recorded.first[:price].to_d ]
  end

  test "a position Pluggy still reports with no value keeps today's row and is logged" do
    account = accounts(:investment)
    acct = pluggy_accounts(:one)
    provider = AccountProvider.create!(account: account, provider: acct)
    account.holdings.delete_all
    booked = account.holdings.create!(security: securities(:aapl), date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD", account_provider: provider)
    acct.update!(raw_holdings_payload: [ { "id" => "cdb-1", "currencyCode" => "USD" } ])
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:resolve_security).returns(securities(:aapl))

    failed = nil
    assert_difference -> { DebugLogEntry.where(provider_key: "pluggy", level: "warn").count }, +1 do
      failed = PluggyAccount::Investments::HoldingsProcessor.new(acct.reload).process
    end

    assert_equal 0, failed
    assert Holding.exists?(booked.id)
  end

  test "a position Pluggy gives no value for carries its last value to a new day" do
    account = accounts(:investment)
    acct = pluggy_accounts(:one)
    provider = AccountProvider.create!(account: account, provider: acct)
    account.holdings.delete_all
    account.holdings.create!(security: securities(:aapl), date: Date.current - 1, qty: 10, price: 100, amount: 1000, currency: "USD", account_provider: provider)
    acct.update!(raw_holdings_payload: [ { "id" => "cdb-1", "currencyCode" => "USD" } ])
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:resolve_security).returns(securities(:aapl))

    assert_equal 0, PluggyAccount::Investments::HoldingsProcessor.new(acct.reload).process

    today = account.holdings.find_by!(date: Date.current)
    assert_equal [ 10, 1000, provider.id ], [ today.qty, today.amount, today.account_provider_id ]
    assert_equal 2, account.holdings.count, "yesterday's row stays as the position's history"
  end

  test "a position never booked and still without a value adds nothing" do
    account = accounts(:investment)
    acct = pluggy_accounts(:one)
    AccountProvider.create!(account: account, provider: acct)
    account.holdings.delete_all
    acct.update!(raw_holdings_payload: [ { "id" => "cdb-1", "currencyCode" => "USD" } ])
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:resolve_security).returns(securities(:aapl))

    assert_equal 0, PluggyAccount::Investments::HoldingsProcessor.new(acct.reload).process
    assert_not Holding.exists?(account: account)
  end

  test "two investments in the same security are booked as one position" do
    account = accounts(:investment)
    acct = pluggy_accounts(:one)
    AccountProvider.create!(account: account, provider: acct)
    account.holdings.delete_all
    acct.update!(raw_holdings_payload: [
      { "id" => "f1", "code" => "AAPL", "quantity" => 10, "value" => 100, "amount" => 1000, "currencyCode" => "USD" },
      { "id" => "f2", "code" => "aapl", "quantity" => 30, "value" => 110, "amount" => 3300, "currencyCode" => "USD" }
    ])
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:resolve_security).returns(securities(:aapl))

    assert_equal 0, PluggyAccount::Investments::HoldingsProcessor.new(acct.reload).process

    holding = Holding.where(account: account).sole
    assert_equal [ 40, 4300, 107.5 ], [ holding.qty, holding.amount, holding.price ]
  end

  test "a position the user moved to another security is kept by the cleanup" do
    account = accounts(:investment)
    acct = pluggy_accounts(:one)
    provider = AccountProvider.create!(account: account, provider: acct)
    account.holdings.delete_all
    remapped = account.holdings.create!(security: securities(:msft), provider_security: securities(:aapl), date: Date.current, qty: 10, price: 100,
                                        amount: 1000, currency: "USD", account_provider: provider, security_locked: true)
    acct.update!(raw_holdings_payload: [ { "id" => "k1", "code" => "AAPL", "quantity" => 10, "value" => 110, "amount" => 1100, "currencyCode" => "USD" } ])
    PluggyAccount::Investments::HoldingsProcessor.any_instance.stubs(:resolve_security).returns(securities(:aapl))

    assert_equal 0, PluggyAccount::Investments::HoldingsProcessor.new(acct.reload).process

    assert_equal [ remapped.id ], account.holdings.where(date: Date.current).pluck(:id)
    assert_equal 1100, remapped.reload.amount
  end
end
