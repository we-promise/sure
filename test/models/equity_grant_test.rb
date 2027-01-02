require "test_helper"

class EquityGrantTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @account = accounts(:investment)
    @account.investment.update!(subtype: "stock_plan")
    @grant = @account.equity_grants.create!(ticker: "acme", grant_identifier: "RS1", grant_date: Date.new(2025, 3, 1), total_units: 240)
    @grant.vests.create!(vest_date: Date.new(2026, 3, 15), units: 60)
    @grant.vests.create!(vest_date: Date.new(2026, 6, 15), units: 60)
    @grant.vests.create!(vest_date: Date.new(2027, 3, 15), units: 60)
  end

  test "ticker and grant ID are normalized, a blank ID becomes nil" do
    blank = @account.equity_grants.create!(ticker: " acme ", grant_identifier: "  ")
    another = @account.equity_grants.create!(ticker: "ACME", grant_identifier: "")

    assert_equal "ACME", @grant.ticker
    assert_nil blank.grant_identifier
    assert_nil another.grant_identifier
  end

  test "grants live only on investment accounts, and stay valid when the subtype changes" do
    grant = accounts(:depository).equity_grants.build(ticker: "ACME")

    assert_not grant.valid?
    assert grant.errors.of_kind?(:account, :not_an_investment)

    @account.investment.update!(subtype: "brokerage")
    assert EquityGrant.find(@grant.id).update(total_units: 300)
  end

  test "rejects identifiers and tickers longer than their columns" do
    assert_not @account.equity_grants.build(ticker: "A" * 21).valid?
    assert_not @account.equity_grants.build(ticker: "ACME", grant_identifier: "G" * 101).valid?
  end

  test "splits units into vested and unvested as of a date" do
    as_of = Date.new(2026, 9, 1)

    assert_equal 120, @grant.vested_units(as_of: as_of)
    # 240 granted, 120 vested, 60 scheduled: the unscheduled remainder still counts as unvested.
    assert_equal 120, @grant.unvested_units(as_of: as_of)
  end

  test "a forfeited grant has nothing unvested and its later vests don't count" do
    @grant.update!(forfeited_on: Date.new(2026, 4, 1))
    as_of = Date.new(2026, 9, 1)

    assert_equal 60, @grant.vested_units(as_of: as_of)
    assert_equal 0, @grant.unvested_units(as_of: as_of)
  end

  test "values unvested RSUs at the latest stored price of the resolved security" do
    security = Security.create!(ticker: "ACME", name: "Acme Corp")
    security.prices.create!(date: Date.current, price: 200, currency: "USD")
    security.prices.create!(date: 1.month.ago, price: 150, currency: "USD")
    @grant.update_columns(security_id: security.id)

    grant = EquityGrant.find(@grant.id)
    assert_equal Money.new(200 * 120, "USD"), grant.unvested_value(as_of: Date.new(2026, 9, 1))
  end

  test "a list reads each security's latest price in one query" do
    security = Security.create!(ticker: "ACME", name: "Acme Corp")
    security.prices.create!(date: 1.day.ago, price: 200, currency: "USD")
    security.prices.create!(date: 1.month.ago, price: 150, currency: "USD")
    @grant.update_columns(security_id: security.id)
    unpriced = @account.equity_grants.create!(ticker: "OTHR")
    grants = [ EquityGrant.find(@grant.id), EquityGrant.find(unpriced.id) ]

    assert_queries_count(1) { EquityGrant.load_latest_prices(grants) }
    assert_no_queries { assert_equal [ Money.new(200, "USD"), nil ], grants.map(&:latest_price) }
  end

  test "options are valued above their strike, and not at all without one" do
    security = Security.create!(ticker: "ACME", name: "Acme Corp")
    security.prices.create!(date: Date.current, price: 50, currency: "USD")
    option = @account.equity_grants.create!(ticker: "ACME", grant_type: "option", total_units: 100)
    option.update_columns(security_id: security.id)

    assert_nil EquityGrant.find(option.id).unit_value

    option.update_columns(strike_price: 30)
    assert_equal Money.new(20, "USD"), EquityGrant.find(option.id).unit_value

    option.update_columns(strike_price: 80)
    assert_equal Money.new(0, "USD"), EquityGrant.find(option.id).unit_value
  end

  test "an option quoted in two currencies on one day has no value, and an RSU takes the account's currency" do
    security = Security.create!(ticker: "ACME", name: "Acme Corp")
    { "CAD" => 150, "USD" => 110 }.each { |currency, price| security.prices.create!(date: Date.current, price: price, currency: currency) }
    option = @account.equity_grants.create!(ticker: "ACME", grant_type: "option", total_units: 100, strike_price: 100)
    EquityGrant.where(id: [ option.id, @grant.id ]).update_all(security_id: security.id)
    listed = EquityGrant.find(option.id, @grant.id).tap { |grants| EquityGrant.load_latest_prices(grants) }

    [ listed, EquityGrant.find(option.id, @grant.id) ].each do |grants|
      assert_equal [ nil, Money.new(110, "USD") ], grants.map(&:unit_value)
    end

    security.prices.create!(date: Date.tomorrow, price: 120, currency: "USD")
    assert_equal Money.new(20, "USD"), EquityGrant.find(option.id).unit_value
  end

  test "a price already read isn't kept for another security" do
    security = Security.create!(ticker: "ACME", name: "Acme Corp")
    security.prices.create!(date: Date.current, price: 200, currency: "USD")
    @grant.update_columns(security_id: security.id)
    assert_equal Money.new(200, "USD"), @grant.latest_price

    @grant.update!(ticker: "MSFT")

    assert_nil @grant.latest_price
  end

  test "has no value until its security has been resolved" do
    assert_nil EquityGrant.find(@grant.id).latest_price
  end

  test "looks up its security in the background when the ticker changes" do
    assert_enqueued_with(job: EquityGrantSecurityJob) { @grant.update!(ticker: "ACMX") }
    assert_no_enqueued_jobs(only: EquityGrantSecurityJob) { @grant.update!(total_units: 300) }
  end

  test "a grant saved again before its transaction commits is still looked up" do
    assert_enqueued_jobs(1, only: EquityGrantSecurityJob) do
      EquityGrant.transaction do
        grant = @account.equity_grants.create!(ticker: "WXYZ")
        EquityGrant.find(grant.id).update!(total_units: 10)
      end
    end
  end

  test "a queue that is down doesn't stop a grant from saving, and its lookup is queued later" do
    EquityGrantSecurityJob.stubs(:perform_later).raises(StandardError, "queue down")
    grant = nil
    assert_difference(-> { DebugLogEntry.where(source: "EquityGrant", account: @account).count }, 1) do
      grant = @account.equity_grants.create!(ticker: "WXYZ")
    end
    EquityGrantSecurityJob.unstub(:perform_later)
    @grant.update_columns(security_id: securities(:aapl).id)

    assert_enqueued_jobs(1, only: EquityGrantSecurityJob) { EquityGrant.resolve_missing_securities_later }
    assert_enqueued_with(job: EquityGrantSecurityJob, args: [ grant ])
  end

  test "a new ticker drops the old one's security, and the same ticker keeps it" do
    @grant.update_columns(security_id: securities(:aapl).id)

    @grant.reload.update!(ticker: " acme ")
    assert_equal securities(:aapl), @grant.security

    @grant.update!(ticker: "MSFT")
    assert_nil @grant.reload.security_id
  end

  test "a new ticker drops a security found after the grant was loaded" do
    EquityGrant.find(@grant.id).update_columns(security_id: securities(:aapl).id)

    @grant.update!(ticker: "MSFT")

    assert_nil @grant.reload.security_id
  end

  test "a security given with the ticker is kept and priced, not looked up" do
    Security::Resolver.expects(:new).never
    grant = @account.equity_grants.create!(ticker: "AAPL", security: securities(:aapl))

    assert_enqueued_with(job: ImportFollowedSecurityPricesJob, args: [ securities(:aapl).id ]) { grant.resolve_security! }
    assert_equal securities(:aapl), grant.reload.security
  end

  test "takes the security whose ticker matches exactly, and no other" do
    resolves_to securities(:aapl)

    assert_no_enqueued_jobs(only: ImportFollowedSecurityPricesJob) { @grant.resolve_security! }
    assert_nil @grant.reload.security_id

    apple = @account.equity_grants.create!(ticker: "aapl")
    apple.resolve_security!
    assert_equal securities(:aapl), apple.reload.security
  end

  test "takes a listing stored in the other form of its ticker, when the exchange is known" do
    @account.family.update!(country: "CH")
    { "NESN" => "NESN.SW", "ROG.SW" => "ROG" }.each do |ticker, stored_ticker|
      stored = Security.create!(ticker: stored_ticker, exchange_operating_mic: "XSWX", country_code: "CH", price_provider: "yahoo_finance")
      Security.stubs(:search_provider).returns([ Security.new(ticker: ticker, exchange_operating_mic: "XSWX", country_code: "CH") ])
      Security.any_instance.stubs(:price_data_provider).returns(Provider::YahooFinance.new)
      grant = @account.equity_grants.create!(ticker: ticker)

      assert_no_difference("Security.count") { grant.resolve_security! }
      assert_equal stored, grant.reload.security
    end
  end

  test "doesn't take a suffixed ticker found without a known exchange" do
    @account.family.update!(country: "US")
    Security.stubs(:search_provider).returns([ Security.new(ticker: "ACME.SW", name: "Acme AG", exchange_operating_mic: "XSWX", country_code: "CH") ])

    @grant.resolve_security!

    assert_nil @grant.reload.security_id
  end

  test "prefers a listing in the family's country, and looks everywhere without one" do
    abroad = Security.new(ticker: "ACME", country_code: "CA", exchange_operating_mic: "XTSE")
    home = Security.new(ticker: "ACME", country_code: "US", exchange_operating_mic: "XNAS")
    @account.family.update!(country: "US")

    { [ abroad, home ] => [ "XNAS", "US" ], [ abroad ] => [ nil, nil ] }.each do |listings, (exchange, country)|
      Security.stubs(:search_provider).returns(listings)
      Security::Resolver.expects(:new).with("ACME", exchange_operating_mic: exchange, country_code: country).returns(stub(resolve: nil, provider_search_technical_failure?: false))

      @grant.resolve_security!
    end
  end

  test "a listing abroad doesn't replace the home one when the second search half fails" do
    @account.family.update!(country: "US")
    home = Security.new(ticker: "ACME", country_code: "US", exchange_operating_mic: "XNAS")
    abroad = Security.new(ticker: "ACME", country_code: "CA", exchange_operating_mic: "XTSE")
    Security.stubs(:search_provider).with { |_ticker, **options| options[:country_code] }.returns([ home ])
    Security.stubs(:search_provider).with { |_ticker, technical_failure:, **options| options[:exchange_operating_mic] && (technical_failure.call(nil) || true) }.returns([ abroad ])

    assert_raises(EquityGrant::SecurityLookupFailed) { @grant.resolve_security! }
    assert_nil @grant.resolve_security!(last_try: true)
    assert_nil @grant.reload.security_id
  end

  test "a home listing without an exchange is taken over a stored one abroad" do
    @account.family.update!(country: "US")
    Security.create!(ticker: "ACME", name: "Acme Canada", country_code: "CA", exchange_operating_mic: "XTSE")
    Security.stubs(:search_provider).with { |_ticker, technical_failure:, **| technical_failure.call(stub(class: Provider::YahooFinance)) || true }
            .returns([ Security.new(ticker: "ACME", name: "Acme Corp", country_code: "US") ])

    @grant.resolve_security!

    assert_equal "US", @grant.reload.security.country_code
  end

  test "a stored listing whose country is a guess is taken, unless its exchange is abroad" do
    @account.family.update!(country: "US")
    Security.stubs(:search_provider).returns([ Security.new(ticker: "ACME", name: "Acme Corp", country_code: "US") ])
    stored = Security.create!(ticker: "ACME", name: "Acme", country_code: "US", country_source: "user_hint", exchange_operating_mic: "XTSE")

    assert_raises(EquityGrant::SecurityLookupFailed) { @grant.resolve_security! }
    assert_nil @grant.reload.security_id

    stored.update!(exchange_operating_mic: nil)
    @grant.resolve_security!
    assert_equal stored, @grant.reload.security
  end

  test "a stored listing on an exchange abroad isn't the home one, whatever country it names" do
    @account.family.update!(country: "US")
    stored = Security.create!(ticker: "ACME", name: "Acme Canada", country_code: "US", exchange_operating_mic: "XTSE")
    Security.stubs(:search_provider).returns([ Security.new(ticker: "ACME", name: "Acme Corp", country_code: "US", exchange_operating_mic: "XNAS") ])

    @grant.resolve_security!

    assert_equal "XNAS", @grant.reload.security.exchange_operating_mic
    assert_equal "XTSE", stored.reload.exchange_operating_mic
  end

  test "drops a lookup's answer when the ticker changed meanwhile" do
    grant = @account.equity_grants.create!(ticker: "AAPL")
    EquityGrant.find(grant.id).update!(ticker: "MSFT")
    resolves_to securities(:aapl)

    grant.resolve_security!

    assert_nil grant.reload.security_id
  end

  test "a lookup the provider couldn't answer is tried again later" do
    resolves_to Security.new(ticker: "ACME", offline: true, offline_reason: "resolution_pending")

    assert_enqueued_with(job: EquityGrantSecurityJob, args: [ @grant ]) { EquityGrantSecurityJob.perform_now(@grant) }
    assert_nil @grant.reload.security_id
  end

  test "a search that half failed and found only another ticker is tried again later" do
    Security.stubs(:search_provider).with { |_ticker, technical_failure:, **| technical_failure.call(nil) || true }
            .returns([ Security.new(ticker: "AAPL", exchange_operating_mic: "XNAS", country_code: "US") ])
    @account.family.update!(country: nil)

    assert_raises(EquityGrant::SecurityLookupFailed) { @grant.resolve_security! }
    assert_nil @grant.reload.security_id
  end

  test "a grant added while every provider is off is looked up once one is on" do
    @account.family.update!(country: nil)
    grant = @account.equity_grants.create!(ticker: "ZZGAP")
    Security.stubs(:providers).returns([])

    assert_no_difference("Security.count") { assert_nil grant.resolve_security! }
    assert_nil grant.reload.security_id

    Security.unstub(:providers)
    Security.stubs(:search_provider).returns([ Security.new(ticker: "ZZGAP", name: "Gap Co", exchange_operating_mic: "XNAS", country_code: "US") ])
    perform_enqueued_jobs(only: EquityGrantSecurityJob) { EquityGrant.resolve_missing_securities_later }
    assert_equal [ "XNAS", false ], grant.reload.security.then { |security| [ security.exchange_operating_mic, security.offline ] }
  end

  test "a listing already stored is found while every provider is off" do
    stored = Security.create!(ticker: "ZZGAP", name: "Gap Co", exchange_operating_mic: "XNAS")
    grant = @account.equity_grants.create!(ticker: "ZZGAP")
    Security.stubs(:providers).returns([])

    grant.resolve_security!
    assert_equal stored, grant.reload.security
  end

  test "a listing already stored in the family's country is found without a provider" do
    @account.family.update!(country: "US")
    Security.expects(:search_provider).never
    apple = @account.equity_grants.create!(ticker: "AAPL")

    apple.resolve_security!

    assert_equal securities(:aapl), apple.reload.security
  end

  test "a search for the family's own listing that failed is tried again later" do
    @account.family.update!(country: "US")
    Security::Resolver.expects(:new).never

    [ [], [ Security.new(ticker: "ACME", country_code: "CA", exchange_operating_mic: "XTSE") ] ].each do |listings|
      Security.stubs(:search_provider).with { |_ticker, technical_failure:, **| technical_failure.call(nil) || true }.returns(listings)

      assert_enqueued_with(job: EquityGrantSecurityJob, args: [ @grant ]) { EquityGrantSecurityJob.perform_now(@grant) }
    end
  end

  test "the last try takes a listing abroad when a provider keeps failing, and logs when there is none" do
    @account.family.update!(country: "US")
    Security.any_instance.stubs(:price_data_provider).returns(mock)
    abroad = Security.new(ticker: "ACME", name: "Acme Corp", country_code: "CA", exchange_operating_mic: "XTSE")

    { [] => nil, [ abroad ] => "XTSE" }.each do |listings, exchange|
      Security.stubs(:search_provider).with { |_ticker, technical_failure:, **| technical_failure.call(nil) || true }.returns(listings)
      job = EquityGrantSecurityJob.new(@grant)
      job.exception_executions = { [ EquityGrant::SecurityLookupFailed ].to_s => 4 }
      logged = DebugLogEntry.where(source: "EquityGrantSecurityJob", account: @account, family: @account.family)

      assert_difference -> { logged.count }, exchange ? 0 : 1 do
        assert_no_enqueued_jobs(only: EquityGrantSecurityJob) { job.perform_now }
      end
      assert_equal [ exchange ], [ @grant.reload.security&.exchange_operating_mic ]
    end
  end

  test "a grant that ends on a later date still has the vests before it" do
    @grant.update!(total_units: 500, forfeited_on: Date.new(2026, 10, 1))

    assert_equal 60, @grant.unvested_units(as_of: Date.new(2026, 5, 1))
    assert_equal 0, @grant.unvested_units(as_of: Date.new(2026, 10, 2))
  end

  test "forfeiting a grant again keeps the first date" do
    @grant.forfeit!(on: Date.new(2026, 4, 1))
    @grant.forfeit!(on: Date.new(2026, 4, 3))

    assert_equal Date.new(2026, 4, 1), @grant.reload.forfeited_on
  end

  test "says when the schedule adds up to more than was granted" do
    assert_not @grant.overscheduled?

    @grant.vests.create!(vest_date: Date.new(2027, 6, 15), units: 61)

    assert @grant.reload.overscheduled?
  end

  test "a vest can withhold all of its units but not more" do
    vest = @grant.vests.first

    assert vest.update(units_withheld: 60)
    assert_not vest.update(units_withheld: 61)
    assert vest.errors.of_kind?(:units_withheld, :exceeds_units)
  end

  test "a vest takes its account's currency, and refuses one that doesn't exist" do
    vest = @grant.vests.first

    assert_equal @account.currency, vest.currency
    [ "XYZ", "DOLLARS" ].each { |code| assert_not vest.update(currency: code), code }
    assert vest.errors.of_kind?(:currency, :inclusion)
  end

  test "refuses numbers its columns can't hold" do
    assert_not @account.equity_grants.build(ticker: "ACME", total_units: "1e18").valid?
    assert_not @account.equity_grants.build(ticker: "ACME", strike_price: "1e15").valid?
    assert_not @grant.vests.build(vest_date: Date.new(2028, 1, 1), units: "1e18").valid?
  end

  test "grant identifiers are unique per account" do
    assert_not @account.equity_grants.build(ticker: "ACME", grant_identifier: "RS1").valid?
  end

  test "a vest date is unique within a grant" do
    assert_not @grant.vests.build(vest_date: Date.new(2026, 3, 15), units: 1).valid?
  end

  private
    def resolves_to(security)
      Security.stubs(:search_provider).returns([])
      Security::Resolver.any_instance.stubs(:resolve).returns(security)
    end
end
