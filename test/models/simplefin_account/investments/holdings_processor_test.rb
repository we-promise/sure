require "test_helper"

class SimplefinAccount::Investments::HoldingsProcessorTest < ActiveSupport::TestCase
  setup do
    @processor = SimplefinAccount::Investments::HoldingsProcessor.new(nil)
  end

  test "cost_basis source is used unchanged as per share basis" do
    payload = {
      "cost_basis" => "16.61",
      "total_cost" => "9588.61",
      "value" => "10108.16"
    }

    raw_cost_basis, source_key = @processor.send(:cost_basis_from, payload)
    cost_basis = @processor.send(:normalize_cost_basis, raw_cost_basis, BigDecimal("577.279"), source_key)

    assert_equal BigDecimal("16.61"), cost_basis
    assert_equal "cost_basis", source_key
  end

  test "basis source is used unchanged as per share basis" do
    payload = {
      "basis" => "16.61",
      "total_cost" => "9588.61"
    }

    raw_cost_basis, source_key = @processor.send(:cost_basis_from, payload)
    cost_basis = @processor.send(:normalize_cost_basis, raw_cost_basis, BigDecimal("577.279"), source_key)

    assert_equal BigDecimal("16.61"), cost_basis
    assert_equal "basis", source_key
  end

  test "total_cost source is normalized to per share basis" do
    payload = {
      "total_cost" => "9588.61"
    }

    raw_cost_basis, source_key = @processor.send(:cost_basis_from, payload)
    cost_basis = @processor.send(:normalize_cost_basis, raw_cost_basis, BigDecimal("577.279"), source_key)

    assert_equal BigDecimal("9588.61") / BigDecimal("577.279"), cost_basis
    assert_equal "total_cost", source_key
  end

  test "value source is normalized to per share basis" do
    payload = {
      "value" => "9588.61"
    }

    raw_cost_basis, source_key = @processor.send(:cost_basis_from, payload)
    cost_basis = @processor.send(:normalize_cost_basis, raw_cost_basis, BigDecimal("577.279"), source_key)

    assert_equal BigDecimal("9588.61") / BigDecimal("577.279"), cost_basis
    assert_equal "value", source_key
  end

  test "total cost source with zero quantity returns nil" do
    payload = {
      "total_cost" => "9588.61"
    }

    raw_cost_basis, source_key = @processor.send(:cost_basis_from, payload)
    cost_basis = @processor.send(:normalize_cost_basis, raw_cost_basis, BigDecimal("0"), source_key)

    assert_nil cost_basis
    assert_equal "total_cost", source_key
  end

  test "total cost source with nil quantity returns nil" do
    payload = {
      "total_cost" => "9588.61"
    }

    raw_cost_basis, source_key = @processor.send(:cost_basis_from, payload)
    cost_basis = @processor.send(:normalize_cost_basis, raw_cost_basis, nil, source_key)

    assert_nil cost_basis
    assert_equal "total_cost", source_key
  end

  test "cost_basis from a known total-basis institution is divided by qty" do
    # Issue #1718 / #1182: Vanguard populates cost_basis with the total
    # position cost. When the institution is on the allowlist we divide.
    cost_basis = @processor.send(
      :normalize_cost_basis,
      BigDecimal("22004.40"),
      BigDecimal("139.00"),
      "cost_basis",
      true # institution_reports_total_basis?
    )

    assert_in_delta 158.30, cost_basis.to_f, 0.01
  end

  test "basis from a known total-basis institution is divided by qty" do
    cost_basis = @processor.send(
      :normalize_cost_basis,
      BigDecimal("9000.00"),
      BigDecimal("200"),
      "basis",
      true
    )

    assert_equal BigDecimal("45.00"), cost_basis
  end

  test "cost_basis from a compliant institution is kept untouched (no false divide)" do
    # Codex regression: a legitimate per-share basis on a holding with a
    # large unrealized loss (e.g. $100/share basis now worth $5/share) must
    # NOT be divided by qty. Per the SimpleFIN spec, cost_basis is per-share
    # — only the institution allowlist should override that.
    cost_basis = @processor.send(
      :normalize_cost_basis,
      BigDecimal("100.00"),
      BigDecimal("100"),
      "cost_basis",
      false
    )

    assert_equal BigDecimal("100.00"), cost_basis
  end

  test "institution_reports_total_basis? matches Vanguard, Fidelity, Schwab, and E*Trade org metadata" do
    cases = {
      { "name" => "Vanguard" }                          => true,
      { "name" => "VANGUARD BROKERAGE" }                => true,
      { "name" => "Fidelity Investments" }              => true,
      { "domain" => "vanguard.com" }                    => true,
      { "domain" => "401k.fidelity.com" }               => true,
      { "name" => "Charles Schwab", "domain" => "schwab.com" } => true,
      { "name" => "E*Trade" }                           => true,
      { "domain" => "us.etrade.com" }                   => true,
      { "name" => "Chase" }                             => false,
      {}                                                => false
    }

    cases.each do |org, expected|
      account = Struct.new(:org_data).new(org)
      processor = SimplefinAccount::Investments::HoldingsProcessor.new(account)
      assert_equal expected,
        processor.send(:institution_reports_total_basis?),
        "org_data #{org.inspect} expected #{expected}"
    end
  end

  test "cost_basis from Charles Schwab is divided by qty (#2626)" do
    # Schwab reports `cost_basis` as the total position cost, not per-share,
    # in violation of the SimpleFIN spec — same failure mode as Vanguard
    # (#1182) and Fidelity (#1718). Observed on two independent Sure
    # instances via raw SimpleFIN payloads, e.g.:
    #   { "shares" => "651.00", "cost_basis" => "30162.36", "purchase_price" => "46.33235" }
    # Left uncorrected, Holding#calculate_trend later multiplies this
    # (mislabeled-as-per-share) total by qty again when reconstructing the
    # position's original cost, inflating a holding's unrealized loss by
    # roughly qty× — e.g. a $46,950 position showing a -99.8% / -$19.6M
    # "return" instead of its true +55.7% gain.
    cost_basis = @processor.send(
      :normalize_cost_basis,
      BigDecimal("30162.36"),
      BigDecimal("651"),
      "cost_basis",
      true # institution_reports_total_basis?
    )

    assert_in_delta 46.33, cost_basis.to_f, 0.01
  end

  test "cost_basis from E*Trade is divided by qty (#3618)" do
    # Same failure mode as Vanguard/Fidelity (#1718) and Schwab (#2626):
    # E*Trade's cost_basis is total position cost, not per-share.
    cost_basis = @processor.send(
      :normalize_cost_basis,
      BigDecimal("3850.00"),
      BigDecimal("100"),
      "cost_basis",
      true # institution_reports_total_basis?
    )

    assert_in_delta 38.50, cost_basis.to_f, 0.01
  end

  test "missing cost basis fields return nil" do
    payload = {
      "market_value" => "10108.16"
    }

    raw_cost_basis, source_key = @processor.send(:cost_basis_from, payload)
    cost_basis = @processor.send(:normalize_cost_basis, raw_cost_basis, BigDecimal("577.279"), source_key)

    assert_nil raw_cost_basis
    assert_nil source_key
    assert_nil cost_basis
  end

  test "lots of the same security combine into one position" do
    # SimpleFIN reports one record per lot. A 401k splitting employee deferral
    # from employer match sends two records for the same fund, and `holdings` is
    # uniquely indexed on (account_id, security_id, date, currency), so importing
    # them separately made the second overwrite the first.
    security = securities(:aapl)
    processor = SimplefinAccount::Investments::HoldingsProcessor.new(nil)

    processor.stubs(:holdings_data).returns([
      { "id" => "lot-b", "symbol" => "AAPL", "shares" => "11.891485", "market_value" => "3070.14", "cost_basis" => "200.00" },
      { "id" => "lot-a", "symbol" => "AAPL", "shares" => "2.378397",  "market_value" => "614.05",  "cost_basis" => "250.00" }
    ])
    processor.stubs(:account).returns(accounts(:investment))
    processor.stubs(:resolve_security).returns(security)
    processor.stubs(:institution_reports_total_basis?).returns(false)

    # The processor logs simplefin_account.id per lot, so the stub has to
    # answer it as well as account_provider.
    processor.stubs(:simplefin_account).returns(
      stub(id: "sfa-test", name: "Test Investment Account", account_provider: nil, currency: "USD")
    )
    processor.send(:simplefin_account).stubs(:with_lock).yields

    # A plain recorder rather than a mocha argument matcher, so the assertions
    # read against the real keyword arguments.
    recorder = recording_import_adapter

    processor.stubs(:import_adapter).returns(recorder)

    processor.process

    assert_equal 1, recorder.calls.size, "expected the two lots to collapse into a single position"

    position = recorder.calls.first
    assert_in_delta 14.269882, position[:quantity].to_f, 0.000001
    assert_in_delta 3684.19,   position[:amount].to_f,   0.01

    # cost_basis is stored per share, so lots combine as a share-weighted
    # average: (11.891485*200 + 2.378397*250) / 14.269882
    assert_in_delta 208.333, position[:cost_basis].to_f, 0.01

    # price is re-derived from the combined position
    assert_in_delta 258.1781, position[:price].to_f, 0.01
  end

  test "each day's sync keeps its own holding row" do
    # The external_id carries the snapshot date, so the next day's sync
    # creates a new row instead of finding yesterday's by id and moving it
    # forward. Without that, the account never has more than one row per
    # security and its holdings history collapses onto the latest day.
    account = accounts(:investment)
    security = Security.create!(ticker: "DAILY", name: "Daily Snapshot Fund")
    processor = SimplefinAccount::Investments::HoldingsProcessor.new(nil)
    processor.stubs(:account).returns(account)
    processor.stubs(:resolve_security).returns(security)
    processor.stubs(:institution_reports_total_basis?).returns(false)
    processor.stubs(:simplefin_account).returns(
      stub(id: "sfa-test", name: "Test Investment Account", account_provider: nil, currency: "USD")
    )
    processor.send(:simplefin_account).stubs(:with_lock).yields

    first_day = Date.current

    processor.stubs(:holdings_data).returns([
      { "id" => "lot-a", "symbol" => "DAILY", "shares" => "10", "market_value" => "1000" }
    ])
    processor.process

    travel_to 1.day.from_now do
      processor.stubs(:holdings_data).returns([
        { "id" => "lot-a", "symbol" => "DAILY", "shares" => "12", "market_value" => "1260" }
      ])
      processor.process
    end

    holdings = account.holdings.where(security: security).order(:date)

    assert_equal [ first_day, first_day + 1 ], holdings.map(&:date)
    assert_equal [ 10, 12 ], holdings.map { |h| h.qty.to_i }
    assert_equal [ "simplefin_lot-a_#{first_day}", "simplefin_lot-a_#{first_day + 1}" ], holdings.map(&:external_id)
  end

  test "a position with any unknown-basis lot reports no aggregate basis" do
    # Averaging only the lots that reported a basis would apply that figure to
    # shares whose cost is unknown, fabricating cost and gain/loss.
    security = securities(:aapl)
    processor = SimplefinAccount::Investments::HoldingsProcessor.new(nil)

    processor.stubs(:holdings_data).returns([
      { "id" => "lot-known",   "symbol" => "AAPL", "shares" => "10", "market_value" => "2000.00", "cost_basis" => "100.00" },
      { "id" => "lot-unknown", "symbol" => "AAPL", "shares" => "10", "market_value" => "2000.00" }
    ])
    processor.stubs(:account).returns(accounts(:investment))
    processor.stubs(:resolve_security).returns(security)
    processor.stubs(:institution_reports_total_basis?).returns(false)
    processor.stubs(:simplefin_account).returns(
      stub(id: "sfa-test", name: "Test Investment Account", account_provider: nil, currency: "USD")
    )
    processor.send(:simplefin_account).stubs(:with_lock).yields

    recorder = recording_import_adapter

    processor.stubs(:import_adapter).returns(recorder)

    processor.process

    assert_equal 1, recorder.calls.size
    position = recorder.calls.first

    # quantity and value still aggregate
    assert_in_delta 20.0,   position[:quantity].to_f, 0.000001
    assert_in_delta 4000.0, position[:amount].to_f,   0.01

    # but the basis is unknown for the position as a whole, NOT $100/share
    assert_nil position[:cost_basis]
  end

  test "an investment holding uses the account currency when the provider reports a ticker as currency (#2856)" do
    # Wealthfront reports the Grayscale Ethereum Mini Trust ETF with
    # "currency" => "ETH". Storing that as the holding currency made
    # Holding#amount_money raise Money::Currency::UnknownCurrencyError.
    security = securities(:aapl)
    processor = SimplefinAccount::Investments::HoldingsProcessor.new(nil)

    processor.stubs(:holdings_data).returns([
      {
        "id" => "eth-etf",
        "symbol" => "ETH",
        "description" => "Grayscale Ethereum Mini Trust ETF",
        "shares" => "10",
        "market_value" => "230.57",
        "currency" => "ETH"
      }
    ])
    processor.stubs(:account).returns(accounts(:investment))
    processor.stubs(:resolve_security).returns(security)
    processor.stubs(:institution_reports_total_basis?).returns(false)
    processor.stubs(:simplefin_account).returns(
      stub(id: "sfa-test", name: "Wealthfront", account_provider: nil, currency: "USD")
    )
    processor.send(:simplefin_account).stubs(:with_lock).yields

    recorder = recording_import_adapter

    processor.stubs(:import_adapter).returns(recorder)

    processor.process

    assert_equal 1, recorder.calls.size
    assert_equal "USD", recorder.calls.first[:currency]
  end

  test "a currency that repeats the symbol is kept only for cash" do
    rows = [
      { "id" => "cash", "symbol" => "USD", "description" => "US Dollar", "shares" => "500.25", "market_value" => "500.25", "currency" => "USD" },
      { "id" => "margin", "symbol" => "USD", "description" => "US Dollar", "shares" => "-40", "market_value" => "-40.00", "currency" => "usd" },
      { "id" => "amd", "symbol" => "AMD", "description" => "Advanced Micro Devices", "shares" => "10", "market_value" => "2000", "currency" => "AMD" },
      { "id" => "no-value", "symbol" => "BND", "description" => "Vanguard Total Bond Market ETF", "shares" => "10", "price" => "73", "currency" => "BND" }
    ]

    currencies = rows.to_h do |row|
      processor = SimplefinAccount::Investments::HoldingsProcessor.new(nil)
      processor.stubs(:holdings_data).returns([ row ])
      processor.stubs(:account).returns(accounts(:investment))
      processor.stubs(:resolve_security).returns(securities(:aapl))
      processor.stubs(:institution_reports_total_basis?).returns(false)
      processor.stubs(:simplefin_account).returns(
        stub(id: "sfa-test", name: "Canadian brokerage", account_provider: nil, currency: "CAD")
      )
      processor.send(:simplefin_account).stubs(:with_lock).yields
      recorder = recording_import_adapter
      processor.stubs(:import_adapter).returns(recorder)

      processor.process

      [ row["id"], recorder.calls.sole[:currency] ]
    end

    assert_equal({ "cash" => "USD", "margin" => "USD", "amd" => "CAD", "no-value" => "CAD" }, currencies)
  end

  test "a holding in a real ISO currency keeps that currency (#2856)" do
    security = securities(:aapl)
    processor = SimplefinAccount::Investments::HoldingsProcessor.new(nil)

    processor.stubs(:holdings_data).returns([
      {
        "id" => "eur-fund",
        "symbol" => "VWCE",
        "description" => "Vanguard FTSE All-World",
        "shares" => "10",
        "market_value" => "1200.00",
        "currency" => "eur"
      }
    ])
    processor.stubs(:account).returns(accounts(:investment))
    processor.stubs(:resolve_security).returns(security)
    processor.stubs(:institution_reports_total_basis?).returns(false)
    processor.stubs(:simplefin_account).returns(
      stub(id: "sfa-test", name: "Wealthfront", account_provider: nil, currency: "USD")
    )
    processor.send(:simplefin_account).stubs(:with_lock).yields

    recorder = recording_import_adapter

    processor.stubs(:import_adapter).returns(recorder)

    processor.process

    assert_equal 1, recorder.calls.size
    assert_equal "EUR", recorder.calls.first[:currency]
  end

  test "a holding in a supported non-ISO currency keeps that currency" do
    security = securities(:aapl)
    processor = SimplefinAccount::Investments::HoldingsProcessor.new(nil)

    processor.stubs(:holdings_data).returns([
      {
        "id" => "cnh-fund",
        "symbol" => "VWCE",
        "description" => "Vanguard FTSE All-World",
        "shares" => "10",
        "market_value" => "1200.00",
        "currency" => "CNH"
      }
    ])
    processor.stubs(:account).returns(accounts(:investment))
    processor.stubs(:resolve_security).returns(security)
    processor.stubs(:institution_reports_total_basis?).returns(false)
    processor.stubs(:simplefin_account).returns(
      stub(id: "sfa-test", name: "Wealthfront", account_provider: nil, currency: "USD")
    )
    processor.send(:simplefin_account).stubs(:with_lock).yields

    recorder = recording_import_adapter

    processor.stubs(:import_adapter).returns(recorder)

    processor.process

    assert_equal 1, recorder.calls.size
    assert_equal "CNH", recorder.calls.first[:currency]
  end

  test "an investment account keeps an ETF ticker out of the crypto namespace (#2856)" do
    assert_resolves(account: accounts(:investment), symbol: "ETH",
                    description: "Grayscale Ethereum Mini Trust ETF", expected: "ETH")
  end

  test "a crypto account still namespaces its tickers as crypto (#2856)" do
    assert_resolves(account: accounts(:crypto), symbol: "ETH", description: "Ethereum",
                    expected: "CRYPTO:ETH")
  end

  test "an investment account inferred for a crypto exchange still namespaces crypto (#2856)" do
    assert_resolves(account: accounts(:investment), symbol: "BTC", description: "Bitcoin",
                    expected: "CRYPTO:BTC")
  end

  test "a crypto-named investment account namespaces tickers outside the known list" do
    assert_resolves(account: accounts(:investment), symbol: "ADA", description: "Cardano",
                    simplefin_name: "Crypto Portfolio", expected: "CRYPTO:ADA")
  end

  test "a crypto-named investment account keeps an ETF ticker out of the crypto namespace" do
    assert_resolves(account: accounts(:investment), symbol: "ETH",
                    description: "Grayscale Ethereum Mini Trust ETF",
                    simplefin_name: "Crypto Portfolio", expected: "ETH")
  end

  test "a fund description that mentions crypto stays an equity" do
    assert_resolves(account: accounts(:investment), symbol: "ETH",
                    description: "Grayscale Ethereum Mini Trust ETF (Crypto)", expected: "ETH")
  end

  test "an investment ETF ticker never attaches to a crypto security" do
    processor = SimplefinAccount::Investments::HoldingsProcessor.new(nil)
    processor.stubs(:account).returns(accounts(:investment))
    processor.stubs(:simplefin_account).returns(stub(name: "Wealthfront"))

    crypto_security = Security.new(ticker: "ETHUSD", exchange_operating_mic: Provider::BinancePublic::BINANCE_MIC)
    Security::Resolver.stubs(:new).returns(stub(resolve: crypto_security))

    resolved = processor.send(:resolve_security, "ETH", "Grayscale Ethereum Mini Trust ETF")

    assert_equal "ETH", resolved.ticker
    assert resolved.offline?
    refute resolved.crypto?
  end

  test "a genuine crypto asset keeps the provider's crypto security" do
    processor = SimplefinAccount::Investments::HoldingsProcessor.new(nil)
    processor.stubs(:account).returns(accounts(:investment))
    processor.stubs(:simplefin_account).returns(stub(name: "Wealthfront"))

    crypto_security = Security.new(ticker: "ADAUSD", exchange_operating_mic: Provider::BinancePublic::BINANCE_MIC)
    Security::Resolver.stubs(:new).returns(stub(resolve: crypto_security))

    resolved = processor.send(:resolve_security, "ADA", "Cardano")

    assert_equal crypto_security, resolved
    assert resolved.crypto?
  end

  test "an explicit zero market_value is kept instead of falling back to purchase_price" do
    # A delisted, worthless position: SimpleFIN reports market_value 0.00 but a
    # non-zero purchase_price. Falling back to the purchase price stored it at
    # its cost, overstating holdings and the balance history's derived cash.
    position = process_single_holding(
      "id" => "lot-worthless", "symbol" => "AAPL", "shares" => "1.00",
      "market_value" => "0.00", "cost_basis" => "100.00", "purchase_price" => "100.00"
    )

    assert_in_delta 1.0, position[:quantity].to_f, 0.000001
    assert_equal 0, position[:amount].to_d
    assert_equal 0, position[:price].to_d
    assert_in_delta 100.0, position[:cost_basis].to_f, 0.01
  end

  test "a missing, unparseable, non-finite or negative market_value still falls back to purchase_price" do
    [ nil, "", "n/a", "NaN", "-Infinity", "-100.00" ].each do |raw|
      holding = { "id" => "lot-a", "symbol" => "AAPL", "shares" => "2", "purchase_price" => "50.00" }
      holding["market_value"] = raw unless raw.nil?

      position = process_single_holding(holding)

      assert_in_delta 100.0, position[:amount].to_f, 0.01, "market_value=#{raw.inspect}"
      assert_in_delta 50.0, position[:price].to_f, 0.01, "market_value=#{raw.inspect}"
    end
  end

  private
    def process_single_holding(holding)
      processor = SimplefinAccount::Investments::HoldingsProcessor.new(nil)
      processor.stubs(:holdings_data).returns([ holding ])
      processor.stubs(:account).returns(accounts(:investment))
      processor.stubs(:resolve_security).returns(securities(:aapl))
      processor.stubs(:institution_reports_total_basis?).returns(false)
      processor.stubs(:simplefin_account).returns(
        stub(id: "sfa-test", name: "Test Investment Account", account_provider: nil, currency: "USD")
      )
      processor.send(:simplefin_account).stubs(:with_lock).yields

      recorder = recording_import_adapter
      processor.stubs(:import_adapter).returns(recorder)

      processor.process

      assert_equal 1, recorder.calls.size
      recorder.calls.first
    end

    def recording_import_adapter
      Class.new do
        attr_reader :calls

        def initialize = @calls = []

        def import_holding(**kwargs)
          @calls << kwargs
          Struct.new(:id, :security_id, :qty, :amount, :currency, :date, :external_id)
                .new("h", kwargs[:security].id, kwargs[:quantity], kwargs[:amount],
                     kwargs[:currency], kwargs[:date], kwargs[:external_id])
        end
      end.new
    end

    def assert_resolves(account:, symbol:, description:, expected:, simplefin_name: "Wealthfront")
      processor = SimplefinAccount::Investments::HoldingsProcessor.new(nil)
      processor.stubs(:account).returns(account)
      processor.stubs(:simplefin_account).returns(stub(name: simplefin_name))

      resolved_symbol = nil
      Security::Resolver.stubs(:new).with { |value| resolved_symbol = value; true }
        .returns(stub(resolve: securities(:aapl)))

      processor.send(:resolve_security, symbol, description)

      assert_equal expected, resolved_symbol
    end
end
