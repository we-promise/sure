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

  test "parse_decimal tells an unreadable number from zero" do
    assert_equal 0, @processor.send(:parse_decimal, nil)
    assert_equal 0, @processor.send(:parse_decimal, "")
    assert_equal BigDecimal("0"), @processor.send(:parse_decimal, "0.0")
    assert_equal BigDecimal("12.5"), @processor.send(:parse_decimal, "12.5")
    assert_equal BigDecimal("3"), @processor.send(:parse_decimal, 3)

    assert_nil @processor.send(:parse_decimal, "invalid")
    assert_nil @processor.send(:parse_decimal, "NaN")
    assert_nil @processor.send(:parse_decimal, { "amount" => "1" })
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

  test "a position missing from a later same-day payload loses its row for the day" do
    # A position sold during the day, or a sweep fund reported while a
    # deposit settled, would otherwise keep the row an earlier sync gave it,
    # and the balance history counts that row.
    account, provider, processor, simplefin_account = same_day_processor
    kept = Security.create!(ticker: "KEPT", name: "Kept Fund")
    gone = Security.create!(ticker: "GONE", name: "Gone Fund")
    processor.stubs(:resolve_security).with("KEPT", anything).returns(kept)
    processor.stubs(:resolve_security).with("GONE", anything).returns(gone)

    simplefin_account.update!(raw_holdings_payload: [
      { "id" => "lot-k", "symbol" => "KEPT", "shares" => "10", "market_value" => "1000" },
      { "id" => "lot-g", "symbol" => "GONE", "shares" => "5", "market_value" => "500" }
    ])
    processor.process
    assert_equal 2, account.holdings.where(date: Date.current, account_provider: provider).count

    # Same-day rows of another provider and calculated rows are not the
    # payload's to remove.
    other_provider = AccountProvider.create!(account: account, provider: plaid_accounts(:one))
    foreign = account.holdings.create!(security: Security.create!(ticker: "OTHER", name: "Other Fund"),
      account_provider: other_provider, date: Date.current, qty: 4, amount: 400, price: 100, currency: "USD")
    calculated = account.holdings.create!(security: Security.create!(ticker: "CALC", name: "Calculated Fund"),
      date: Date.current, qty: 2, amount: 200, price: 100, currency: "USD")

    simplefin_account.update!(raw_holdings_payload: [
      { "id" => "lot-k", "symbol" => "KEPT", "shares" => "10", "market_value" => "1000" }
    ])
    processor.process

    assert_equal [ kept.id ], account.holdings.where(date: Date.current, account_provider: provider).pluck(:security_id)
    assert Holding.exists?(foreign.id), "purged another provider's row"
    assert Holding.exists?(calculated.id), "purged a calculated row"
  end

  test "a later same-day payload leaves earlier days' rows alone" do
    account, provider, processor, simplefin_account = same_day_processor
    gone = Security.create!(ticker: "GONE", name: "Gone Fund")
    kept = Security.create!(ticker: "KEPT", name: "Kept Fund")
    processor.stubs(:resolve_security).with("GONE", anything).returns(gone)
    processor.stubs(:resolve_security).with("KEPT", anything).returns(kept)

    travel_to 1.day.ago do
      simplefin_account.update!(raw_holdings_payload: [
        { "id" => "lot-g", "symbol" => "GONE", "shares" => "5", "market_value" => "500" }
      ])
      processor.process
    end

    simplefin_account.update!(raw_holdings_payload: [
      { "id" => "lot-k", "symbol" => "KEPT", "shares" => "10", "market_value" => "1000" }
    ])
    processor.process

    assert_equal [ gone.id ], account.holdings.where(date: 1.day.ago.to_date, account_provider: provider).pluck(:security_id)
  end

  test "a payload with a position that failed to import removes nothing" do
    account, provider, processor, simplefin_account = same_day_processor
    kept = Security.create!(ticker: "KEPT", name: "Kept Fund")
    other = Security.create!(ticker: "OTHER", name: "Other Fund")
    processor.stubs(:resolve_security).with("KEPT", anything).returns(kept)
    processor.stubs(:resolve_security).with("OTHER", anything).returns(other)

    simplefin_account.update!(raw_holdings_payload: [
      { "id" => "lot-k", "symbol" => "KEPT", "shares" => "10", "market_value" => "1000" },
      { "id" => "lot-o", "symbol" => "OTHER", "shares" => "5", "market_value" => "500" }
    ])
    processor.process

    processor.stubs(:resolve_security).with("OTHER", anything).returns(nil)
    processor.process

    assert_equal [ kept.id, other.id ].sort, account.holdings.where(date: Date.current, account_provider: provider).pluck(:security_id).sort
  end

  test "a payload with a record it cannot read removes nothing" do
    # A record with no id, or with neither a symbol nor a description, is
    # skipped without being imported, so its position's earlier row for the
    # day has to stay.
    account, provider, processor, simplefin_account = same_day_processor
    kept = Security.create!(ticker: "KEPT", name: "Kept Fund")
    other = Security.create!(ticker: "OTHER", name: "Other Fund")
    processor.stubs(:resolve_security).with("KEPT", anything).returns(kept)
    processor.stubs(:resolve_security).with("OTHER", anything).returns(other)

    [
      { "symbol" => "OTHER", "shares" => "5", "market_value" => "500" },
      { "id" => "lot-o", "shares" => "5", "market_value" => "500" }
    ].each do |unreadable|
      simplefin_account.update!(raw_holdings_payload: [
        { "id" => "lot-k", "symbol" => "KEPT", "shares" => "10", "market_value" => "1000" },
        { "id" => "lot-o", "symbol" => "OTHER", "shares" => "5", "market_value" => "500" }
      ])
      processor.process

      simplefin_account.update!(raw_holdings_payload: [
        { "id" => "lot-k", "symbol" => "KEPT", "shares" => "10", "market_value" => "1000" },
        unreadable
      ])
      processor.process

      assert_equal [ kept.id, other.id ].sort,
        account.holdings.where(date: Date.current, account_provider: provider).pluck(:security_id).sort,
        "purged a row for #{unreadable.inspect}"
    end
  end

  test "a position now reported with nothing in it loses its row for the day" do
    account, provider, processor, simplefin_account = same_day_processor
    kept = Security.create!(ticker: "KEPT", name: "Kept Fund")
    gone = Security.create!(ticker: "GONE", name: "Gone Fund")
    processor.stubs(:resolve_security).with("KEPT", anything).returns(kept)
    processor.stubs(:resolve_security).with("GONE", anything).returns(gone)

    [
      { "shares" => "0", "market_value" => "0" },
      { "shares" => 0, "market_value" => 0 },
      { "shares" => "0.0", "market_value" => "0.00" }
    ].each do |empty|
      simplefin_account.update!(raw_holdings_payload: [
        { "id" => "lot-k", "symbol" => "KEPT", "shares" => "10", "market_value" => "1000" },
        { "id" => "lot-g", "symbol" => "GONE", "shares" => "5", "market_value" => "500" }
      ])
      processor.process

      simplefin_account.update!(raw_holdings_payload: [
        { "id" => "lot-k", "symbol" => "KEPT", "shares" => "10", "market_value" => "1000" },
        { "id" => "lot-g", "symbol" => "GONE" }.merge(empty)
      ])
      processor.process

      assert_equal [ kept.id ], account.holdings.where(date: Date.current, account_provider: provider).pluck(:security_id),
        "kept a row for #{empty.inspect}"
    end
  end

  test "a record with a number it cannot read removes nothing" do
    # An unreadable quantity is not a zero quantity. Read as zero, the record
    # would look like an empty position and its earlier row would be purged.
    account, provider, processor, simplefin_account = same_day_processor
    kept = Security.create!(ticker: "KEPT", name: "Kept Fund")
    other = Security.create!(ticker: "OTHER", name: "Other Fund")
    processor.stubs(:resolve_security).with("KEPT", anything).returns(kept)
    processor.stubs(:resolve_security).with("OTHER", anything).returns(other)

    {
      { "shares" => "invalid", "market_value" => "0" } => [ "quantity" ],
      { "shares" => "0", "market_value" => "N/A" } => [ "market_value" ],
      { "shares" => "5", "price" => "unknown" } => [ "price" ],
      # Rails calls false and an empty array blank, so read as blank they
      # would be zero.
      { "shares" => false } => [ "quantity" ],
      { "shares" => [], "market_value" => {} } => [ "quantity", "market_value" ],
      { "shares" => true, "market_value" => "0" } => [ "quantity" ]
    }.each do |numbers, fields|
      simplefin_account.update!(raw_holdings_payload: [
        { "id" => "lot-k", "symbol" => "KEPT", "shares" => "10", "market_value" => "1000" },
        { "id" => "lot-o", "symbol" => "OTHER", "shares" => "5", "market_value" => "500" }
      ])
      processor.process

      simplefin_account.update!(raw_holdings_payload: [
        { "id" => "lot-k", "symbol" => "KEPT", "shares" => "10", "market_value" => "1000" },
        { "id" => "lot-o", "symbol" => "OTHER" }.merge(numbers)
      ])
      assert_difference "DebugLogEntry.count", 1 do
        processor.process
      end

      assert_equal [ kept.id, other.id ].sort,
        account.holdings.where(date: Date.current, account_provider: provider).pluck(:security_id).sort,
        "purged a row for #{numbers.inspect}"

      skipped = DebugLogEntry.order(:created_at).last.metadata["not_imported"]
      assert_equal [ { "reason" => "malformed_number", "fields" => fields, "id" => "lot-o", "symbol" => "OTHER" } ], skipped
    end
  end

  test "a position with a lot that was not read keeps its last holding" do
    # A position is the sum of its lots. With one lot unread, the lots that
    # were read are a part of the position, and writing them would put that
    # part in place of a known holding.
    account, provider, processor, simplefin_account = same_day_processor
    fund = Security.create!(ticker: "FUND", name: "Split Fund")
    processor.stubs(:resolve_security).with("FUND", anything).returns(fund)
    lots = [
      { "id" => "lot-a", "symbol" => "FUND", "shares" => "10", "market_value" => "1000" },
      { "id" => "lot-b", "symbol" => "FUND", "shares" => "5", "market_value" => "500" }
    ]

    {
      lots.last.merge("market_value" => "N/A") => "malformed_number",
      # The resolver reads the symbol in upper case, so this lot is of the
      # same position.
      lots.last.merge("symbol" => "fund", "market_value" => "N/A") => "malformed_number",
      # The resolver strips the symbol as well.
      lots.last.merge("symbol" => " FUND ", "market_value" => "N/A") => "malformed_number",
      lots.last.except("id") => "missing_id",
      lots.last.except("shares", "market_value") => "missing_measurements",
      # A record with no symbol and no description may be any position's lot,
      # with or without an id, as may a record that is not a hash at all.
      lots.last.except("symbol") => "no_symbol_or_description",
      lots.last.except("id", "symbol") => "missing_id",
      "lot-b" => "not_a_record"
    }.each do |unread, reason|
      simplefin_account.update!(raw_holdings_payload: lots)
      processor.process
      row = account.holdings.find_by!(account_provider: provider, security: fund, date: Date.current)
      assert_equal 15, row.qty

      simplefin_account.update!(raw_holdings_payload: [ lots.first, unread ])
      assert_difference "DebugLogEntry.count", 1 do
        processor.process
      end

      assert_equal 15, row.reload.qty, "wrote the lot that was read over the position for #{reason}"
      assert_equal 1500, row.amount
      reasons = DebugLogEntry.order(:created_at).last.metadata["not_imported"].map { |record| record["reason"] }
      assert_equal [ reason, "incomplete_position" ], reasons
    end
  end

  test "a crypto lot that was not read under another alias keeps its position's last holding" do
    # BTC and CRYPTO:BTC resolve to the same security, so they are lots of
    # one position.
    account, provider, processor, simplefin_account = same_day_processor
    btc = Security.create!(ticker: "CRYPTO:BTC", name: "Bitcoin")
    Security::Resolver.stubs(:new).with("CRYPTO:BTC").returns(stub(resolve: btc))
    lots = [
      { "id" => "lot-a", "symbol" => "BTC", "shares" => "10", "market_value" => "1000" },
      { "id" => "lot-b", "symbol" => "CRYPTO:BTC", "shares" => "5", "market_value" => "500" }
    ]

    [ lots, lots.reverse ].each do |read, unread|
      simplefin_account.update!(raw_holdings_payload: lots)
      processor.process
      row = account.holdings.find_by!(account_provider: provider, security: btc, date: Date.current)
      assert_equal 15, row.qty

      simplefin_account.update!(raw_holdings_payload: [ read, unread.merge("market_value" => "N/A") ])
      processor.process

      assert_equal 15, row.reload.qty, "wrote the #{read["symbol"]} lot over the position"
    end
  end

  test "a lot that was not read leaves the same security's position in another currency alone" do
    # Positions are kept per currency, so the EUR lot that was not read says
    # nothing about the USD position.
    account, provider, processor, simplefin_account = same_day_processor
    fund = Security.create!(ticker: "FUND", name: "Dual Fund")
    processor.stubs(:resolve_security).with("FUND", anything).returns(fund)
    usd = { "id" => "lot-usd", "symbol" => "FUND", "shares" => "10", "market_value" => "1000", "currency" => "USD" }
    eur = { "id" => "lot-eur", "symbol" => "FUND", "shares" => "5", "market_value" => "500", "currency" => "EUR" }

    simplefin_account.update!(raw_holdings_payload: [ usd, eur ])
    processor.process

    simplefin_account.update!(raw_holdings_payload: [ usd.merge("shares" => "12", "market_value" => "1200"), eur.merge("shares" => "N/A") ])
    processor.process

    rows = account.holdings.where(account_provider: provider, security: fund, date: Date.current)
    assert_equal({ "USD" => 12, "EUR" => 5 }, rows.pluck(:currency, :qty).to_h)
  end

  test "a position with a lot that was not read is carried into a new day" do
    # On the first run of a day the saved positions date the provider's
    # latest snapshot today, and the readers take that day's rows. The
    # position that was not written would drop out of view, so its latest
    # earlier row is written again for the day.
    account, provider, processor, simplefin_account = same_day_processor
    account.holdings.delete_all
    fund = Security.create!(ticker: "FUND", name: "Split Fund")
    other = Security.create!(ticker: "OTHER", name: "Other Fund")
    processor.stubs(:resolve_security).with("FUND", anything).returns(fund)
    processor.stubs(:resolve_security).with("OTHER", anything).returns(other)
    lot_a = { "id" => "lot-a", "symbol" => "FUND", "shares" => "10", "market_value" => "1000", "cost_basis" => "80" }
    lot_b = { "id" => "lot-b", "symbol" => "FUND", "shares" => "5", "market_value" => "500", "cost_basis" => "80" }
    lot_o = { "id" => "lot-o", "symbol" => "OTHER", "shares" => "5", "market_value" => "500" }

    travel_to 1.day.ago do
      simplefin_account.update!(raw_holdings_payload: [ lot_a, lot_b, lot_o ])
      processor.process
    end
    account.holdings.update_all(updated_at: 1.day.ago)

    simplefin_account.update!(raw_holdings_payload: [ lot_a, lot_b.merge("market_value" => "N/A"), lot_o.merge("shares" => "6", "market_value" => "600") ])
    processor.process

    today = account.holdings.where(account_provider: provider, date: Date.current)
    assert_equal({ fund.id => 15, other.id => 6 }, today.pluck(:security_id, :qty).to_h)
    carried = today.find_by!(security: fund)
    assert_equal 1500, carried.amount
    assert_equal 80, carried.cost_basis
    assert_equal "simplefin_carried_#{provider.id}_#{fund.id}_USD_#{Date.current}", carried.external_id
    assert_equal({ fund.id => 15, other.id => 6 }, account.current_holdings.pluck(:security_id, :qty).to_h)
    assert_equal 15, Holding::PortfolioSnapshot.new(account).to_h[fund.id]
    assert_equal [ carried.id, today.find_by!(security: other).id ].sort,
      Holding::CurrentForInvestmentAccounts.new([ account.id ]).relation.pluck(:id).sort
    assert_equal [ 15, 5 ], account.holdings.where(account_provider: provider, date: Date.yesterday).order(qty: :desc).pluck(:qty)

    # A later payload read in full updates the carried row, and one that no
    # longer reports the position removes it.
    simplefin_account.update!(raw_holdings_payload: [ lot_a.merge("shares" => "12", "market_value" => "1200"), lot_o ])
    processor.process
    assert_equal 12, carried.reload.qty
    assert_equal "simplefin_lot-a_#{Date.current}", carried.external_id

    simplefin_account.update!(raw_holdings_payload: [ lot_o ])
    processor.process
    assert_equal [ other.id ], today.pluck(:security_id)
    assert_equal [ 15, 5 ], account.holdings.where(account_provider: provider, date: Date.yesterday).order(qty: :desc).pluck(:qty)

    # The day has been written in full, so a later run that could not be
    # read in full does not bring the sold position back.
    simplefin_account.update!(raw_holdings_payload: [ lot_o, lot_b.merge("market_value" => "N/A") ])
    processor.process
    assert_equal [ other.id ], today.pluck(:security_id)
  end

  test "a position carried into a new day takes over the day's calculated row" do
    # The materializer may already have written a calculated row for the
    # day. The readers take provider rows, so the carried position has to be
    # that row, as it would be had the payload reported the position.
    account, provider, processor, simplefin_account = same_day_processor
    account.holdings.delete_all
    fund = Security.create!(ticker: "FUND", name: "Split Fund")
    other = Security.create!(ticker: "OTHER", name: "Other Fund")
    processor.stubs(:resolve_security).with("FUND", anything).returns(fund)
    processor.stubs(:resolve_security).with("OTHER", anything).returns(other)
    lot_f = { "id" => "lot-f", "symbol" => "FUND", "shares" => "15", "market_value" => "1500" }
    lot_o = { "id" => "lot-o", "symbol" => "OTHER", "shares" => "5", "market_value" => "500" }

    travel_to 1.day.ago do
      simplefin_account.update!(raw_holdings_payload: [ lot_f, lot_o ])
      processor.process
    end
    calculated = account.holdings.create!(security: fund, date: Date.current, qty: 15, amount: 1515, price: 101, currency: "USD")

    simplefin_account.update!(raw_holdings_payload: [ lot_f.merge("shares" => "N/A"), lot_o ])
    processor.process

    assert_equal provider, calculated.reload.account_provider
    assert_equal 1500, calculated.amount
    assert_equal({ fund.id => 15, other.id => 5 }, account.current_holdings.pluck(:security_id, :qty).to_h)
  end

  test "a position carried into the day's calculated row keeps the basis the user locked on it" do
    # import_holding reconciles the cost basis when it adopts a row, so a
    # basis the user locked stays. The carry adopts the row the same way.
    account, provider, processor, simplefin_account = same_day_processor
    account.holdings.delete_all
    fund = Security.create!(ticker: "FUND", name: "Split Fund")
    other = Security.create!(ticker: "OTHER", name: "Other Fund")
    processor.stubs(:resolve_security).with("FUND", anything).returns(fund)
    processor.stubs(:resolve_security).with("OTHER", anything).returns(other)
    lot_f = { "id" => "lot-f", "symbol" => "FUND", "shares" => "15", "market_value" => "1500", "cost_basis" => "80" }
    lot_o = { "id" => "lot-o", "symbol" => "OTHER", "shares" => "5", "market_value" => "500" }

    travel_to 1.day.ago do
      simplefin_account.update!(raw_holdings_payload: [ lot_f, lot_o ])
      processor.process
    end
    calculated = account.holdings.create!(security: fund, date: Date.current, qty: 15, amount: 1515, price: 101, currency: "USD",
      cost_basis: 42, cost_basis_source: "manual", cost_basis_locked: true)

    simplefin_account.update!(raw_holdings_payload: [ lot_f.merge("shares" => "N/A"), lot_o ])
    processor.process

    calculated.reload
    assert_equal provider, calculated.account_provider
    assert_equal 15, calculated.qty
    assert_equal 42, calculated.cost_basis
    assert_equal "manual", calculated.cost_basis_source
    assert calculated.cost_basis_locked?
  end

  test "a position carried into the day's calculated row locks the row before reconciling its basis" do
    # A basis the user sets on the row between an unlocked read and the save
    # would be reconciled from the stale row and written over.
    account, provider, processor, simplefin_account = same_day_processor
    account.holdings.delete_all
    fund = Security.create!(ticker: "FUND", name: "Split Fund")
    other = Security.create!(ticker: "OTHER", name: "Other Fund")
    processor.stubs(:resolve_security).with("FUND", anything).returns(fund)
    processor.stubs(:resolve_security).with("OTHER", anything).returns(other)
    lot_f = { "id" => "lot-f", "symbol" => "FUND", "shares" => "15", "market_value" => "1500", "cost_basis" => "80" }
    lot_o = { "id" => "lot-o", "symbol" => "OTHER", "shares" => "5", "market_value" => "500" }

    travel_to 1.day.ago do
      simplefin_account.update!(raw_holdings_payload: [ lot_f, lot_o ])
      processor.process
    end
    calculated = account.holdings.create!(security: fund, date: Date.current, qty: 15, amount: 1515, price: 101, currency: "USD")

    simplefin_account.update!(raw_holdings_payload: [ lot_f.merge("shares" => "N/A"), lot_o ])
    queries = []
    callback = ->(_name, _started, _finished, _id, payload) { queries << payload[:sql] }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      processor.process
    end

    locking = queries.grep(/FROM "holdings".*FOR UPDATE/m)
    assert locking.any? { |sql| sql.include?("\"security_id\" = ") && sql.include?("\"date\" = ") }, "the carry read the day's row without locking it"
    assert_equal provider, calculated.reload.account_provider
    assert_equal 80, calculated.cost_basis
  end

  test "a position carried across a split takes the split's share count" do
    # The carried row is dated the snapshot day, and the reverse calculator
    # reads a quantity as true on its row's date. Yesterday's 10 shares
    # carried unchanged past a 2-for-1 split would be read as today's count,
    # and the walk back would undo the split on them and leave 5.
    account, provider, processor, simplefin_account = same_day_processor
    account.holdings.delete_all
    account.entries.where(entryable_type: "Trade").destroy_all
    fund = Security.create!(ticker: "FUND", name: "Split Fund")
    other = Security.create!(ticker: "OTHER", name: "Other Fund")
    processor.stubs(:resolve_security).with("FUND", anything).returns(fund)
    processor.stubs(:resolve_security).with("OTHER", anything).returns(other)
    lot_f = { "id" => "lot-f", "symbol" => "FUND", "shares" => "10", "market_value" => "1000", "cost_basis" => "80" }
    lot_o = { "id" => "lot-o", "symbol" => "OTHER", "shares" => "5", "market_value" => "500" }

    travel_to 1.day.ago do
      simplefin_account.update!(raw_holdings_payload: [ lot_f, lot_o ])
      processor.process
    end
    fund.splits.create!(ex_date: Date.current, numerator: 2, denominator: 1, source: "manual")

    simplefin_account.update!(raw_holdings_payload: [ lot_f.merge("shares" => "N/A"), lot_o ])
    processor.process

    carried = account.holdings.find_by!(account_provider: provider, security: fund, date: Date.current)
    assert_equal 20, carried.qty
    assert_equal 50, carried.price
    assert_equal 1000, carried.amount
    assert_equal 40, carried.cost_basis
    assert_equal 10, account.holdings.find_by!(account_provider: provider, security: fund, date: Date.yesterday).qty

    calculated = Holding::ReverseCalculator.new(account.reload, portfolio_snapshot: Holding::PortfolioSnapshot.new(account), security_ids: [ fund.id ]).calculate
    assert_equal({ Date.current => 20, Date.yesterday => 10 }, calculated.select { |h| h.date >= Date.yesterday }.to_h { |h| [ h.date, h.qty ] })
  end

  test "a record whose quantity is false does not close the provider's positions" do
    # Rails calls false blank, so read as blank the record would be an empty
    # position, and alone in the payload it would close every position.
    account, provider, processor, simplefin_account = same_day_processor
    held = Security.create!(ticker: "HELD", name: "Held Fund")
    processor.stubs(:resolve_security).with("HELD", anything).returns(held)
    holding = { "id" => "lot-h", "symbol" => "HELD", "shares" => "10", "market_value" => "1000" }

    travel_to 1.day.ago do
      simplefin_account.update!(raw_holdings_payload: [ holding ])
      processor.process
    end

    [ false, [], {} ].each do |unreadable|
      simplefin_account.update!(raw_holdings_payload: [ holding.merge("shares" => unreadable).except("market_value") ])
      processor.process

      assert_empty account.holdings.where(account_provider: provider, date: Date.current), "wrote a row for #{unreadable.inspect}"
      assert_equal [ 10 ], account.current_holdings.pluck(:qty)
    end
  end

  test "a record whose symbol or description is not a string removes nothing" do
    # Read with to_s, a symbol of false names a position "false". As an empty
    # position alone in the payload, it would close every position the
    # provider holds.
    account, provider, processor, simplefin_account = same_day_processor
    held = Security.create!(ticker: "HELD", name: "Held Fund")
    processor.stubs(:resolve_security).returns(held)
    simplefin_account.update!(raw_holdings_payload: [ { "id" => "lot-h", "symbol" => "HELD", "shares" => "10", "market_value" => "1000" } ])
    processor.process

    [ { "symbol" => false }, { "symbol" => [ "HELD" ] }, { "description" => false } ].each do |identifier|
      simplefin_account.update!(raw_holdings_payload: [ { "id" => "lot-x", "shares" => "0", "market_value" => "0" }.merge(identifier) ])
      assert_difference "DebugLogEntry.count", 1 do
        processor.process
      end

      assert_equal [ 10 ], account.holdings.where(account_provider: provider, date: Date.current).pluck(:qty), "for #{identifier.inspect}"
      assert_empty AccountProvider.closed_by_payload([ account.id ])
      assert_equal [ held.id ], account.current_holdings.pluck(:security_id)
      assert_equal "malformed_identifier", DebugLogEntry.order(:created_at).last.metadata["not_imported"].first["reason"]
    end
  end

  test "the purge locks the rows it reads before deleting them" do
    # A user locking a cost basis between the read and the delete would
    # otherwise lose the lock with the row.
    account, provider, processor, simplefin_account = same_day_processor
    kept = Security.create!(ticker: "KEPT", name: "Kept Fund")
    gone = Security.create!(ticker: "GONE", name: "Gone Fund")
    processor.stubs(:resolve_security).with("KEPT", anything).returns(kept)
    processor.stubs(:resolve_security).with("GONE", anything).returns(gone)
    kept_lot = { "id" => "lot-k", "symbol" => "KEPT", "shares" => "10", "market_value" => "1000" }
    simplefin_account.update!(raw_holdings_payload: [ kept_lot, { "id" => "lot-g", "symbol" => "GONE", "shares" => "5", "market_value" => "500" } ])
    processor.process

    simplefin_account.update!(raw_holdings_payload: [ kept_lot ])
    queries = []
    callback = ->(_name, _started, _finished, _id, payload) { queries << payload[:sql] }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
      processor.process
    end

    locking = queries.grep(/FROM "holdings".*FOR UPDATE/m)
    assert locking.any? { |sql| sql.include?("\"account_provider_id\" = ") }, "the purge read its rows without locking them"
    assert_equal [ kept.id ], account.holdings.where(account_provider: provider, date: Date.current).pluck(:security_id)
  end

  test "a record reporting neither a quantity nor a value is not an empty position" do
    # Read as zeros, such a record passes for an empty position: on its own it
    # would close every position the provider holds, and next to a position
    # it would drop its security's earlier row for the day.
    account, provider, processor, simplefin_account = same_day_processor
    kept = Security.create!(ticker: "KEPT", name: "Kept Fund")
    other = Security.create!(ticker: "OTHER", name: "Other Fund")
    processor.stubs(:resolve_security).with("KEPT", anything).returns(kept)
    processor.stubs(:resolve_security).with("OTHER", anything).returns(other)
    full = [
      { "id" => "lot-k", "symbol" => "KEPT", "shares" => "10", "market_value" => "1000" },
      { "id" => "lot-o", "symbol" => "OTHER", "shares" => "5", "market_value" => "500" }
    ]
    bare = { "id" => "lot-o", "symbol" => "OTHER" }

    [ [ bare ], [ full.first, bare ] ].each do |payload|
      simplefin_account.update!(raw_holdings_payload: full)
      processor.process

      simplefin_account.update!(raw_holdings_payload: payload)
      assert_difference "DebugLogEntry.count", 1 do
        processor.process
      end

      rows = account.holdings.where(account_provider: provider, date: Date.current)
      assert_equal({ kept.id => 10, other.id => 5 }, rows.pluck(:security_id, :qty).to_h, "for #{payload.inspect}")
      assert_equal [ kept.id, other.id ].sort, account.current_holdings.pluck(:security_id).sort
      skipped = DebugLogEntry.order(:created_at).last.metadata["not_imported"]
      assert_equal [ { "reason" => "missing_measurements", "id" => "lot-o", "symbol" => "OTHER" } ], skipped
    end
  end

  {
    "an explicit []" => [],
    "a payload of empty positions" => [ { "id" => "lot-h", "symbol" => "HELD", "shares" => "0", "market_value" => "0.00" } ]
  }.each do |label, payload|
    test "#{label} closes a position whose slot a row without a provider holds" do
      # A calculated or manual row for the day keeps close_positions from
      # writing the zero row, and is left as it is. The provider's latest
      # rows are then yesterday's 10 shares, so the readers take the payload
      # to see the provider closed.
      account, provider, processor, simplefin_account = same_day_processor
      account.holdings.delete_all
      held = Security.create!(ticker: "HELD", name: "Held Fund")
      processor.stubs(:resolve_security).with("HELD", anything).returns(held)
      holding = { "id" => "lot-h", "symbol" => "HELD", "shares" => "10", "market_value" => "1000" }

      travel_to 1.day.ago do
        simplefin_account.update!(raw_holdings_payload: [ holding ])
        processor.process
      end
      unowned = account.holdings.create!(security: held, date: Date.current, qty: 10, amount: 1010, price: 101, currency: "USD")
      unowned_values = unowned.attributes

      simplefin_account.update!(raw_holdings_payload: payload)
      processor.process

      assert_equal unowned_values, unowned.reload.attributes
      assert_empty account.holdings.where(account_provider: provider, date: Date.current)
      assert_equal [ provider.id ], AccountProvider.closed_by_payload([ account.id ])
      assert_empty account.current_holdings
      assert_empty Holding::CurrentForInvestmentAccounts.new([ account.id ]).relation
      assert_equal 0, Holding::PortfolioSnapshot.new(account).to_h[held.id]
      assert_equal 10, account.holdings.find_by!(account_provider: provider, date: Date.yesterday).qty

      # The reverse walk starts the position at zero and overwrites the row.
      Holding::Materializer.new(account, strategy: :reverse).materialize_holdings
      assert_equal [ 0 ], account.holdings.where(security: held, date: Date.current).pluck(:amount)
      assert_equal 0, Balance::SyncCache.new(account).get_holdings_value(Date.current)
    end
  end

  test "a closure without its zero row outlasts a payload that could not be read" do
    # With a calculated row in the zero row's slot, nothing among the rows
    # shows the closure. A later payload the processor cannot read saves
    # nothing, and must not bring yesterday's position back into view.
    account, provider, processor, simplefin_account = same_day_processor
    account.holdings.delete_all
    held = Security.create!(ticker: "HELD", name: "Held Fund")
    processor.stubs(:resolve_security).with("HELD", anything).returns(held)
    holding = { "id" => "lot-h", "symbol" => "HELD", "shares" => "10", "market_value" => "1000" }

    travel_to 1.day.ago do
      simplefin_account.update!(raw_holdings_payload: [ holding ])
      processor.process
    end
    account.holdings.create!(security: held, date: Date.current, qty: 10, amount: 1010, price: 101, currency: "USD")
    simplefin_account.update!(raw_holdings_payload: [ holding.merge("shares" => "0", "market_value" => "0") ])
    processor.process

    simplefin_account.update!(raw_holdings_payload: [ holding.merge("shares" => "N/A") ])
    processor.process

    assert_equal [ provider.id ], AccountProvider.closed_by_payload([ account.id ])
    assert_empty account.current_holdings
    assert_equal 0, Holding::PortfolioSnapshot.new(account).to_h.fetch(held.id, 0)

    # A payload whose position is read and saved supersedes the closure.
    simplefin_account.update!(raw_holdings_payload: [ holding.merge("shares" => "5", "market_value" => "500") ])
    processor.process

    assert_empty AccountProvider.closed_by_payload([ account.id ])
    assert_equal [ 5 ], account.current_holdings.pluck(:qty)
  end

  test "a position closed without its zero row is not carried into a later incomplete run" do
    # The provider's latest rows are still the closed position's, so carrying
    # them forward would reopen it beside the position the run saved.
    account, _provider, processor, simplefin_account = same_day_processor
    account.holdings.delete_all
    held = Security.create!(ticker: "HELD", name: "Held Fund")
    other = Security.create!(ticker: "OTHER", name: "Other Fund")
    processor.stubs(:resolve_security).with("HELD", anything).returns(held)
    processor.stubs(:resolve_security).with("OTHER", anything).returns(other)
    holding = { "id" => "lot-h", "symbol" => "HELD", "shares" => "10", "market_value" => "1000" }

    travel_to 2.days.ago do
      simplefin_account.update!(raw_holdings_payload: [ holding ])
      processor.process
    end
    travel_to 1.day.ago do
      account.holdings.create!(security: held, date: Date.current, qty: 10, amount: 1010, price: 101, currency: "USD")
      simplefin_account.update!(raw_holdings_payload: [ holding.merge("shares" => "0", "market_value" => "0") ])
      processor.process
    end

    simplefin_account.update!(raw_holdings_payload: [
      holding.merge("shares" => "N/A"),
      { "id" => "lot-o", "symbol" => "OTHER", "shares" => "5", "market_value" => "500" }
    ])
    processor.process

    assert_equal [ other.id ], account.current_holdings.pluck(:security_id)
  end

  test "only a payload of readable empty positions closes the provider" do
    # The readers take the payload as process_holdings reads it: a record it
    # could not read, or one that reports nothing, is not an empty position.
    _account, _provider, _processor, simplefin_account = same_day_processor
    empty = { "id" => "lot-h", "symbol" => "HELD", "shares" => "0", "market_value" => "0" }
    reader = SimplefinAccount::Investments::HoldingsProcessor.new(simplefin_account)

    {
      [] => true,
      [ empty ] => true,
      [ empty.merge("shares" => 0, "market_value" => BigDecimal("0")) ] => true,
      [ empty.except("market_value") ] => true,
      [ empty.except("shares") ] => true,
      [ empty.merge("market_value" => "-100") ] => true,
      [ empty.except("symbol").merge("description" => "Held Fund") ] => true,
      nil => false,
      [ empty, empty.merge("id" => "lot-k", "shares" => "10") ] => false,
      [ empty.except("shares", "market_value") ] => false,
      [ empty.except("shares").merge("market_value" => "-100") ] => false,
      [ empty.merge("shares" => "N/A") ] => false,
      [ empty.merge("shares" => false) ] => false,
      [ empty.except("id") ] => false,
      [ empty.except("symbol") ] => false,
      [ empty.merge("symbol" => false) ] => false,
      [ empty.merge("symbol" => [ "HELD" ]) ] => false,
      [ empty.except("symbol").merge("description" => false) ] => false,
      [ "lot-h" ] => false
    }.each do |payload, closed|
      simplefin_account.update!(raw_holdings_payload: payload)
      assert_equal closed, reader.payload_closes_positions?, "for #{payload.inspect}"
    end
  end

  test "a record reporting only a negative value is not an empty position" do
    # A negative market value is discarded, so with no quantity the record
    # reports nothing. Read as zeros it would pass for an empty position: on
    # its own it would close every position the provider holds.
    account, provider, processor, simplefin_account = same_day_processor
    account.holdings.delete_all
    kept = Security.create!(ticker: "KEPT", name: "Kept Fund")
    held = Security.create!(ticker: "HELD", name: "Held Fund")
    processor.stubs(:resolve_security).with("KEPT", anything).returns(kept)
    processor.stubs(:resolve_security).with("HELD", anything).returns(held)
    kept_lot = { "id" => "lot-k", "symbol" => "KEPT", "shares" => "10", "market_value" => "1000" }
    held_lot = { "id" => "lot-h", "symbol" => "HELD", "shares" => "5", "market_value" => "500" }
    negative = { "id" => "lot-h", "symbol" => "HELD", "market_value" => "-100" }

    [ [ negative ], [ kept_lot, negative ] ].each do |payload|
      simplefin_account.update!(raw_holdings_payload: [ kept_lot, held_lot ])
      processor.process

      simplefin_account.update!(raw_holdings_payload: payload)
      assert_difference "DebugLogEntry.count", 1 do
        processor.process
      end

      rows = account.holdings.where(account_provider: provider, date: Date.current)
      assert_equal({ kept.id => 10, held.id => 5 }, rows.pluck(:security_id, :qty).to_h, "for #{payload.inspect}")
      assert_equal [ held.id, kept.id ].sort, account.current_holdings.pluck(:security_id).sort
      skipped = DebugLogEntry.order(:created_at).last.metadata["not_imported"]
      assert_equal [ { "reason" => "negative_market_value", "id" => "lot-h", "symbol" => "HELD" } ], skipped
    end
  end

  test "a row no longer reported keeps the user's corrections" do
    # The adapter restores a locked cost basis or a remapped security from the
    # latest earlier row, so deleting the row would take the correction with
    # it. The row is closed instead, and reused when the security is reported
    # again.
    account, provider, processor, simplefin_account = same_day_processor
    kept = Security.create!(ticker: "KEPT", name: "Kept Fund")
    corrected = Security.create!(ticker: "CORR", name: "Corrected Fund")
    chosen = Security.create!(ticker: "CHOSEN", name: "Chosen Fund")
    processor.stubs(:resolve_security).with("KEPT", anything).returns(kept)
    processor.stubs(:resolve_security).with("CORR", anything).returns(corrected)
    kept_lot = { "id" => "lot-k", "symbol" => "KEPT", "shares" => "10", "market_value" => "1000" }
    corrected_lot = { "id" => "lot-c", "symbol" => "CORR", "shares" => "5", "market_value" => "500", "cost_basis" => "80" }

    {
      basis: ->(row) { row.update!(cost_basis: 42, cost_basis_source: "manual", cost_basis_locked: true) },
      remap: ->(row) { row.update!(security: chosen, provider_security: corrected, security_locked: true) }
    }.each do |label, correct|
      account.holdings.delete_all
      simplefin_account.update!(raw_holdings_payload: [ kept_lot, corrected_lot ])
      processor.process
      row = account.holdings.find_by!(account_provider: provider, external_id: "simplefin_lot-c_#{Date.current}")
      correct.call(row)

      simplefin_account.update!(raw_holdings_payload: [ kept_lot ])
      processor.process

      assert Holding.exists?(row.id), "deleted the corrected row for #{label}"
      assert_equal 0, row.reload.qty
      assert_equal [ kept.id ], account.current_holdings.pluck(:security_id)

      simplefin_account.update!(raw_holdings_payload: [ kept_lot, corrected_lot ])
      processor.process
      assert_equal 5, row.reload.qty

      travel_to 1.day.from_now do
        simplefin_account.update!(raw_holdings_payload: [ kept_lot, corrected_lot ])
        processor.process
      end
      tomorrow = account.holdings.find_by!(account_provider: provider, external_id: "simplefin_lot-c_#{Date.tomorrow}")

      [ row.reload, tomorrow ].each do |carrying|
        case label
        when :basis
          assert_equal 42, carrying.cost_basis
          assert carrying.cost_basis_locked?
        when :remap
          assert_equal chosen, carrying.security
          assert carrying.security_locked?
        end
      end
    end
  end

  test "a payload whose every position is empty leaves another provider's positions visible" do
    # The zero rows are dated today, and the raw payload is not [], so without
    # the closed-provider rule today would be the latest snapshot date and
    # the other provider's positions of yesterday would drop out.
    account, provider, processor, simplefin_account = same_day_processor
    account.holdings.delete_all
    held = Security.create!(ticker: "HELD", name: "Held Fund")
    processor.stubs(:resolve_security).with("HELD", anything).returns(held)
    holding = { "id" => "lot-h", "symbol" => "HELD", "shares" => "10", "market_value" => "1000" }
    other_item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    other_link = AccountProvider.create!(account: account, provider: other_item.coinstats_accounts.create!(name: "Wallet", currency: "USD"))
    other = account.holdings.create!(account_provider: other_link, security: securities(:aapl), date: Date.yesterday,
      qty: 2, amount: 200, price: 100, currency: "USD")

    travel_to 1.day.ago do
      simplefin_account.update!(raw_holdings_payload: [ holding ])
      processor.process
    end
    other.update_columns(updated_at: 1.day.ago)
    simplefin_account.update!(raw_holdings_payload: [ holding.merge("shares" => "0", "market_value" => "0") ])
    processor.process

    assert_equal [ 0 ], account.holdings.where(account_provider: provider, date: Date.current).pluck(:qty)
    assert_equal [ other.id ], account.current_holdings.pluck(:id)
    # The dashboard takes the latest import day, and the reverse calculator
    # starts from the snapshot; both leave the closed provider out as well.
    assert_equal [ other.id ], Holding::CurrentForInvestmentAccounts.new([ account.id ]).relation.pluck(:id)
    snapshot = Holding::PortfolioSnapshot.new(account).to_h
    assert_equal 2, snapshot[securities(:aapl).id]
    assert_equal 0, snapshot.fetch(held.id, 0)
  end

  test "an incomplete payload is recorded in the debug log" do
    account, provider, processor, simplefin_account = same_day_processor
    kept = Security.create!(ticker: "KEPT", name: "Kept Fund")
    processor.stubs(:resolve_security).with("KEPT", anything).returns(kept)
    processor.stubs(:resolve_security).with("OTHER", anything).returns(nil)

    simplefin_account.update!(raw_holdings_payload: [
      { "id" => "lot-k", "symbol" => "KEPT", "shares" => "10", "market_value" => "1000" },
      { "id" => "lot-o", "symbol" => "OTHER", "shares" => "5", "market_value" => "500" }
    ])

    assert_difference "DebugLogEntry.count", 1 do
      processor.process
    end

    entry = DebugLogEntry.order(:created_at).last
    assert_equal "simplefin", entry.provider_key
    assert_equal "warn", entry.level
    assert_equal account, entry.account
    assert_equal provider, entry.account_provider
    assert_equal account.family, entry.family
    assert_equal 1, entry.metadata["not_imported_count"]
    assert_equal "unresolved_security", entry.metadata["not_imported"].first["reason"]
  end

  test "a run applies the stored payload, not an older one it was handed" do
    # The holdings apply job and the sync's own processing can run for the
    # same account at once. A run still holding an older payload must
    # neither delete rows the newer payload saved nor bring back or overwrite
    # rows from its own older payload: the row lock reloads the stored one.
    account, provider, processor, simplefin_account = same_day_processor
    kept = Security.create!(ticker: "KEPT", name: "Kept Fund")
    added = Security.create!(ticker: "ADDED", name: "Added Fund")
    gone = Security.create!(ticker: "GONE", name: "Gone Fund")
    processor.stubs(:resolve_security).with("KEPT", anything).returns(kept)
    processor.stubs(:resolve_security).with("ADDED", anything).returns(added)
    processor.stubs(:resolve_security).with("GONE", anything).returns(gone)

    simplefin_account.update!(raw_holdings_payload: [
      { "id" => "lot-k", "symbol" => "KEPT", "shares" => "10", "market_value" => "1000" },
      { "id" => "lot-a", "symbol" => "ADDED", "shares" => "5", "market_value" => "500" }
    ])
    processor.process

    # This run read the row before a newer sync stored and applied the
    # payload above, so its copy holds an older payload: KEPT at another
    # quantity, GONE, and no ADDED.
    simplefin_account.raw_holdings_payload = [
      { "id" => "lot-k", "symbol" => "KEPT", "shares" => "7", "market_value" => "700" },
      { "id" => "lot-g", "symbol" => "GONE", "shares" => "3", "market_value" => "300" }
    ]
    simplefin_account.clear_attribute_changes([ :raw_holdings_payload ])
    processor.process

    today = account.holdings.where(date: Date.current, account_provider: provider)
    assert_equal [ added.id, kept.id ].sort, today.pluck(:security_id).sort
    assert_equal 10, today.find_by(security: kept).qty

    # Once that payload is stored, the run applies it in full.
    simplefin_account.update!(raw_holdings_payload: [
      { "id" => "lot-k", "symbol" => "KEPT", "shares" => "7", "market_value" => "700" },
      { "id" => "lot-g", "symbol" => "GONE", "shares" => "3", "market_value" => "300" }
    ])
    processor.process

    assert_equal [ gone.id, kept.id ].sort, today.pluck(:security_id).sort
    assert_equal 7, today.find_by(security: kept).qty
  end

  test "a position the adapter leaves to another provider's row removes nothing" do
    # A remapped row sits on the user's chosen security and keeps the reported
    # one as provider_security. When another provider has a row for the
    # reported security on the same day, import_holding returns that row and
    # writes nothing, so the SimpleFIN row was not saved and must stay.
    account, provider, processor, simplefin_account = same_day_processor
    reported = Security.create!(ticker: "REPORTED", name: "Reported Fund")
    chosen = Security.create!(ticker: "CHOSEN", name: "Chosen Fund")
    processor.stubs(:resolve_security).with("REPORTED", anything).returns(reported)
    other_provider = AccountProvider.create!(account: account, provider: plaid_accounts(:one))

    own = account.holdings.create!(security: chosen, provider_security: reported, security_locked: true,
      account_provider: provider, date: Date.current, qty: 10, amount: 1000, price: 100, currency: "USD",
      external_id: "simplefin_lot-r_#{Date.current}")
    other = account.holdings.create!(security: reported, account_provider: other_provider,
      date: Date.current, qty: 4, amount: 400, price: 100, currency: "USD")
    other_values = other.attributes

    simplefin_account.update!(raw_holdings_payload: [
      { "id" => "lot-r", "symbol" => "REPORTED", "shares" => "10", "market_value" => "1000" }
    ])
    processor.process

    assert Holding.exists?(own.id), "purged the position's own row"
    assert_equal other_values, other.reload.attributes
    entry = DebugLogEntry.where(category: "provider_sync_warning").order(:created_at).last
    assert_equal "other_provider_row", entry.metadata["not_imported"].first["reason"]
  end

  { true => "after an earlier sync today", false => "with only an earlier day's rows" }.each do |synced_earlier_today, label|
    test "a payload whose every position is empty closes the provider's positions #{label}" do
      # Purging the day's rows alone leaves the provider no row for the day,
      # so the current holdings and the balance history fall back to an
      # earlier day's positions. Like an explicit [], the payload closes them.
      account, provider, processor, simplefin_account = same_day_processor
      held = Security.create!(ticker: "HELD", name: "Held Fund")
      processor.stubs(:resolve_security).with("HELD", anything).returns(held)
      holding = { "id" => "lot-h", "symbol" => "HELD", "shares" => "10", "market_value" => "1000" }

      travel_to 1.day.ago do
        simplefin_account.update!(raw_holdings_payload: [ holding ])
        processor.process
      end
      if synced_earlier_today
        simplefin_account.update!(raw_holdings_payload: [ holding ])
        processor.process
      end

      simplefin_account.update!(raw_holdings_payload: [ holding.merge("shares" => "0", "market_value" => "0") ])
      processor.process

      assert_empty account.current_holdings
      assert_equal 0, Holding::PortfolioSnapshot.new(account).to_h[held.id]
      assert_equal [ 0 ], account.holdings.where(account_provider: provider, date: Date.current).pluck(:qty)
      assert_equal [ 10 ], account.holdings.where(account_provider: provider, date: Date.yesterday).pluck(:qty)

      # A later payload that reports the position again reopens the day's row.
      simplefin_account.update!(raw_holdings_payload: [ holding ])
      processor.process

      assert_equal [ 10 ], account.holdings.where(account_provider: provider, date: Date.current).pluck(:qty)
      assert_equal [ held.id ], account.current_holdings.pluck(:security_id)
    end
  end

  test "a payload whose every position is empty closes positions on the day it was read" do
    # A run that crosses midnight would otherwise write the zero rows for the
    # next day and leave the imported day's positions open.
    account, provider, processor, simplefin_account = same_day_processor
    held = Security.create!(ticker: "HELD", name: "Held Fund")
    processor.stubs(:resolve_security).with("HELD", anything).returns(held)
    holding = { "id" => "lot-h", "symbol" => "HELD", "shares" => "10", "market_value" => "1000" }

    simplefin_account.update!(raw_holdings_payload: [ holding ])
    processor.process

    day = Date.current
    simplefin_account.update!(raw_holdings_payload: [ holding.merge("shares" => "0", "market_value" => "0") ])
    Date.stubs(:current).returns(day).then.returns(day + 1)
    processor.process
    Date.unstub(:current)

    assert_equal [ 0 ], account.holdings.where(account_provider: provider, date: day).pluck(:qty)
    assert_empty account.holdings.where(account_provider: provider, date: day + 1)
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

    # With a market value there is no price to fall back to, so an unreadable
    # price does not make the record malformed.
    position = process_single_holding(
      "id" => "lot-worthless", "symbol" => "AAPL", "shares" => "1.00",
      "market_value" => "0.00", "cost_basis" => "100.00", "purchase_price" => "unknown"
    )

    assert_equal 0, position[:amount].to_d
    assert_equal 0, position[:price].to_d
  end

  test "a missing or negative market_value still falls back to purchase_price" do
    # A market value that is present but unreadable is neither: the record is
    # not read, see "a position with a lot that was not read keeps its last holding".
    [ nil, "", "-100.00" ].each do |raw|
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

    def same_day_processor
      account = accounts(:investment)
      item = SimplefinItem.create!(family: account.family, name: "SimpleFIN", access_url: "https://example.com/access")
      simplefin_account = SimplefinAccount.create!(
        simplefin_item: item, name: "Brokerage", account_id: "sf_same_day",
        currency: "USD", account_type: "investment", current_balance: 0
      )
      provider = AccountProvider.create!(account: account, provider: simplefin_account)

      processor = SimplefinAccount::Investments::HoldingsProcessor.new(simplefin_account)
      processor.stubs(:account).returns(account)
      processor.stubs(:institution_reports_total_basis?).returns(false)

      [ account, provider, processor, simplefin_account ]
    end
end
