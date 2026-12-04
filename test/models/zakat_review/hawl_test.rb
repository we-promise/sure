require "test_helper"

class ZakatReview::HawlTest < ActiveSupport::TestCase
  OPEN = Date.new(2023, 1, 1)
  OLD = OPEN + 1
  REVIEW = Date.new(2024, 2, 1)

  test "reconstructs independent salary and gift lots and passes only mature savings to the calculator" do
    result = analyze(events: savings, wallets: { checking: account(15_000) })
    row = result.rows.fetch(:checking)
    assert_equal [ 15_000, 12_000, 3_000, 0 ], row.values_at(:owned, :mature, :pending, :unknown)
    assert_equal [ OLD, REVIEW - 20, REVIEW - 5 ], row[:lots].map(&:acquired_on)
    assert_equal 300, due(row)
    assert_empty result.issues
  end

  test "uses the civil lunar anniversary and requires confirmation on its boundary" do
    # 1 Muharram 1445 and 1446 in the civil Hijri calendar.
    start = Date.new(2023, 7, 19)
    anniversary = Date.new(2024, 7, 8)
    assert_equal anniversary, ZakatReview::HawlCalendar.anniversary(start)
    deposit = entry(1, :checking, start, -12_000)
    before = analyze(events: [ deposit ], wallets: { checking: account(12_000, date: anniversary - 1) }, date: anniversary - 1)
    assert_equal 12_000, before.rows[:checking][:pending]
    boundary = analyze(events: [ deposit ], wallets: { checking: account(12_000, date: anniversary) }, date: anniversary,
      controls: { "calendar_confirmed" => "0" })
    assert_equal 12_000, boundary.rows[:checking][:unknown]
    exact = analyze(events: [ deposit ], wallets: { checking: account(12_000, date: anniversary) }, date: anniversary)
    assert_equal 12_000, exact.rows[:checking][:mature]
    assert_equal Date.new(2024, 7, 6), ZakatReview::HawlCalendar.anniversary(Date.new(2023, 7, 18))
  end

  test "starts with combined Nisab and restarts after a verified dip" do
    reached = OLD + 50
    events = [ entry(1, :checking, OLD, -5_000), entry(2, :saving, reached, -5_000) ]
    wallets = { checking: account(5_000), saving: account(5_000) }
    report = analyze(events: events, wallets: wallets)
    assert_equal reached, report.verified_since
    assert_equal reached, report.rows[:checking][:lots].first.start_on
    assert_equal 5_000, report.rows[:checking][:pending]

    restart = REVIEW - 40
    events += [ entry(3, :saving, restart - 3, 2_000), entry(4, :saving, restart, -2_000) ]
    report = analyze(events: events, wallets: wallets)
    assert_equal restart, report.verified_since
    assert_equal 5_000, report.rows[:checking][:pending]
    assert_empty report.issues
  end

  test "uses explicit spending sources and flags materially different oldest-first deductions" do
    spend = entry(4, :checking, REVIEW, 1_000)
    wallets = { checking: account(14_000) }
    inferred = analyze(events: savings + [ spend ], wallets: wallets, controls: { "fifo_confirmed" => "0" })
    assert_equal 11_000, inferred.rows[:checking][:mature]
    assert_includes inferred.issues, :fifo
    assert_equal 275, due(inferred.rows[:checking])

    confirmed = analyze(events: savings + [ spend ], wallets: wallets,
      controls: { "accounts" => { checking: { "spending_sources" => "#{spend.id}, #{savings.last.id}, 1000" } } })
    assert_equal 12_000, confirmed.rows[:checking][:mature]
    assert_equal 2_000, confirmed.rows[:checking][:pending]
    refute confirmed.fifo_used
  end

  test "spans multiple lots and handles depletion, overdrafts and replenishment" do
    events = savings + [ entry(4, :checking, REVIEW - 4, 13_000), entry(5, :checking, REVIEW - 3, 1_500) ]
    partial = analyze(events: events, wallets: { checking: account(500) })
    assert_equal [ 500, 0, 500 ], partial.rows[:checking].values_at(:owned, :mature, :pending)
    assert_equal :below, partial.nisab_status
    events << entry(6, :checking, REVIEW - 2, 1_000)
    negative = analyze(events: events, wallets: { checking: account(-500) })
    assert_empty negative.rows[:checking][:lots]
    assert_empty negative.issues
    events << entry(7, :checking, REVIEW - 1, -1_000)
    replenished = analyze(events: events, wallets: { checking: account(500) })
    assert_equal 500, replenished.rows[:checking][:lots].first.remaining
    assert_equal REVIEW - 1, replenished.rows[:checking][:lots].first.acquired_on
  end

  test "keeps Hawl through multiple partial transfers and deducts separately posted fees" do
    debit = entry(4, :checking, REVIEW - 4, 4_000, kind: :transfer)
    credit = entry(5, :saving, REVIEW - 3, -4_000, kind: :transfer)
    moved_again = entry(6, :saving, REVIEW - 2, 500, kind: :transfer)
    received_again = entry(7, :checking, REVIEW - 2, -500, kind: :transfer)
    pairs = [ pair(debit, credit), pair(moved_again, received_again) ]
    events = savings + [ debit, credit, moved_again, received_again ]
    report = analyze(events: events, pairs: pairs, wallets: { checking: account(11_500), saving: account(3_500) })
    assert_equal 8_500, report.rows[:checking][:mature]
    assert_equal 3_500, report.rows[:saving][:mature]
    assert_equal OLD, report.rows[:saving][:lots].first.acquired_on
    assert report.rows[:saving][:lots].first.transferred
    assert_equal OLD, report.verified_since
    assert_empty report.issues

    fee = entry(8, :checking, REVIEW, 1_000)
    report = analyze(events: events + [ fee ], pairs: pairs, wallets: { checking: account(10_500), saving: account(3_500) })
    assert_equal 275, report.rows.values.sum { |row| due(row) }
  end

  test "counts debit-first and credit-first legs once across the assessment date" do
    [ true, false ].each do |debit_first|
      debit = entry(2, :checking, debit_first ? REVIEW : REVIEW + 1, 4_000, kind: :transfer)
      credit = entry(3, :saving, debit_first ? REVIEW + 1 : REVIEW, -4_000, kind: :transfer)
      report = analyze(events: [ savings.first, debit, credit ], pairs: [ pair(debit, credit) ],
        wallets: { checking: account(debit_first ? 8_000 : 12_000), saving: account(debit_first ? 0 : 4_000) })
      assert_equal 12_000, report.rows.values.sum { |row| row[:mature] }
      assert_equal OLD, report.verified_since
      assert_empty report.issues
      assert_equal debit_first, report.rows[:checking][:lots].any?(&:in_transit)
    end
  end

  test "requires review for unconfirmed or external transfers, including ownership changes" do
    debit = entry(2, :checking, REVIEW, 4_000, kind: :transfer)
    credit = entry(3, :saving, REVIEW, -4_000, kind: :transfer)
    wallets = { checking: account(8_000), saving: account(4_000) }
    report = analyze(events: [ savings.first, debit, credit ], pairs: [ pair(debit, credit, "pending") ], wallets: wallets)
    assert_includes report.issues, :transfer
    assert_equal 4_000, report.rows[:saving][:unknown]
    external = analyze(events: [ credit ], pairs: [ pair(debit, credit) ], wallets: { saving: account(4_000) })
    assert_includes external.issues, :transfer
    wallets[:saving].share = BigDecimal("0.5")
    shared = analyze(events: [ savings.first, debit, credit ], pairs: [ pair(debit, credit) ], wallets: wallets)
    assert_includes shared.issues, :transfer
    assert_equal 2_000, shared.rows[:saving][:owned]
  end

  test "preserves lots in a cross-currency transfer only with matching posted values and dated FX" do
    debit = entry(2, :checking, REVIEW, 4_000, kind: :transfer)
    credit = entry(3, :saving, REVIEW, -2_000, kind: :transfer, currency: "EUR")
    wallets = { checking: account(8_000), saving: account(2_000, currency: "EUR") }
    events = [ savings.first, debit, credit ]
    rates = { [ "USD", "EUR", REVIEW ] => BigDecimal("0.5"), [ "EUR", "USD", REVIEW ] => 2 }
    report = analyze(events: events, pairs: [ pair(debit, credit) ], wallets: wallets, extra_rates: rates)
    assert_equal 2_000, report.rows[:saving][:mature]
    assert_equal 12_000, report.rows.values.sum { |row| row[:mature] * row[:rate] }
    assert_empty report.issues
    missing = analyze(events: events, pairs: [ pair(debit, credit) ], wallets: wallets)
    assert_includes missing.issues, :transfer
    assert_includes missing.issues, :exchange

    debit.date = REVIEW + 1
    wallets[:checking] = account(12_000)
    rates[[ "USD", "EUR", REVIEW + 1 ]] = BigDecimal("0.5")
    early_credit = analyze(events: events, pairs: [ pair(debit, credit) ], wallets: wallets, extra_rates: rates)
    assert_equal(-2_000, early_credit.rows[:saving][:transfer])
    assert_equal 12_000, early_credit.rows[:checking][:mature]
    assert_empty early_credit.issues
  end

  test "splits confirmed opening dates, retaining unknown portions and validating the allocation" do
    wallet = account(15_000, opening: 15_000, opening_date: Date.new(2023, 3, 1))
    answers = { "accounts" => { checking: { "opening_lots" => "2022-10-01, 10000\n2023-02-10, 3000" } } }
    report = analyze(events: [], wallets: { checking: wallet }, controls: answers)
    assert_equal 2_000, report.rows[:checking][:lots].find { |lot| lot.acquired_on.nil? }.remaining
    assert_equal [ Date.new(2022, 10, 1), Date.new(2023, 2, 10), nil ], report.rows[:checking][:lots].map(&:acquired_on)
    assert_includes report.issues, :hawl_unknown
    raised = { "accounts" => { checking: { "opening_lots" => "2022-10-01, 15001" } } }
    assert_raises(ZakatReview::HawlEvidence::Invalid) { analyze(events: [], wallets: { checking: wallet }, controls: raised) }

    dated = { "accounts" => { checking: { "opening_lots" => "2022-10-01, 10000\n2022-12-01, 5000" } } }
    wallet.opening_on = OPEN
    confirmed = analyze(events: [], wallets: { checking: wallet }, controls: dated)
    assert_equal 15_000, confirmed.rows[:checking][:mature]
    assert_empty confirmed.issues
  end

  test "flags a refund until its acquisition date is supplied and refuses inconsistent balances" do
    refund = entry(4, :checking, REVIEW, -100, kind: :refund)
    events = savings + [ refund ]
    wallets = { checking: account(15_100) }
    unknown = analyze(events: events, wallets: wallets)
    assert_equal 100, unknown.rows[:checking][:unknown]
    controls = { "accounts" => { checking: { "acquisition_dates" => "#{refund.id}, #{OLD}" } } }
    explained = analyze(events: events, wallets: wallets, controls: controls)
    assert_equal 12_100, explained.rows[:checking][:mature]
    inconsistent = analyze(events: events, wallets: { checking: account(15_200) }, controls: controls)
    assert_includes inconsistent.issues, :reconciliation
    assert_equal 100, inconsistent.rows[:checking][:unknown]
  end

  test "unverified historical prices do not use the assessment quote and history changes affect the revision" do
    events = savings
    wallets = { checking: account(15_000) }
    unknown = analyze(events: events, wallets: wallets, historical: false)
    assert_equal :above, unknown.nisab_status
    assert_equal REVIEW, unknown.verified_since
    assert_equal 12_000, unknown.rows[:checking][:unknown]
    assert_includes unknown.issues, :hawl_unknown
    original = analyze(events: events, wallets: wallets)
    assert_equal original.revision, analyze(events: events, wallets: wallets).revision
    added = entry(4, :checking, OLD + 1, -500)
    spent = entry(5, :checking, OLD + 2, 500)
    backdated = analyze(events: events + [ added, spent ], wallets: wallets)
    assert_not_equal original.revision, backdated.revision
    assert_not_equal original.revision, analyze(events: events.drop(1), wallets: wallets).revision
  end

  test "keeps historical estimates stable after unrelated later postings" do
    wallets = { checking: account(15_000), saving: account(0) }
    original = analyze(events: savings, wallets: wallets)
    later = entry(4, :checking, REVIEW + 1, -1_000)
    debit = entry(5, :checking, REVIEW + 2, 100, kind: :transfer)
    credit = entry(6, :saving, REVIEW + 3, -100, kind: :transfer)
    updated = analyze(events: savings + [ later, debit, credit ], wallets: wallets, pairs: [ pair(debit, credit) ])
    assert_equal original.revision, updated.revision
  end

  private
    def account(closing, date: REVIEW, currency: "USD", opening: 0, opening_date: OPEN)
      ZakatReview::Hawl::Account.new(currency: currency, share: BigDecimal("1"), balances: { date => closing.to_d },
        opening_on: opening_date, opening_amount: opening.to_d, linked: false)
    end

    def entry(number, account, date, amount, kind: :cash, currency: "USD")
      id = format("00000000-0000-0000-0000-%012d", number)
      ZakatReview::Hawl::Event.new(id: id, account_id: account, date: date, amount: amount.to_d,
        kind: kind, name: "Entry #{number}", transaction_id: id, currency: currency)
    end

    def savings
      [ entry(1, :checking, OLD, -12_000), entry(2, :checking, REVIEW - 20, -2_000), entry(3, :checking, REVIEW - 5, -1_000) ]
    end

    def pair(debit, credit, status = "confirmed")
      [ status, credit.transaction_id, debit.transaction_id ]
    end

    def analyze(events:, wallets:, date: REVIEW, historical: true, controls: {}, extra_rates: {}, pairs: [])
      defaults = { "calendar_confirmed" => "1", "fifo_confirmed" => "1", "cash_pool_complete" => "1" }
      rates = historical ? (OPEN...date).to_h { |day| [ [ "XAU", "USD", day ], BigDecimal("3110.34768") ] } : {}
      ZakatReview::Hawl.new(date: date, currency: "USD", accounts: wallets, events: events.sort_by(&:date),
        pairs: pairs, rates: rates.merge(extra_rates),
        evidence: ZakatReview::HawlEvidence.new(defaults.merge(controls), date), gold_price: 100.to_d, other_value: 0.to_d)
    end

    def due(row)
      values = ZakatReview::Calculation::SECTIONS.index_with { [ 0, 0 ] }
      values["cash"] = row.values_at(:owned, :mature)
      ZakatReview::Calculation.new(values: values, gold_price: 0.to_d, silver_weight: 0.to_d).total
    end
end
