require "test_helper"
require "ostruct"

class Account::MarketDataImporterTest < ActiveSupport::TestCase
  include ProviderTestHelper

  SECURITY_PRICE_BUFFER = Security::Price::Importer::PROVISIONAL_LOOKBACK_DAYS.days
  EXCHANGE_RATE_BUFFER  = 5.days

  setup do
    # Ensure a clean slate for deterministic assertions
    Security::Price.delete_all
    ExchangeRate.delete_all
    Trade.delete_all
    Holding.delete_all
    Security.delete_all
    Entry.delete_all

    @provider = capable_provider("provider")
    Provider::Registry.any_instance
                      .stubs(:get_provider)
                      .with(:twelve_data)
                      .returns(@provider)
  end

  test "syncs required exchange rates for a foreign-currency account" do
    family = Family.create!(name: "Smith", currency: "USD")

    account = family.accounts.create!(
      name: "Chequing",
      currency: "CAD",
      balance: 100,
      accountable: Depository.new
    )

    # Seed a rate for the first required day so that the importer only needs the next day forward
    existing_date = account.start_date
    ExchangeRate.create!(from_currency: "CAD", to_currency: "USD", date: existing_date, rate: 2.0)
    ExchangeRate.create!(from_currency: "USD", to_currency: "CAD", date: existing_date, rate: 0.5)

    expected_start_date = (existing_date + 1.day) - EXCHANGE_RATE_BUFFER
    end_date            = Date.current.in_time_zone("America/New_York").to_date

    # Only the forward pair (CAD→USD) should be fetched; inverse (USD→CAD) is computed automatically
    @provider.expects(:fetch_exchange_rates)
             .with(from: "CAD",
                   to: "USD",
                   start_date: expected_start_date,
                   end_date: end_date)
             .returns(provider_success_response([
               OpenStruct.new(from: "CAD", to: "USD", date: existing_date, rate: 1.5)
             ]))

    before = ExchangeRate.count
    Account::MarketDataImporter.new(account).import_all
    after  = ExchangeRate.count

    assert_operator after, :>, before + 1, "Should insert at least two new exchange-rate rows (forward + computed inverse)"

    # Verify inverse rates were computed from the forward rates
    assert ExchangeRate.where(from_currency: "USD", to_currency: "CAD").where("date > ?", existing_date).exists?,
           "Inverse rates should be computed automatically"
  end

  test "imports account exchange rates into the primary currency when the family currency is blank" do
    family = Family.create!(name: "Smith", currency: "USD")
    family.update_column(:currency, "")

    account = family.accounts.create!(
      name: "Chequing",
      currency: "CAD",
      balance: 100,
      accountable: Depository.new
    )

    @provider.expects(:fetch_exchange_rates)
             .with(from: "CAD", to: "USD", start_date: anything, end_date: anything)
             .returns(provider_success_response([]))

    Account::MarketDataImporter.new(account).import_all
  end

  test "fetches foreign entry currencies against the family currency as well as the account currency" do
    family = Family.create!(name: "Smith", currency: "USD")

    account = family.accounts.create!(
      name: "Chequing",
      currency: "CAD",
      balance: 100,
      accountable: Depository.new
    )
    account.entries.create!(date: 10.days.ago.to_date, amount: 10, currency: "GBP", name: "Card payment", entryable: Transaction.new)

    # GBP/CAD comes back empty, so GBP/USD is fetched again as its first USD leg.
    { %w[GBP CAD] => 1, %w[GBP USD] => 2, %w[CAD USD] => 1 }.each do |(from, to), calls|
      @provider.expects(:fetch_exchange_rates)
               .with(from: from, to: to, start_date: anything, end_date: anything)
               .times(calls)
               .returns(provider_success_response([]))
    end

    Account::MarketDataImporter.new(account).import_exchange_rates
  end

  test "fetches rates from security price currencies into the account currency" do
    family = Family.create!(name: "Smith", currency: "EUR")

    account = family.accounts.create!(
      name: "Brokerage",
      currency: "EUR",
      balance: 0,
      accountable: Investment.new
    )

    security = Security.create!(ticker: "AAPL", exchange_operating_mic: "XNAS")

    # Securities are shared across families; prices older than this account's
    # first trade must not pull the exchange rate start date back.
    Security::Price.create!(security: security, date: 2.years.ago.to_date, price: 90, currency: "USD")

    trade_date = 10.days.ago.to_date
    trade      = Trade.new(security: security, qty: 1, price: 100, currency: "EUR", investment_activity_label: "Buy")
    account.entries.create!(name: "Buy AAPL", date: trade_date, amount: 100, currency: "EUR", entryable: trade)

    end_date = Date.current.in_time_zone("America/New_York").to_date

    # Prices are imported before exchange rates so a first sync already knows the USD price currency
    fetch_sequence = sequence("fetch")

    @provider.expects(:fetch_security_prices)
             .with(symbol: security.ticker, exchange_operating_mic: security.exchange_operating_mic, start_date: anything, end_date: anything)
             .in_sequence(fetch_sequence)
             .returns(provider_success_response([
               OpenStruct.new(security: security, date: trade_date, price: 110, currency: "USD")
             ]))

    @provider.stubs(:fetch_security_info).returns(provider_success_response(OpenStruct.new(name: "Apple", logo_url: nil)))

    @provider.expects(:fetch_exchange_rates)
             .with(from: "USD", to: "EUR", start_date: trade_date - EXCHANGE_RATE_BUFFER, end_date: end_date)
             .once
             .in_sequence(fetch_sequence)
             .returns(provider_success_response([
               OpenStruct.new(from: "USD", to: "EUR", date: trade_date, rate: 0.9)
             ]))

    Account::MarketDataImporter.new(account).import_all

    assert ExchangeRate.where(from_currency: "USD", to_currency: "EUR", date: trade_date).exists?
  end

  test "needs rates from a saved lot cost's currency into the account's, from the day the lot was acquired" do
    family = Family.create!(name: "Costed", currency: "GBP")
    account = family.accounts.create!(name: "Broker", currency: "GBP", balance: 100, accountable: Investment.new)
    security = Security.create!(ticker: "LOTCOST", exchange_operating_mic: "XLON")
    entry = account.entries.create!(name: "Buy", date: 40.days.ago.to_date, amount: 100, currency: "GBP",
                                    entryable: Trade.new(security: security, qty: 10, price: 10, currency: "GBP"))
    HoldingLot.create!(account: account, security: security, source_entry: entry, qty: 10, currency: "GBP",
                       acquired_on: entry.date, manual_total_cost: 500, manual_total_cost_currency: "USD")

    importer = Account::MarketDataImporter.new(account)

    assert_equal({ %w[USD GBP] => 40.days.ago.to_date }, importer.exchange_rate_pair_dates)
    assert importer.send(:needs_exchange_rates?), "the import must not be skipped as a one-currency account's"
  end

  test "ignores price currencies that only occur before the account needs prices" do
    family = Family.create!(name: "Smith", currency: "USD")

    account = family.accounts.create!(
      name: "Brokerage",
      currency: "USD",
      balance: 0,
      accountable: Investment.new
    )

    security = Security.create!(ticker: "SHEL", exchange_operating_mic: "XLON")
    trade_date = 10.days.ago.to_date
    trade      = Trade.new(security: security, qty: 1, price: 100, currency: "USD", investment_activity_label: "Buy")
    account.entries.create!(name: "Buy SHEL", date: trade_date, amount: 100, currency: "USD", entryable: trade)

    # Older GBP prices from before this account traded the security, then USD prices
    Security::Price.create!(security: security, date: 2.years.ago.to_date, price: 20, currency: "GBP")
    Security::Price.create!(security: security, date: trade_date, price: 100, currency: "USD")

    @provider.expects(:fetch_exchange_rates).never

    Account::MarketDataImporter.new(account).import_exchange_rates
  end

  test "does not fetch exchange rates for security prices in the account currency" do
    family = Family.create!(name: "Smith", currency: "USD")

    account = family.accounts.create!(
      name: "Brokerage",
      currency: "USD",
      balance: 0,
      accountable: Investment.new
    )

    security = Security.create!(ticker: "AAPL", exchange_operating_mic: "XNAS")
    trade    = Trade.new(security: security, qty: 1, price: 100, currency: "USD", investment_activity_label: "Buy")
    account.entries.create!(name: "Buy AAPL", date: 10.days.ago.to_date, amount: 100, currency: "USD", entryable: trade)

    Security::Price.create!(security: security, date: 10.days.ago.to_date, price: 100, currency: "USD")

    @provider.expects(:fetch_exchange_rates).never

    Account::MarketDataImporter.new(account).import_exchange_rates
  end

  test "does not fetch exchange rates for a legacy blank price currency" do
    family = Family.create!(name: "Smith", currency: "USD")
    account = family.accounts.create!(
      name: "Brokerage", currency: "USD", balance: 0, accountable: Investment.new
    )
    security = Security.create!(ticker: "INVALIDPRICE", exchange_operating_mic: "XNAS")
    trade_date = 10.days.ago.to_date
    account.entries.create!(
      name: "Buy INVALIDPRICE", date: trade_date, amount: 100, currency: "USD",
      entryable: Trade.new(security: security, qty: 1, price: 100, currency: "USD", investment_activity_label: "Buy")
    )
    bad_price = Security::Price.create!(security: security, date: trade_date, price: 100, currency: "USD")
    bad_price.update_column(:currency, "")

    @provider.expects(:fetch_exchange_rates).never

    Account::MarketDataImporter.new(account).import_exchange_rates
  end

  test "counts securities with provider quotes rejected for invalid currency" do
    family = Family.create!(name: "Smith", currency: "USD")
    account = family.accounts.create!(name: "Brokerage", currency: "USD", balance: 0, accountable: Investment.new)
    security = Security.create!(ticker: "BADQUOTE", exchange_operating_mic: "XNAS")
    trade_date = 10.days.ago.to_date
    account.entries.create!(
      name: "Buy BADQUOTE", date: trade_date, amount: 100, currency: "USD",
      entryable: Trade.new(security: security, qty: 1, price: 100, currency: "USD", investment_activity_label: "Buy")
    )
    @provider.stubs(:fetch_security_prices).returns(provider_success_response([
      OpenStruct.new(date: trade_date, price: 100, currency: "")
    ]))
    @provider.stubs(:fetch_security_info).returns(provider_success_response(OpenStruct.new(name: "Bad Quote", logo_url: nil)))

    importer = Account::MarketDataImporter.new(account)
    importer.import_security_prices

    assert_equal 1, importer.invalid_price_currency_count
  end

  test "counts a security with a legacy invalid price currency" do
    family = Family.create!(name: "Smith", currency: "USD")
    account = family.accounts.create!(name: "Brokerage", currency: "USD", balance: 0, accountable: Investment.new)
    security = Security.create!(ticker: "OLDQUOTE", exchange_operating_mic: "XNAS")
    trade_date = 10.days.ago.to_date
    account.entries.create!(
      name: "Buy OLDQUOTE", date: trade_date, amount: 100, currency: "USD",
      entryable: Trade.new(security: security, qty: 1, price: 100, currency: "USD", investment_activity_label: "Buy")
    )
    bad_price = Security::Price.create!(security: security, date: trade_date, price: 100, currency: "USD")
    bad_price.update_column(:currency, "")

    assert_equal 1, Account::MarketDataImporter.new(account).invalid_price_currency_count
  end

  test "does not warn about an invalid price before the account first held the security" do
    family = Family.create!(name: "Smith", currency: "USD")
    account = family.accounts.create!(name: "Brokerage", currency: "USD", balance: 0, accountable: Investment.new)
    security = Security.create!(ticker: "OLDHISTORY", exchange_operating_mic: "XNAS")
    trade_date = 10.days.ago.to_date
    account.entries.create!(
      name: "Earlier cash activity", date: trade_date - 20.days, amount: 10, currency: "USD",
      entryable: Transaction.new
    )
    account.entries.create!(
      name: "Buy OLDHISTORY", date: trade_date, amount: 100, currency: "USD",
      entryable: Trade.new(security: security, qty: 1, price: 100, currency: "USD", investment_activity_label: "Buy")
    )
    bad_price = Security::Price.create!(security: security, date: trade_date - 10.days, price: 100, currency: "USD")
    bad_price.update_column(:currency, "")

    assert_equal 0, Account::MarketDataImporter.new(account).invalid_price_currency_count
  end

  test "syncs security prices for securities traded by the account" do
    family = Family.create!(name: "Smith", currency: "USD")

    account = family.accounts.create!(
      name: "Brokerage",
      currency: "USD",
      balance: 0,
      accountable: Investment.new
    )

    security = Security.create!(ticker: "AAPL", exchange_operating_mic: "XNAS")

    trade_date = 10.days.ago.to_date
    trade      = Trade.new(security: security, qty: 1, price: 100, currency: "USD", investment_activity_label: "Buy")

    account.entries.create!(
      name: "Buy AAPL",
      date: trade_date,
      amount: 100,
      currency: "USD",
      entryable: trade
    )

    expected_start_date = trade_date - SECURITY_PRICE_BUFFER
    end_date            = Date.current.in_time_zone("America/New_York").to_date

    @provider.expects(:fetch_security_prices)
             .with(symbol: security.ticker,
                   exchange_operating_mic: security.exchange_operating_mic,
                   start_date: expected_start_date,
                   end_date: end_date)
             .returns(provider_success_response([
               OpenStruct.new(security: security,
                              date: trade_date,
                              price: 100,
                              currency: "USD")
             ]))

    @provider.stubs(:fetch_security_info)
             .with(symbol: security.ticker, exchange_operating_mic: security.exchange_operating_mic)
             .returns(provider_success_response(OpenStruct.new(name: "Apple", logo_url: "logo")))

    # Ignore exchange-rate calls for this test
    @provider.stubs(:fetch_exchange_rates).returns(provider_success_response([]))

    Account::MarketDataImporter.new(account).import_all

    assert_equal 1, Security::Price.where(security: security, date: trade_date).count
  end

  # Pins the keyword rather than the behaviour it enables. Nothing else does:
  # the tests above stub `fetch_security_info` and never look at how
  # `import_provider_details` was called, so a change dropping this keyword
  # would silently switch off classification backfill with every test green.
  test "asks for classification when importing security details" do
    Security.any_instance.stubs(:import_provider_prices)
    Security.any_instance
            .expects(:import_provider_details)
            .with(has_entry(include_classification: true))
            .at_least_once

    family = Family.create!(name: "Smith", currency: "USD")
    account = family.accounts.create!(name: "Brokerage", currency: "USD", balance: 0, accountable: Investment.new)
    security = Security.create!(ticker: "AAPL", exchange_operating_mic: "XNAS")
    account.entries.create!(
      name: "Buy AAPL", date: 10.days.ago.to_date, amount: 100, currency: "USD",
      entryable: Trade.new(security: security, qty: 1, price: 100, currency: "USD",
                           investment_activity_label: "Buy")
    )

    Account::MarketDataImporter.new(account).import_security_prices
  end

  test "caps a sold security at its closing trade despite later zero holdings" do
    family = Family.create!(name: "Smith", currency: "USD")

    account = family.accounts.create!(
      name: "Brokerage",
      currency: "USD",
      balance: 0,
      accountable: Investment.new
    )

    current_sec    = Security.create!(ticker: "CURR", exchange_operating_mic: "XNAS")
    historical_sec = Security.create!(ticker: "HIST", exchange_operating_mic: "XNAS")

    trade_date  = 30.days.ago.to_date
    sold_date   = 5.days.ago.to_date

    [ current_sec, historical_sec ].each do |sec|
      trade = Trade.new(security: sec, qty: 10, price: 100, currency: "USD", investment_activity_label: "Buy")
      account.entries.create!(name: "Buy #{sec.ticker}", date: trade_date, amount: 1000, currency: "USD", entryable: trade)
    end
    account.entries.create!(name: "Sell HIST", date: sold_date, amount: 1100, currency: "USD",
                            entryable: Trade.new(security: historical_sec, qty: -10, price: 110, currency: "USD", investment_activity_label: "Sell"))

    # Current: most-recent holding has qty > 0 — shows up in current_holdings
    account.holdings.create!(security: current_sec, date: Date.current, qty: 10, price: 110, amount: 1100, currency: "USD")

    # Historical: zero-quantity holdings continue through today after the sale.
    account.holdings.create!(security: historical_sec, date: 10.days.ago.to_date, qty: 10, price: 105, amount: 1050, currency: "USD")
    account.holdings.create!(security: historical_sec, date: sold_date, qty: 0, price: 0, amount: 0, currency: "USD")
    account.holdings.create!(security: historical_sec, date: Date.current, qty: 0, price: 0, amount: 0, currency: "USD")

    expected_start_date = trade_date - SECURITY_PRICE_BUFFER

    @provider.expects(:fetch_security_prices)
             .with(symbol: current_sec.ticker,
                   exchange_operating_mic: current_sec.exchange_operating_mic,
                   start_date: expected_start_date,
                   end_date: Date.current.in_time_zone("America/New_York").to_date)
             .returns(provider_success_response([]))

    @provider.expects(:fetch_security_prices)
             .with(symbol: historical_sec.ticker,
                   exchange_operating_mic: historical_sec.exchange_operating_mic,
                   start_date: expected_start_date,
                   end_date: sold_date)
             .returns(provider_success_response([]))

    @provider.stubs(:fetch_security_info).returns(provider_success_response(OpenStruct.new(name: "Test", logo_url: nil)))
    @provider.stubs(:fetch_exchange_rates).returns(provider_success_response([]))

    Account::MarketDataImporter.new(account).import_all
  end

  test "a closed account stays quiet after another account extends the shared prices" do
    security = Security.create!(ticker: "SHARED", exchange_operating_mic: "XNAS")
    closed_account = Family.create!(name: "Closed", currency: "USD").accounts.create!(
      name: "Sold", currency: "USD", balance: 0, accountable: Investment.new
    )
    open_account = Family.create!(name: "Open", currency: "USD").accounts.create!(
      name: "Held", currency: "USD", balance: 0, accountable: Investment.new
    )
    buy_date  = 30.days.ago.to_date
    sold_date = 5.days.ago.to_date

    closed_account.entries.create!(name: "Buy", date: buy_date, amount: 1000, currency: "USD",
                                   entryable: Trade.new(security: security, qty: 10, price: 100, currency: "USD", investment_activity_label: "Buy"))
    closed_account.entries.create!(name: "Sell", date: sold_date, amount: 1100, currency: "USD",
                                   entryable: Trade.new(security: security, qty: -10, price: 110, currency: "USD", investment_activity_label: "Sell"))
    closed_account.holdings.create!(security: security, date: sold_date - 1.day, qty: 10, price: 105, amount: 1050, currency: "USD")
    closed_account.holdings.create!(security: security, date: Date.current, qty: 0, price: 0, amount: 0, currency: "USD")
    open_account.holdings.create!(security: security, date: Date.current, qty: 1, price: 120, amount: 120, currency: "USD")

    # The open account's last sync carried the shared prices past the sale, up to
    # yesterday. Today's price is still missing: only the open account needs it.
    ((buy_date - SECURITY_PRICE_BUFFER)..Date.yesterday).each do |date|
      Security::Price.create!(security: security, date: date, price: 100, currency: "USD", provisional: false)
    end

    @provider.expects(:fetch_security_prices).never
    @provider.stubs(:fetch_security_info).returns(provider_success_response(OpenStruct.new(name: "Shared", logo_url: "logo")))
    @provider.stubs(:fetch_exchange_rates).returns(provider_success_response([]))

    importer = Account::MarketDataImporter.new(closed_account)
    importer.import_all

    later_price = security.prices.find_by!(date: Date.yesterday)
    later_price.update_columns(currency: "")
    assert_equal 0, importer.invalid_price_currency_count

    later_price.update_columns(currency: "USD", currency_retry_required: true)
    assert_equal 0, importer.invalid_price_currency_count

    required_price = security.prices.find_by!(date: sold_date)
    required_price.update_columns(currency: "")
    assert_equal 1, importer.invalid_price_currency_count

    required_price.update_columns(currency: "USD", currency_retry_required: true)
    assert_equal 1, importer.invalid_price_currency_count
  end

  test "fetches prices through today when a sold security is repurchased before holdings are rematerialized" do
    family = Family.create!(name: "Smith", currency: "USD")

    account = family.accounts.create!(
      name: "Brokerage",
      currency: "USD",
      balance: 0,
      accountable: Investment.new
    )

    security = Security.create!(ticker: "AAPL", exchange_operating_mic: "XNAS")

    original_buy_date = 60.days.ago.to_date
    sold_date         = 30.days.ago.to_date
    repurchase_date   = 2.days.ago.to_date

    # Original buy
    buy_trade = Trade.new(security: security, qty: 10, price: 100, currency: "USD", investment_activity_label: "Buy")
    account.entries.create!(name: "Buy AAPL", date: original_buy_date, amount: 1000, currency: "USD", entryable: buy_trade)

    # Sell trade
    sell_trade = Trade.new(security: security, qty: -10, price: 120, currency: "USD", investment_activity_label: "Sell")
    account.entries.create!(name: "Sell AAPL", date: sold_date, amount: 1200, currency: "USD", entryable: sell_trade)

    # Stale materialized holdings — qty=0 means current_holdings excludes this security
    account.holdings.create!(security: security, date: sold_date, qty: 0, price: 0, amount: 0, currency: "USD")
    account.holdings.create!(security: security, date: Date.current, qty: 0, price: 0, amount: 0, currency: "USD")

    # Repurchase trade added after last materialization — holdings haven't been rematerialized yet
    repurchase = Trade.new(security: security, qty: 5, price: 130, currency: "USD", investment_activity_label: "Buy")
    account.entries.create!(name: "Rebuy AAPL", date: repurchase_date, amount: 650, currency: "USD", entryable: repurchase)

    expected_start_date = original_buy_date - SECURITY_PRICE_BUFFER

    # end_date must be Date.current, not sold_date, because the position was reopened
    @provider.expects(:fetch_security_prices)
             .with(symbol: security.ticker,
                   exchange_operating_mic: security.exchange_operating_mic,
                   start_date: expected_start_date,
                   end_date: Date.current.in_time_zone("America/New_York").to_date)
             .returns(provider_success_response([]))

    @provider.stubs(:fetch_security_info).returns(provider_success_response(OpenStruct.new(name: "Apple", logo_url: nil)))
    @provider.stubs(:fetch_exchange_rates).returns(provider_success_response([]))

    Account::MarketDataImporter.new(account).import_all
  end

  test "skips price fetching for offline securities" do
    family = Family.create!(name: "Smith", currency: "USD")

    account = family.accounts.create!(
      name: "Brokerage",
      currency: "USD",
      balance: 0,
      accountable: Investment.new
    )

    online_sec  = Security.create!(ticker: "ONLN", exchange_operating_mic: "XNAS")
    offline_sec = Security.create!(ticker: "OFF",  exchange_operating_mic: "XNAS", offline: true)

    trade_date = 10.days.ago.to_date

    [ online_sec, offline_sec ].each do |sec|
      trade = Trade.new(security: sec, qty: 1, price: 100, currency: "USD", investment_activity_label: "Buy")
      account.entries.create!(name: "Buy #{sec.ticker}", date: trade_date, amount: 100, currency: "USD", entryable: trade)
    end

    @provider.expects(:fetch_security_prices)
             .with(symbol: "OFF", exchange_operating_mic: anything,
                   start_date: anything, end_date: anything)
             .never

    @provider.expects(:fetch_security_prices)
             .with(symbol: online_sec.ticker,
                   exchange_operating_mic: online_sec.exchange_operating_mic,
                   start_date: anything,
                   end_date: anything)
             .returns(provider_success_response([]))

    @provider.stubs(:fetch_security_info).returns(provider_success_response(OpenStruct.new(name: "Test", logo_url: nil)))
    @provider.stubs(:fetch_exchange_rates).returns(provider_success_response([]))

    Account::MarketDataImporter.new(account).import_all
  end

  test "handles provider error response gracefully for security prices" do
    family = Family.create!(name: "Smith", currency: "USD")

    account = family.accounts.create!(
      name: "Brokerage",
      currency: "USD",
      balance: 0,
      accountable: Investment.new
    )

    security = Security.create!(ticker: "INVALID", exchange_operating_mic: "XNAS")

    trade_date = 10.days.ago.to_date
    trade      = Trade.new(security: security, qty: 1, price: 100, currency: "USD", investment_activity_label: "Buy")

    account.entries.create!(
      name: "Buy INVALID",
      date: trade_date,
      amount: 100,
      currency: "USD",
      entryable: trade
    )

    expected_start_date = trade_date - SECURITY_PRICE_BUFFER
    end_date            = Date.current.in_time_zone("America/New_York").to_date

    # Simulate provider returning an error response
    @provider.expects(:fetch_security_prices)
             .with(symbol: security.ticker,
                   exchange_operating_mic: security.exchange_operating_mic,
                   start_date: expected_start_date,
                   end_date: end_date)
             .returns(provider_error_response(
               Provider::TwelveData::Error.new("Invalid symbol", details: { code: 400, message: "Invalid symbol" })
             ))

    @provider.stubs(:fetch_security_info)
             .with(symbol: security.ticker, exchange_operating_mic: security.exchange_operating_mic)
             .returns(provider_success_response(OpenStruct.new(name: "Invalid Co", logo_url: "logo")))

    # Ignore exchange-rate calls for this test
    @provider.stubs(:fetch_exchange_rates).returns(provider_success_response([]))

    # Should not raise an error, just log and continue
    assert_nothing_raised do
      Account::MarketDataImporter.new(account).import_all
    end

    assert_equal 0, Security::Price.where(security: security, date: trade_date).count
  end

  test "syncs security prices for provider-held securities without trades" do
    family = Family.create!(name: "Smith", currency: "USD")

    account = family.accounts.create!(
      name: "Brokerage",
      currency: "USD",
      balance: 0,
      accountable: Investment.new
    )

    security = Security.create!(ticker: "PE500", exchange_operating_mic: "XPAR")

    coinstats_item = family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account_provider = AccountProvider.create!(account: account, provider: coinstats_account)

    account.holdings.create!(
      security: security,
      date: Date.current,
      qty: 1,
      price: 100,
      amount: 100,
      currency: "USD",
      account_provider: account_provider
    )

    expected_start_date = account.start_date - SECURITY_PRICE_BUFFER
    end_date = Date.current.in_time_zone("America/New_York").to_date

    @provider.expects(:fetch_security_prices)
             .with(symbol: security.ticker,
                   exchange_operating_mic: security.exchange_operating_mic,
                   start_date: expected_start_date,
                   end_date: end_date)
             .returns(provider_success_response([
               OpenStruct.new(security: security,
                              date: account.start_date,
                              price: 100,
                              currency: "USD")
             ]))

    @provider.stubs(:fetch_security_info)
             .with(symbol: security.ticker, exchange_operating_mic: security.exchange_operating_mic)
             .returns(provider_success_response(OpenStruct.new(name: "PE500", logo_url: "logo")))

    @provider.stubs(:fetch_exchange_rates).returns(provider_success_response([]))

    Account::MarketDataImporter.new(account).import_all

    assert_equal 1, Security::Price.where(security: security, date: account.start_date).count
  end

  test "backfills a closed provider-held position once and then skips it" do
    family = Family.create!(name: "Smith", currency: "USD")
    account = family.accounts.create!(name: "Brokerage", currency: "USD", balance: 0, accountable: Investment.new)
    security = Security.create!(ticker: "OLDPROV", exchange_operating_mic: "XNAS")
    provider_item = family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    provider_account = provider_item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account_provider = AccountProvider.create!(account: account, provider: provider_account)
    held_date = 10.days.ago.to_date

    account.holdings.create!(security: security, date: held_date, qty: 1, price: 100, amount: 100,
                             currency: "USD", account_provider: account_provider)
    account.holdings.create!(security: security, date: Date.current, qty: 0, price: 100, amount: 0,
                             currency: "USD", account_provider: account_provider)

    @provider.expects(:fetch_security_prices)
             .with(symbol: security.ticker, exchange_operating_mic: "XNAS",
                   start_date: held_date - SECURITY_PRICE_BUFFER, end_date: held_date)
             .once
             .returns(provider_success_response([
               OpenStruct.new(security: security, date: held_date, price: 100, currency: "USD")
             ]))
    @provider.stubs(:fetch_security_info).returns(provider_success_response(OpenStruct.new(name: "Old", logo_url: "logo")))

    2.times { Account::MarketDataImporter.new(account).import_security_prices }

    assert Security::Price.exists?(security: security, date: held_date)
  end

  test "handles provider error response gracefully for exchange rates" do
    family = Family.create!(name: "Smith", currency: "USD")

    account = family.accounts.create!(
      name: "Chequing",
      currency: "CAD",
      balance: 100,
      accountable: Depository.new
    )

    # Seed a rate for the first required day
    existing_date = account.start_date
    ExchangeRate.create!(from_currency: "CAD", to_currency: "USD", date: existing_date, rate: 2.0)
    ExchangeRate.create!(from_currency: "USD", to_currency: "CAD", date: existing_date, rate: 0.5)

    expected_start_date = (existing_date + 1.day) - EXCHANGE_RATE_BUFFER
    end_date            = Date.current.in_time_zone("America/New_York").to_date

    # Only the forward pair (CAD→USD) should be fetched; inverse is computed automatically
    @provider.expects(:fetch_exchange_rates)
             .with(from: "CAD",
                   to: "USD",
                   start_date: expected_start_date,
                   end_date: end_date)
             .returns(provider_error_response(
               Provider::TwelveData::Error.new("Rate limit exceeded", details: { code: 429, message: "Rate limit exceeded" })
             ))

    before = ExchangeRate.count

    # Should not raise an error, just log and continue
    assert_nothing_raised do
      Account::MarketDataImporter.new(account).import_all
    end

    after = ExchangeRate.count

    # No new rates should be added due to error
    assert_equal before, after
  end
end
