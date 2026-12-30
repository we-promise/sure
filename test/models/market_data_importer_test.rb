require "test_helper"
require "ostruct"

class MarketDataImporterTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper, ProviderTestHelper

  SECURITY_PRICE_BUFFER     = Security::Price::Importer::PROVISIONAL_LOOKBACK_DAYS.days
  EXCHANGE_RATE_BUFFER      = 5.days

  setup do
    travel_to Time.current
    Security::Price.delete_all
    ExchangeRate.delete_all
    Trade.delete_all
    Holding.delete_all
    Security.delete_all

    @provider = capable_provider("provider")
    Provider::Registry.any_instance
                      .stubs(:get_provider)
                      .with(:twelve_data)
                      .returns(@provider)
  end

  test "syncs required exchange rates" do
    family = Family.create!(name: "Smith", currency: "USD")
    family.accounts.create!(name: "Chequing",
                            currency: "CAD",
                            balance: 100,
                            accountable: Depository.new)

    # Seed stale rate so only the next missing day is fetched
    ExchangeRate.create!(from_currency: "CAD",
                         to_currency: "USD",
                         date: snapshot_start_date,
                         rate: 2.0)

    ExchangeRate.create!(from_currency: "USD",
                         to_currency: "CAD",
                         date: snapshot_start_date,
                         rate: 0.5)

    expected_start_date = (snapshot_start_date + 1.day) - EXCHANGE_RATE_BUFFER
    end_date            = Date.current.in_time_zone("America/New_York").to_date

    # Only the forward pair (CAD→USD) should be fetched; inverse (USD→CAD) is computed automatically
    @provider.expects(:fetch_exchange_rates)
             .with(from: "CAD",
                   to: "USD",
                   start_date: expected_start_date,
                   end_date: end_date)
             .returns(provider_success_response([
               OpenStruct.new(from: "CAD", to: "USD", date: snapshot_start_date, rate: 1.5)
             ]))

    before = ExchangeRate.count
    MarketDataImporter.new(mode: :snapshot).import_exchange_rates
    after  = ExchangeRate.count

    assert_operator after, :>, before + 1, "Should insert at least two new exchange-rate rows (forward + computed inverse)"
  end

  # Pins the keyword rather than the behaviour it enables. The test below stubs
  # `fetch_security_info` and never looks at how `import_provider_details` was
  # called, so a change dropping this keyword would silently switch off
  # classification backfill with every test still green.
  test "asks for classification when importing security details" do
    security = Security.create!(ticker: "AAPL", exchange_operating_mic: "XNAS")
    accounts(:investment).holdings.create!(
      security: security, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD"
    )

    Security.any_instance.stubs(:import_provider_prices)
    Security.any_instance
            .expects(:import_provider_details)
            .with(has_entry(include_classification: true))
            .at_least_once

    MarketDataImporter.new(mode: :snapshot).import_security_prices
  end

  # The details loop walks every online security, held or not, so the opt-in
  # is limited to securities someone holds: an unheld row (created by a search
  # and never traded) would otherwise spend one of EODHD's 20 daily requests
  # on a classification nobody reads. A held one is still asked.
  test "asks for classification only for securities someone holds" do
    held = Security.create!(ticker: "HELD", exchange_operating_mic: "XNAS", name: "Held", logo_url: "logo")
    unheld = Security.create!(ticker: "UNHELD", exchange_operating_mic: "XNAS", name: "Unheld", logo_url: "logo")
    accounts(:investment).holdings.create!(
      security: held, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD"
    )

    answer = Provider::SecurityConcept::SecurityInfo.new(
      symbol: "X", name: nil, links: nil, logo_url: nil, description: nil,
      kind: nil, exchange_operating_mic: "XNAS", sector: "Technology", industry: nil
    )
    @provider.stubs(:class).returns(Provider::TwelveData)
    @provider.stubs(:fetch_security_info).returns(provider_success_response(answer))
    @provider.expects(:fetch_security_info).with(has_entry(symbol: "UNHELD")).never
    Security.stubs(:providers).returns([ @provider ])
    Security.any_instance.stubs(:price_data_provider).returns(@provider)
    Security.any_instance.stubs(:import_provider_prices)

    MarketDataImporter.new(mode: :snapshot).import_security_prices

    assert_equal "Technology", held.reload.sector, "a held security was not classified"
    assert_nil unheld.reload.classification_fetched_at
  end

  test "syncs account exchange rates into the primary currency when the family currency is blank or NULL" do
    blank_family = Family.create!(name: "Blank", currency: "USD")
    blank_family.update_column(:currency, "")
    null_family = Family.create!(name: "Null", currency: "USD")
    null_family.update_column(:currency, nil)

    [ blank_family, null_family ].each do |family|
      family.accounts.create!(name: "Chequing", currency: "CAD", balance: 100, accountable: Depository.new)
      family.accounts.create!(name: "Savings", currency: "USD", balance: 100, accountable: Depository.new)
    end

    # One CAD→USD fetch covers both families; the USD accounts already match the
    # USD fallback and need no rates.
    @provider.expects(:fetch_exchange_rates)
             .with(from: "CAD", to: "USD", start_date: anything, end_date: anything)
             .once
             .returns(provider_success_response([]))

    MarketDataImporter.new(mode: :snapshot).import_exchange_rates
  end

  test "syncs foreign entry currencies against the family currency as well as the account currency" do
    family = Family.create!(name: "Smith", currency: "USD")
    account = family.accounts.create!(name: "Chequing", currency: "CAD", balance: 100, accountable: Depository.new)
    account.entries.create!(date: 10.days.ago.to_date, amount: 10, currency: "GBP", name: "Card payment", entryable: Transaction.new)

    # GBP/CAD comes back empty, so GBP/USD is fetched again as its first USD leg.
    { %w[GBP CAD] => 1, %w[GBP USD] => 2, %w[CAD USD] => 1 }.each do |(from, to), calls|
      @provider.expects(:fetch_exchange_rates)
               .with(from: from, to: to, start_date: anything, end_date: anything)
               .times(calls)
               .returns(provider_success_response([]))
    end

    MarketDataImporter.new(mode: :snapshot).import_exchange_rates
  end

  test "syncs the rates a saved lot cost converts through" do
    family = Family.create!(name: "Costed", currency: "GBP")
    account = family.accounts.create!(name: "Broker", currency: "GBP", balance: 100, accountable: Investment.new)
    security = Security.create!(ticker: "LOTCOST", exchange_operating_mic: "XLON")
    entry = account.entries.create!(name: "Buy", date: 40.days.ago.to_date, amount: 100, currency: "GBP",
                                    entryable: Trade.new(security: security, qty: 10, price: 10, currency: "GBP"))
    HoldingLot.create!(account: account, security: security, source_entry: entry, qty: 10, currency: "GBP",
                       acquired_on: entry.date, manual_total_cost: 500, manual_total_cost_currency: "USD")

    pair = MarketDataImporter.new.required_exchange_rate_pairs.find { |candidate| candidate.values_at(:source, :target) == %w[USD GBP] }

    assert_equal 40.days.ago.to_date, pair&.fetch(:start_date)
  end

  test "syncs security prices" do
    security = Security.create!(ticker: "AAPL", exchange_operating_mic: "XNAS")
    family = Family.create!(name: "Smith", currency: "USD")
    account = family.accounts.create!(name: "Brokerage", currency: "USD", balance: 0, accountable: Investment.new)
    trade = Trade.new(security: security, qty: 1, price: 100, currency: "USD", investment_activity_label: "Buy")
    account.entries.create!(name: "Buy AAPL", date: 40.days.ago.to_date, amount: 100, currency: "USD", entryable: trade)
    account.holdings.create!(security: security, date: Date.current, qty: 1, price: 100, amount: 100, currency: "USD")

    expected_start_date = snapshot_start_date - SECURITY_PRICE_BUFFER
    end_date            = Date.current.in_time_zone("America/New_York").to_date

    @provider.expects(:fetch_security_prices)
             .with(symbol: security.ticker,
                   exchange_operating_mic: security.exchange_operating_mic,
                   start_date: expected_start_date,
                   end_date: end_date)
             .returns(provider_success_response([
               OpenStruct.new(security: security,
                              date: snapshot_start_date,
                              price: 100,
                              currency: "USD")
             ]))

    @provider.stubs(:fetch_security_info)
             .with(symbol: "AAPL", exchange_operating_mic: "XNAS")
             .returns(provider_success_response(OpenStruct.new(name: "Apple", logo_url: "logo")))

    # Ignore exchange rate calls for this test
    @provider.stubs(:fetch_exchange_rates).returns(provider_success_response([]))

    MarketDataImporter.new(mode: :snapshot).import_security_prices

    assert_equal 1, Security::Price.where(security: security, date: snapshot_start_date).count
  end

  test "fetches no prices for online securities without holdings or trades" do
    security = Security.create!(ticker: "UNUSED", exchange_operating_mic: "XNAS")

    @provider.expects(:fetch_security_prices).never
    @provider.expects(:fetch_security_info)
             .with(symbol: "UNUSED", exchange_operating_mic: "XNAS")
             .once
             .returns(provider_success_response(OpenStruct.new(name: "Unused", logo_url: "logo")))

    MarketDataImporter.new(mode: :full).import_security_prices

    assert_equal "Unused", security.reload.name
  end

  test "stops the global price range at a sale despite zero holdings through today" do
    security = Security.create!(ticker: "HIST", exchange_operating_mic: "XNAS")
    family = Family.create!(name: "Smith", currency: "USD")
    account = family.accounts.create!(name: "Brokerage", currency: "USD", balance: 0, accountable: Investment.new)
    buy_date = 30.days.ago.to_date
    sell_date = 5.days.ago.to_date

    account.entries.create!(name: "Buy", date: buy_date, amount: 100, currency: "USD",
                            entryable: Trade.new(security: security, qty: 1, price: 100, currency: "USD", investment_activity_label: "Buy"))
    account.entries.create!(name: "Sell", date: sell_date, amount: 110, currency: "USD",
                            entryable: Trade.new(security: security, qty: -1, price: 110, currency: "USD", investment_activity_label: "Sell"))
    account.holdings.create!(security: security, date: sell_date - 1.day, qty: 1, price: 105, amount: 105, currency: "USD")
    account.holdings.create!(security: security, date: sell_date, qty: 0, price: 105, amount: 0, currency: "USD")
    account.holdings.create!(security: security, date: Date.current, qty: 0, price: 105, amount: 0, currency: "USD")

    @provider.expects(:fetch_security_prices)
             .with(symbol: "HIST", exchange_operating_mic: "XNAS",
                   start_date: buy_date - SECURITY_PRICE_BUFFER, end_date: sell_date)
             .once
             .returns(provider_success_response([]))
    @provider.stubs(:fetch_security_info).returns(provider_success_response(OpenStruct.new(name: "Historic", logo_url: "logo")))

    MarketDataImporter.new(mode: :full).import_security_prices
  end

  test "does not refetch a complete sold position on later daily imports" do
    security = Security.create!(ticker: "CLOSED", exchange_operating_mic: "XNAS")
    family = Family.create!(name: "Smith", currency: "USD")
    account = family.accounts.create!(name: "Brokerage", currency: "USD", balance: 0, accountable: Investment.new)
    buy_date = 12.days.ago.to_date
    sell_date = 5.days.ago.to_date

    account.entries.create!(name: "Buy", date: buy_date, amount: 100, currency: "USD",
                            entryable: Trade.new(security: security, qty: 1, price: 100, currency: "USD", investment_activity_label: "Buy"))
    account.entries.create!(name: "Sell", date: sell_date, amount: 110, currency: "USD",
                            entryable: Trade.new(security: security, qty: -1, price: 110, currency: "USD", investment_activity_label: "Sell"))
    account.holdings.create!(security: security, date: sell_date - 1.day, qty: 1, price: 105, amount: 105, currency: "USD")
    account.holdings.create!(security: security, date: Date.current, qty: 0, price: 105, amount: 0, currency: "USD")

    (buy_date..sell_date).each do |date|
      Security::Price.create!(security: security, date: date, price: 100, currency: "USD", provisional: false)
    end

    @provider.expects(:fetch_security_prices).never
    @provider.stubs(:fetch_security_info).returns(provider_success_response(OpenStruct.new(name: "Closed", logo_url: "logo")))

    2.times { MarketDataImporter.new(mode: :full).import_security_prices }
  end

  test "snapshot cache clearing skips a position closed before the snapshot" do
    security = Security.create!(ticker: "OLD", exchange_operating_mic: "XNAS")
    account = Family.create!(name: "Smith", currency: "USD").accounts.create!(
      name: "Brokerage", currency: "USD", balance: 0, accountable: Investment.new
    )
    buy_date = 90.days.ago.to_date
    sell_date = 60.days.ago.to_date

    account.entries.create!(name: "Buy", date: buy_date, amount: 100, currency: "USD",
                            entryable: Trade.new(security: security, qty: 1, price: 100, currency: "USD", investment_activity_label: "Buy"))
    account.entries.create!(name: "Sell", date: sell_date, amount: 110, currency: "USD",
                            entryable: Trade.new(security: security, qty: -1, price: 110, currency: "USD", investment_activity_label: "Sell"))
    account.holdings.create!(security: security, date: sell_date - 1.day, qty: 1, price: 105, amount: 105, currency: "USD")
    account.holdings.create!(security: security, date: Date.current, qty: 0, price: 110, amount: 0, currency: "USD")

    @provider.expects(:fetch_security_prices).never
    @provider.stubs(:fetch_security_info).returns(provider_success_response(OpenStruct.new(name: "Old", logo_url: "logo")))

    MarketDataImporter.new(mode: :snapshot, clear_cache: true).import_security_prices
  end

  # A position closed before the snapshot range keeps a price window, but the
  # price loop skips it, so asking for its classification spends a provider
  # request on a security nobody holds.
  test "does not ask for classification for a position closed before the snapshot" do
    security = Security.create!(ticker: "GONE", exchange_operating_mic: "XNAS", name: "Gone", logo_url: "logo")
    account = Family.create!(name: "Smith", currency: "USD").accounts.create!(
      name: "Brokerage", currency: "USD", balance: 0, accountable: Investment.new
    )
    account.entries.create!(name: "Buy", date: 90.days.ago.to_date, amount: 100, currency: "USD",
                            entryable: Trade.new(security: security, qty: 1, price: 100, currency: "USD", investment_activity_label: "Buy"))
    account.entries.create!(name: "Sell", date: 60.days.ago.to_date, amount: 110, currency: "USD",
                            entryable: Trade.new(security: security, qty: -1, price: 110, currency: "USD", investment_activity_label: "Sell"))

    Security.any_instance.stubs(:import_provider_prices)
    Security.any_instance.stubs(:import_provider_details)
    Security.any_instance.expects(:import_provider_details)
            .with(has_entries(include_classification: true)).never

    MarketDataImporter.new(mode: :snapshot).import_security_prices
  end

  test "keeps a shared security current while another account holds it" do
    security = Security.create!(ticker: "SHARED", exchange_operating_mic: "XNAS")
    first_family = Family.create!(name: "First", currency: "USD")
    second_family = Family.create!(name: "Second", currency: "USD")
    sold_account = first_family.accounts.create!(name: "Sold", currency: "USD", balance: 0, accountable: Investment.new)
    open_account = second_family.accounts.create!(name: "Open", currency: "USD", balance: 0, accountable: Investment.new)
    first_buy = 40.days.ago.to_date

    sold_account.entries.create!(name: "Buy", date: first_buy, amount: 100, currency: "USD",
                                 entryable: Trade.new(security: security, qty: 1, price: 100, currency: "USD", investment_activity_label: "Buy"))
    sold_account.entries.create!(name: "Sell", date: 5.days.ago.to_date, amount: 110, currency: "USD",
                                 entryable: Trade.new(security: security, qty: -1, price: 110, currency: "USD", investment_activity_label: "Sell"))
    sold_account.holdings.create!(security: security, date: Date.current, qty: 0, price: 110, amount: 0, currency: "USD")
    open_account.holdings.create!(security: security, date: Date.current, qty: 1, price: 120, amount: 120, currency: "USD")

    @provider.expects(:fetch_security_prices)
             .with(symbol: "SHARED", exchange_operating_mic: "XNAS",
                   start_date: first_buy - SECURITY_PRICE_BUFFER,
                   end_date: Date.current.in_time_zone("America/New_York").to_date)
             .once
             .returns(provider_success_response([]))
    @provider.stubs(:fetch_security_info).returns(provider_success_response(OpenStruct.new(name: "Shared", logo_url: "logo")))

    MarketDataImporter.new(mode: :full).import_security_prices
  end

  test "imports security prices under the keyless fallback" do
    security = Security.create!(ticker: "AAPL", exchange_operating_mic: "XNAS")
    family = Family.create!(name: "Smith", currency: "USD")
    account = family.accounts.create!(name: "Brokerage", currency: "USD", balance: 0, accountable: Investment.new)
    trade = Trade.new(security: security, qty: 1, price: 100, currency: "USD", investment_activity_label: "Buy")
    account.entries.create!(name: "Buy AAPL", date: 40.days.ago.to_date, amount: 100, currency: "USD", entryable: trade)
    account.holdings.create!(security: security, date: Date.current, qty: 1, price: 100, amount: 100, currency: "USD")

    yahoo = capable_provider("yahoo_finance", classification: false)
    yahoo.stubs(:class).returns(Provider::YahooFinance)
    Provider::Registry.any_instance.stubs(:get_provider).with(:twelve_data).returns(nil)
    Provider::Registry.any_instance.stubs(:get_provider).with(:yahoo_finance).returns(yahoo)
    Setting.stubs(:enabled_securities_providers).returns([ "twelve_data" ])

    yahoo.expects(:fetch_security_prices)
         .with(symbol: "AAPL", exchange_operating_mic: "XNAS",
               start_date: snapshot_start_date - SECURITY_PRICE_BUFFER,
               end_date: Date.current.in_time_zone("America/New_York").to_date)
         .returns(provider_success_response([
           OpenStruct.new(security: security, date: snapshot_start_date, price: 100, currency: "USD")
         ]))
    yahoo.stubs(:fetch_security_info).returns(provider_success_response(OpenStruct.new(name: "Apple", logo_url: "logo")))

    MarketDataImporter.new(mode: :snapshot).import_security_prices

    assert_equal 1, Security::Price.where(security: security, date: snapshot_start_date).count
  end

  test "a benchmark nobody holds is priced from the day before the family's earliest period" do
    benchmark = Security.create!(ticker: "BNCH", exchange_operating_mic: "XNAS")
    Family.create!(name: "Smith", currency: "USD").benchmarks.create!(security: benchmark)

    assert_equal({ "BNCH" => [ [ ten_year_start, market_today ] ] }, price_requests)
  end

  test "a followed security of a family with older activity is priced from the day before its All Time period" do
    watched = Security.create!(ticker: "WTCH", exchange_operating_mic: "XNAS")
    family = Family.create!(name: "Smith", currency: "USD")
    first_activity = 12.years.ago.to_date
    account = family.accounts.create!(name: "Cash", currency: "USD", balance: 0, accountable: Depository.new)
    account.entries.create!(name: "Coffee", date: first_activity, amount: 5, currency: "USD", entryable: Transaction.new)
    family.watchlist_items.create!(security: watched)

    assert_equal({ "WTCH" => [ [ first_activity - 1.month - 1.day, market_today ] ] }, price_requests)
  end

  # Without a transaction or trade, All Time starts at the oldest entry of any
  # kind, and not a month before it.
  test "a followed security of a family with valuations only is priced from the day before the oldest one" do
    watched = Security.create!(ticker: "WTCH", exchange_operating_mic: "XNAS")
    family = Family.create!(name: "Smith", currency: "USD")
    account = family.accounts.create!(name: "House", currency: "USD", balance: 0, accountable: Property.new)
    account.entries.create!(name: "Bought", date: 12.years.ago.to_date, amount: 5, currency: "USD", entryable: Valuation.new(kind: "reconciliation"))
    family.watchlist_items.create!(security: watched)

    assert_equal({ "WTCH" => [ [ 12.years.ago.to_date - 1.day, market_today ] ] }, price_requests)
  end

  # Families are read in id order, so the older one is first for one security
  # and last for the other.
  test "a security two families follow is requested once from the earlier start" do
    first, newer, last = 3.times.map { |n| Family.create!(name: "Family #{n}", currency: "USD") }.sort_by(&:id)
    older_first = Security.create!(ticker: "FRST", exchange_operating_mic: "XNAS")
    older_last = Security.create!(ticker: "LAST", exchange_operating_mic: "XNAS")
    [ first, last ].each do |family|
      account = family.accounts.create!(name: "Cash", currency: "USD", balance: 0, accountable: Depository.new)
      account.entries.create!(name: "Coffee", date: 12.years.ago.to_date, amount: 5, currency: "USD", entryable: Transaction.new)
    end
    first.benchmarks.create!(security: older_first)
    newer.watchlist_items.create!(security: older_first)
    newer.watchlist_items.create!(security: older_last)
    last.benchmarks.create!(security: older_last)

    range = [ 12.years.ago.to_date - 1.month - 1.day, market_today ]
    assert_equal({ "FRST" => [ range ], "LAST" => [ range ] }, price_requests)
  end

  test "a held security that is also followed is requested once from the earlier start" do
    recent = Security.create!(ticker: "RCNT", exchange_operating_mic: "XNAS")
    old = Security.create!(ticker: "OLDR", exchange_operating_mic: "XNAS")
    holder = Family.create!(name: "Holder", currency: "USD")
    follower = Family.create!(name: "Follower", currency: "USD")
    trade(recent, holder, on: 40.days.ago.to_date)
    trade(old, holder, on: 15.years.ago.to_date)
    [ recent, old ].each do |security|
      follower.benchmarks.create!(security: security)
      follower.watchlist_items.create!(security: security)
    end

    assert_equal({
      "RCNT" => [ [ ten_year_start, market_today ] ],
      "OLDR" => [ [ 15.years.ago.to_date, market_today ] ]
    }, price_requests)
  end

  # Ids decide the order within each group, so the followed one gets the lower id.
  test "held securities are priced before followed-only ones when the provider's allowance runs out" do
    followed, held = 2.times.map { |n| Security.create!(ticker: "SEC#{n}", exchange_operating_mic: "XNAS") }.sort_by(&:id)
    trade(held, Family.create!(name: "Holder", currency: "USD"), on: 40.days.ago.to_date)
    Family.create!(name: "Follower", currency: "USD").benchmarks.create!(security: followed)
    quote = OpenStruct.new(date: 40.days.ago.to_date, price: 100, currency: "USD")
    responses = [ provider_success_response([ quote ]), provider_error_response(StandardError.new("rate limit exceeded")) ]
    @provider.define_singleton_method(:fetch_security_prices) { |**| responses.shift }
    @provider.stubs(:fetch_security_info).returns(provider_success_response(OpenStruct.new(name: "Name", logo_url: "logo")))

    MarketDataImporter.new(mode: :full).import_security_prices

    assert_empty responses, "both securities were asked for"
    assert held.prices.exists?
    assert_not followed.prices.exists?
  end

  # price_requests lists securities in the order they were asked for. Ids decide
  # the order within a group, so the followed-only security gets the lowest id
  # and the held one the highest.
  %i[snapshot full].each do |mode|
    test "a #{mode} import prices held securities first, then sold ones someone follows, then followed-only ones" do
      family = Family.create!(name: "Smith", currency: "USD")
      followed_only, sold_long_ago, sold_lately, held = 4.times.map { |n| Security.create!(ticker: "SEC#{n}", exchange_operating_mic: "XNAS") }.sort_by(&:id)
      trade(held, family, on: 40.days.ago.to_date)
      { sold_long_ago => 60, sold_lately => 5 }.each do |security, days|
        trade(security, family, on: 90.days.ago.to_date)
        trade(security, family, on: days.days.ago.to_date, qty: -1)
      end
      [ sold_long_ago, sold_lately, followed_only, held ].each { |security| family.watchlist_items.create!(security: security) }

      assert_equal [ held, sold_long_ago, sold_lately, followed_only ].map(&:ticker), price_requests(mode: mode).keys
    end
  end

  test "a sold security nobody follows is still priced before a followed-only one" do
    family = Family.create!(name: "Smith", currency: "USD")
    followed_only, sold = 2.times.map { |n| Security.create!(ticker: "SEC#{n}", exchange_operating_mic: "XNAS") }.sort_by(&:id)
    trade(sold, family, on: 90.days.ago.to_date)
    trade(sold, family, on: 60.days.ago.to_date, qty: -1)
    family.watchlist_items.create!(security: followed_only)

    assert_equal [ sold, followed_only ].map(&:ticker), price_requests.keys
  end

  test "looks up again the grants that still have no security" do
    account = Family.create!(name: "Smith", currency: "USD").accounts.create!(name: "Plan", currency: "USD", balance: 0, accountable: Investment.new(subtype: "stock_plan"))
    grant = account.equity_grants.create!(ticker: "ACME")
    clear_enqueued_jobs

    assert_enqueued_with(job: EquityGrantSecurityJob, args: [ grant ]) { price_requests }
  end

  test "an offline followed security is not imported" do
    family = Family.create!(name: "Smith", currency: "USD")
    family.benchmarks.create!(security: Security.create!(ticker: "OFFL", exchange_operating_mic: "XNAS", offline: true))
    family.benchmarks.create!(security: Security.create!(ticker: "ONLN", exchange_operating_mic: "XNAS"))

    assert_equal [ "ONLN" ], price_requests.keys
  end

  test "a snapshot asks for a followed security's snapshot range only" do
    benchmark = Security.create!(ticker: "BNCH", exchange_operating_mic: "XNAS")
    Family.create!(name: "Smith", currency: "USD").benchmarks.create!(security: benchmark)

    assert_equal({ "BNCH" => [ [ snapshot_start_date, market_today ] ] }, price_requests(mode: :snapshot))
  end

  test "a followed-only security gets no classification or constituents request" do
    benchmark = Security.create!(ticker: "BNCH", exchange_operating_mic: "XNAS")
    Family.create!(name: "Smith", currency: "USD").benchmarks.create!(security: benchmark)

    Security.any_instance.expects(:import_provider_prices).once
    Security.any_instance.expects(:import_provider_details)
            .with(clear_cache: false, include_classification: false, include_constituents: false).once

    MarketDataImporter.new(mode: :full).import_security_prices
  end

  test "a held security that is also followed keeps its classification and constituents request" do
    held = Security.create!(ticker: "HELD", exchange_operating_mic: "XNAS")
    family = Family.create!(name: "Smith", currency: "USD")
    trade(held, family, on: 40.days.ago.to_date)
    family.watchlist_items.create!(security: held)

    Security.any_instance.expects(:import_provider_prices).once
    Security.any_instance.expects(:import_provider_details)
            .with(clear_cache: false, include_classification: true, include_constituents: true).once

    MarketDataImporter.new(mode: :snapshot).import_security_prices
  end

  # Following it prices it again, but its position closed before the snapshot.
  test "a followed security sold before the snapshot gets no classification request from a snapshot" do
    sold = Security.create!(ticker: "SOLD", exchange_operating_mic: "XNAS")
    family = Family.create!(name: "Smith", currency: "USD")
    trade(sold, family, on: 90.days.ago.to_date)
    trade(sold, family, on: 60.days.ago.to_date, qty: -1)
    family.watchlist_items.create!(security: sold)

    Security.any_instance.expects(:import_provider_prices).once
    Security.any_instance.expects(:import_provider_details)
            .with(clear_cache: false, include_classification: false, include_constituents: false).once

    MarketDataImporter.new(mode: :snapshot).import_security_prices
  end

  private
    # Runs an import and returns the ranges asked of the provider by ticker,
    # without the days the price importer adds before each start.
    def price_requests(mode: :full)
      requests = Hash.new { |hash, symbol| hash[symbol] = [] }
      empty = provider_success_response([])
      @provider.define_singleton_method(:fetch_security_prices) do |symbol:, start_date:, end_date:, **|
        requests[symbol] << [ start_date + SECURITY_PRICE_BUFFER, end_date ]
        empty
      end
      @provider.stubs(:fetch_security_info).returns(provider_success_response(OpenStruct.new(name: "Name", logo_url: "logo")))

      MarketDataImporter.new(mode: mode).import_security_prices
      requests
    end

    def trade(security, family, on:, qty: 1)
      account = family.accounts.find_or_create_by!(name: "Brokerage") do |new_account|
        new_account.assign_attributes(currency: "USD", balance: 0, accountable: Investment.new)
      end
      account.entries.create!(name: "Trade", date: on, amount: qty * 100, currency: "USD",
                              entryable: Trade.new(security: security, qty: qty, price: 100, currency: "USD",
                                                   investment_activity_label: qty.positive? ? "Buy" : "Sell"))
    end

    def market_today
      Date.current.in_time_zone("America/New_York").to_date
    end

    # The base day of ten years for a family still on yesterday's date.
    def ten_year_start
      market_today.yesterday - 10.years - 1.day
    end

    def snapshot_start_date
      MarketDataImporter::SNAPSHOT_DAYS.days.ago.to_date
    end
end
