require "test_helper"

class SimplefinAccount::Investments::HoldingsProcessorTest < ActiveSupport::TestCase
  include EntriesTestHelper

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
      stub(id: "sfa-test", name: "Test Investment Account", account_provider: nil)
    )
    processor.send(:simplefin_account).stubs(:with_lock).yields

    # A plain recorder rather than a mocha argument matcher, so the assertions
    # read against the real keyword arguments.
    recorder = Class.new do
      attr_reader :calls

      def initialize = @calls = []

      def import_holding(**kwargs)
        @calls << kwargs
        Struct.new(:id, :security_id, :qty, :amount, :currency, :date, :external_id)
              .new("h", kwargs[:security].id, kwargs[:quantity], kwargs[:amount],
                   kwargs[:currency], kwargs[:date], kwargs[:external_id])
      end
    end.new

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
      stub(id: "sfa-test", name: "Test Investment Account", account_provider: nil)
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
      stub(id: "sfa-test", name: "Test Investment Account", account_provider: nil)
    )
    processor.send(:simplefin_account).stubs(:with_lock).yields

    recorder = Class.new do
      attr_reader :calls

      def initialize = @calls = []

      def import_holding(**kwargs)
        @calls << kwargs
        Struct.new(:id, :security_id, :qty, :amount, :currency, :date, :external_id)
              .new("h", kwargs[:security].id, kwargs[:quantity], kwargs[:amount],
                   kwargs[:currency], kwargs[:date], kwargs[:external_id])
      end
    end.new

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

  # SimpleFIN drops a position it first reported that same day, so its row is
  # zeroed and the cost left on it is the only one known.
  test "a position reported and sold on one day is priced at the cost left on its zeroed row" do
    account, simplefin_account = linked_investment_account
    sync_holdings(simplefin_account, [ { "id" => "lot", "symbol" => "CUSTOM:SOLD", "shares" => "10", "market_value" => "1800", "cost_basis" => "100" } ])
    sync_holdings(simplefin_account, [])
    row = account.holdings.sole
    assert_equal [ 0, 100, "provider" ], [ row.qty, row.cost_basis, row.cost_basis_source ]

    transfer = create_trade(row.security, account: account, qty: 4, price: 180, date: 1.day.ago.to_date)
    transfer.entryable.update!(investment_activity_label: "Transfer")
    sale = create_trade(row.security, account: account, qty: -10, price: 180, date: Date.current)
    assert_realized_gain 800, sale

    transfer.update!(date: Date.current)
    assert_realized_gain nil, sale, "800 means the figure priced units it may not include"

    transfer.destroy!
    assert_realized_gain 800, sale

    row.reload.set_manual_cost_basis!(120)
    assert_realized_gain 600, sale
    row.unlock_cost_basis!
    assert_realized_gain nil, sale, "600 means the released figure still prices the sale"
  end

  private
    def linked_investment_account
      account = families(:empty).accounts.create!(name: "Brokerage", balance: 1800, cash_balance: 1800, currency: "USD", accountable: Investment.new)
      item = account.family.simplefin_items.create!(name: "SimpleFIN", access_url: "https://example.com/access")
      simplefin_account = item.simplefin_accounts.create!(name: "Brokerage", account_id: "brokerage", currency: "USD", account_type: "investment", current_balance: 1800)
      AccountProvider.create!(account: account, provider: simplefin_account)
      [ account, simplefin_account.reload ]
    end

    def sync_holdings(simplefin_account, payload)
      simplefin_account.update!(raw_holdings_payload: payload)
      SimplefinAccount::Investments::HoldingsProcessor.new(simplefin_account).process
    end

    def assert_realized_gain(expected, sale, message = nil)
      2.times do
        Holding::Materializer.new(sale.account.reload, strategy: :reverse).materialize_holdings
        gain = Trade.find(sale.entryable_id).realized_gain_loss&.value&.amount
        expected.nil? ? assert_nil(gain, message) : assert_equal(expected, gain, message)
      end
    end

    def process_single_holding(holding)
      processor = SimplefinAccount::Investments::HoldingsProcessor.new(nil)
      processor.stubs(:holdings_data).returns([ holding ])
      processor.stubs(:account).returns(accounts(:investment))
      processor.stubs(:resolve_security).returns(securities(:aapl))
      processor.stubs(:institution_reports_total_basis?).returns(false)
      processor.stubs(:simplefin_account).returns(
        stub(id: "sfa-test", name: "Test Investment Account", account_provider: nil)
      )
      processor.send(:simplefin_account).stubs(:with_lock).yields

      recorder = Class.new do
        attr_reader :calls

        def initialize = @calls = []

        def import_holding(**kwargs)
          @calls << kwargs
          Struct.new(:id, :security_id, :qty, :amount, :currency, :date, :external_id)
                .new("h", kwargs[:security].id, kwargs[:quantity], kwargs[:amount],
                     kwargs[:currency], kwargs[:date], kwargs[:external_id])
        end
      end.new
      processor.stubs(:import_adapter).returns(recorder)

      processor.process

      assert_equal 1, recorder.calls.size
      recorder.calls.first
    end
end
