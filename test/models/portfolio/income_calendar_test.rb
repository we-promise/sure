require "test_helper"

# The next payment inferred from a security's payment dates, and every case in
# which nothing may be inferred.
class Portfolio::IncomeCalendarTest < ActiveSupport::TestCase
  setup do
    @aapl = securities(:aapl)
    @msft = securities(:msft)
    @as_of = Date.new(2026, 9, 15)
  end

  test "three years of quarterly payments name the next date and the last amount" do
    entry = upcoming(quarterly(12, last: Date.new(2026, 7, 15))).sole

    assert_equal @aapl, entry.security
    assert_equal Date.new(2026, 10, 15), entry.date
    assert_equal BigDecimal(12), entry.amount, "the last payment's, not an average"
    assert_equal :quarterly, entry.cadence
    assert_equal 12, entry.payments
  end

  test "monthly and annual payers are inferred on their own step" do
    monthly = upcoming(paid(*(0..5).map { |i| Date.new(2026, 9, 10) << i })).sole
    annual = upcoming(paid(Date.new(2024, 3, 20), Date.new(2025, 3, 12), Date.new(2026, 3, 18))).sole

    assert_equal [ :monthly, Date.new(2026, 10, 10) ], [ monthly.cadence, monthly.date ]
    assert_equal [ :annual, Date.new(2027, 3, 18), 3 ], [ annual.cadence, annual.date, annual.payments ]
  end

  test "payment dates that wander within the tolerance keep the cadence" do
    dates = [ Date.new(2025, 9, 28), Date.new(2025, 12, 18), Date.new(2026, 3, 30), Date.new(2026, 6, 20) ]

    assert_equal Date.new(2026, 9, 20), upcoming(paid(*dates)).sole.date
  end

  test "an irregular payer has no entry" do
    dates = [ 900, 700, 610, 420, 300, 75, 20 ].map { |days| @as_of - days }

    assert_empty upcoming(paid(*dates))
  end

  # Half of these payments fall on a monthly run.
  test "payments between the steps of a cadence are not that cadence" do
    twice_a_month = (0..11).flat_map { |i| [ Date.new(2026, 9, 3) << i, Date.new(2026, 8, 18) << i ] }

    assert_empty upcoming(paid(*twice_a_month))
  end

  # A monthly run can be drawn through its payments, with most of them off it.
  test "a weekly payer has no entry" do
    history = Portfolio::IncomeCalendar.history_start(@as_of)..@as_of

    assert_empty upcoming(paid(*history.step(7)))
  end

  test "one payment short of the minimum is not a cadence" do
    assert_empty upcoming(quarterly(3, last: Date.new(2026, 7, 15)))
    assert_equal 1, upcoming(quarterly(4, last: Date.new(2026, 7, 15))).size
    assert_empty upcoming(paid(Date.new(2025, 3, 12), Date.new(2026, 3, 18)))
  end

  test "a one-off special neither breaks the cadence nor becomes the last payment" do
    payments = quarterly(4, last: Date.new(2026, 7, 15)) + [ event(Date.new(2026, 8, 20), 500) ]

    entry = upcoming(payments).sole

    assert_equal Date.new(2026, 10, 15), entry.date
    assert_equal BigDecimal(4), entry.amount
    assert_equal 4, entry.payments
  end

  # Ten days off is within the quarterly tolerance, so both dates could end
  # the run. The one on the step does.
  test "a special close to the last payment is told apart by the run's own dates" do
    [ Date.new(2026, 7, 5), Date.new(2026, 7, 25) ].each do |special|
      entry = upcoming(quarterly(4, last: Date.new(2026, 7, 15)) + [ event(special, 500) ]).sole

      assert_equal Date.new(2026, 10, 15), entry.date
      assert_equal BigDecimal(4), entry.amount
    end
  end

  test "a second special in four payments is no longer a one-off" do
    payments = quarterly(4, last: Date.new(2026, 7, 15)) + [ event(Date.new(2026, 8, 20), 5), event(Date.new(2026, 3, 1), 5) ]

    assert_empty upcoming(payments)
  end

  # Twenty days before the date is outside the quarterly tolerance, so it is
  # not on the run. It is still this quarter's payment, and nothing is due.
  test "a payment ahead of the expected date is the expected one, come early" do
    regular = quarterly(4, last: Date.new(2026, 7, 15))
    early = event(Date.new(2026, 9, 25), 4)

    assert_equal 1, upcoming(regular, as_of: Date.new(2026, 9, 26)).size
    assert_empty upcoming(regular + [ early ], as_of: Date.new(2026, 9, 26))
  end

  # From 15 July to 15 October is 92 days, so 30 August is as far from both.
  test "a payment nearer the last one than the expected date is a special" do
    regular = quarterly(4, last: Date.new(2026, 7, 15))

    assert_equal [ Date.new(2026, 10, 15) ], upcoming(regular + [ event(Date.new(2026, 8, 30), 4) ]).map(&:date)
    assert_empty upcoming(regular + [ event(Date.new(2026, 8, 31), 4) ])
  end

  test "a payment that is late stays listed until the tolerance runs out" do
    due = Date.new(2026, 9, 1)
    payments = quarterly(4, last: Date.new(2026, 6, 1))

    assert_equal due, upcoming(payments, as_of: due + 14).sole.date
    assert_empty upcoming(payments, as_of: due + 15), "it has stopped paying"
  end

  test "a half-yearly payer is inferred on its own step, from four payments" do
    dates = [ Date.new(2024, 9, 20), Date.new(2025, 3, 14), Date.new(2025, 9, 26), Date.new(2026, 3, 18) ]

    entry = upcoming(paid(*dates)).sole

    assert_equal [ :half_yearly, Date.new(2026, 9, 18), 4 ], [ entry.cadence, entry.date, entry.payments ]
    assert_empty upcoming(paid(*dates.last(3)))
  end

  # The half-year step also lands on a yearly payer's midsummer special and on
  # every other quarter, so each has to be told from a half-yearly payer.
  test "a half-yearly run does not take in a yearly payer's special or a quarterly payer's gap" do
    yearly = [ 0, 1, 2, 3 ].map { |years| Date.new(2026, 3, 18).prev_year(years) }
    with_special = paid(*yearly, Date.new(2025, 9, 18))
    assert_equal [ :annual, Date.new(2027, 3, 18) ], upcoming(with_special).map { |entry| [ entry.cadence, entry.date ] }.sole

    quarters = (0..11).map { |i| Date.new(2026, 7, 15) << (3 * i) }
    assert_empty upcoming(paid(*(quarters - [ quarters[1] ]))), "the latest gap leaves no run of four quarters"
    assert_equal [ :quarterly ], upcoming(paid(*(quarters - [ quarters[5] ]))).map(&:cadence), "an older gap ends the run"
  end

  # Eleven quarters against a monthly run of four: the longer run is the past.
  test "a quarterly payer that turned monthly is read by its latest payments" do
    quarters = (0..10).map { |i| Date.new(2026, 4, 15) << (3 * i) }
    may, june, july = Date.new(2026, 5, 15), Date.new(2026, 6, 15), Date.new(2026, 7, 15)

    turned = upcoming(paid(*quarters, may, june, july), as_of: july + 5).sole
    assert_equal [ :monthly, Date.new(2026, 8, 15), 4 ], [ turned.cadence, turned.date, turned.payments ]

    assert_empty upcoming(paid(*quarters, may, june), as_of: june + 5), "neither cadence yet"
  end

  # Two brokers credit one dividend ten days apart. Read together, every
  # quarter has a payment off the run.
  test "accounts credited more than five days apart make one entry of both amounts" do
    first = quarterly(4, last: Date.new(2026, 7, 15))
    second = first.map { |payment| event(payment.date + 10, 10, account: "second") }

    entry = upcoming(first + second).sole

    assert_equal [ Date.new(2026, 10, 15), 4 ], [ entry.date, entry.payments ]
    assert_equal BigDecimal(14), entry.amount
  end

  # Bought into a second account half a year ago: too few payments there for a
  # cadence of its own, but its last one came with the first account's.
  test "the amount has an account that is short of a cadence, when it was paid at the same time" do
    first = quarterly(4, last: Date.new(2026, 7, 15))
    second = [ Date.new(2026, 4, 20), Date.new(2026, 7, 29) ].map { |date| event(date, 100, account: "second") }

    assert_equal [ Date.new(2026, 10, 15), BigDecimal(104), 4 ], upcoming(first + second).map { |entry| [ entry.date, entry.amount, entry.payments ] }.sole
    later = [ event(Date.new(2026, 7, 30), 100, account: "second") ]
    assert_equal BigDecimal(4), upcoming(first + later).sole.amount, "fifteen days apart"
    assert_equal BigDecimal(4), upcoming(first + second, positions: [ [ "first", @aapl.id ] ]).sole.amount, "sold in the second"
  end

  # The first account is already paid for this quarter, so what is still to
  # come is the second's alone.
  test "an account whose next payment is a step later is not in the amount" do
    first = quarterly(5, last: Date.new(2026, 9, 10))
    second = quarterly(4, last: Date.new(2026, 6, 20), account: "second")

    entry = upcoming(first + second).sole

    assert_equal [ Date.new(2026, 9, 20), BigDecimal(4) ], [ entry.date, entry.amount ]
  end

  test "an account that no longer holds the security is not read" do
    first = quarterly(4, last: Date.new(2026, 7, 15))
    second = first.map { |payment| event(payment.date - 3, 10, account: "second") }

    entry = upcoming(first + second, positions: [ [ "first", @aapl.id ] ]).sole

    assert_equal [ Date.new(2026, 10, 15), BigDecimal(4) ], [ entry.date, entry.amount ]
  end

  # The oldest payment a yearly run can need, on the last day the payer is
  # still waited for.
  test "the history reaches an overdue yearly run whose every step came early" do
    oldest = Portfolio::IncomeCalendar.history_start(@as_of)
    dates = [ oldest, Date.new(2024, 8, 4), Date.new(2025, 8, 25) ]
    assert_equal Date.new(2023, 7, 14), oldest

    assert_equal [ Date.new(2026, 8, 25) ], upcoming(paid(*dates)).map(&:date)
    assert_empty upcoming(paid(oldest - 1, *dates.last(2)))
  end

  test "a leap day among those steps does not cut the oldest payment off" do
    as_of = Date.new(2027, 3, 1)
    dates = [ Date.new(2023, 12, 28), Date.new(2025, 1, 18), Date.new(2026, 2, 8) ]

    assert_equal [ Date.new(2027, 2, 8) ], upcoming(paid(*dates), as_of: as_of).map(&:date)
    assert_equal dates.first, Portfolio::IncomeCalendar.history_start(as_of)
  end

  test "tax withheld nets off its payment, and a reversed payment does not count" do
    taxed = quarterly(4, last: Date.new(2026, 7, 15)) + [ event(Date.new(2026, 7, 15), -1) ]
    assert_equal BigDecimal(3), upcoming(taxed).sole.amount

    reversed = quarterly(4, last: Date.new(2026, 7, 15)) + [ event(Date.new(2026, 7, 17), -4) ]
    assert_empty upcoming(reversed), "three payments are left"
  end

  # Each entry converts at its own day's rate, so a foreign payment and its
  # reversal can leave a little. Tax never takes nearly all of one.
  test "what a reversal at another day's rate leaves is not a payment" do
    regular = quarterly(4, last: Date.new(2026, 7, 15))
    last = ->(*amounts) { upcoming(regular.first(3) + amounts.each_with_index.map { |amount, day| event(Date.new(2026, 7, 15) + day, amount) }) }

    assert_empty last.call(110, "-104.5")
    assert_equal BigDecimal("5.51"), last.call(110, "-104.49").sole.amount
    assert_equal BigDecimal("71.5"), last.call(110, "-38.5").sole.amount, "tax of 35%"
    assert_equal BigDecimal(100), last.call(10_000, "-9_990", 100).sole.amount, "a mistake, its reversal and the payment"
    assert_equal BigDecimal(100), last.call(100, 102, -102).sole.amount, "the nearer of two close amounts is the one taken back"
    assert_empty last.call(100, -15, -84), "taken back after tax"
    assert_empty last.call(60, 40, -98), "two parts taken back at once"
  end

  # -100 takes back 105 and -96 takes back 100. Matched one at a time, -100
  # could take the 100 and leave -96 with nothing near it.
  test "reversals are matched together, in whatever order they are read" do
    regular = quarterly(4, last: Date.new(2026, 7, 15)).first(3)
    group = [ 100, 105, 20, -100, -96 ].map { |amount| event(Date.new(2026, 7, 15), amount) }

    group.permutation.each do |events|
      assert_equal BigDecimal(20), upcoming(regular + events).sole.amount, events.map { |event| event.amount.to_i }.inspect
    end
  end

  # Payments of several securities can follow each other for weeks.
  test "a reversal takes back no credit from more than a few days away" do
    kept = ->(*entries) { Portfolio::IncomeCalendar.credits_kept(entries.map { |day, amount| event(Date.new(2026, 8, day), amount) }).map { |credit| [ credit.date.day, credit.amount.to_i ] } }
    others = [ [ 5, 70 ], [ 9, 60 ], [ 13, 30 ] ]

    assert_equal [ [ 1, 50 ], *others ], kept.call([ 1, 50 ], *others, [ 17, -50 ])
    assert_equal [ [ 1, 50 ], *others ], kept.call([ 1, 50 ], *others, [ 16, 50 ], [ 17, -50 ])
    assert_equal [ [ 6, 70 ] ], kept.call([ 1, 50 ], [ 6, 70 ], [ 6, -50 ])
    assert_equal [ [ 1, 50 ], [ 6, 70 ] ], kept.call([ 1, 50 ], [ 6, 70 ], [ 7, -50 ])
  end

  # Every way to pair them, tried one by one, is the measure.
  test "reversals take back as many credits as can be, then the nearest, then the earliest" do
    random = Random.new(6966)
    pairings = ->(reversals, credits) do
      next [ [] ] if reversals.empty?

      reversal, *rest = reversals
      near = credits.select { |credit| credit.date <= reversal.date && (credit.amount + reversal.amount).abs <= credit.amount * Portfolio::IncomeCalendar::REVERSAL_MARGIN }
      pairings.call(rest, credits) + near.flat_map { |credit| pairings.call(rest, credits - [ credit ]).map { |pairs| [ [ credit, reversal ], *pairs ] } }
    end

    500.times do
      credits = Array.new(random.rand(2..5)) { event(Date.new(2026, 8, random.rand(1..5)), random.rand(94..106)) }.uniq
      reversals = Array.new(random.rand(2..4)) { event(Date.new(2026, 8, random.rand(1..5)), -random.rand(94..106)) }.uniq
      rank = ->(pairs) { [ -pairs.size, pairs.sum { |credit, reversal| (credit.amount + reversal.amount).abs }, pairs.sum { |credit, _| credit.date.jd } ] }

      taken = Portfolio::IncomeCalendar.send(:taken_back, credits + reversals) { |credit, reversal| credit.date <= reversal.date }

      assert_equal pairings.call(reversals, credits).map(&rank).min, rank.call(taken.each_slice(2).to_a), (credits + reversals).map { |event| [ event.date.day, event.amount.to_i ] }.inspect
    end
  end

  test "a payment is dated by the credit that was not taken back" do
    regular = paid(Date.new(2026, 5, 10), Date.new(2026, 6, 10), Date.new(2026, 7, 10))
    august = ->(*credits) { upcoming(regular + credits.map { |day, amount| event(Date.new(2026, 8, day), amount) }, as_of: Date.new(2026, 8, 20)).sole }

    corrected = august.call([ 5, 500 ], [ 6, -500 ], [ 10, 100 ])
    assert_equal [ Date.new(2026, 9, 10), BigDecimal(100) ], [ corrected.date, corrected.amount ]
    assert_equal Date.new(2026, 9, 10), august.call([ 5, 100 ], [ 6, -100 ], [ 10, 100 ]).date, "of two equal credits, the earlier is taken back"
    nearer = august.call([ 5, 102 ], [ 6, -100 ], [ 10, 100 ])
    assert_equal [ Date.new(2026, 9, 10), BigDecimal(100) ], [ nearer.date, nearer.amount ], "a payment made after the reversal is not the one it took back"
    closest = august.call([ 5, 100 ], [ 5, "102.5" ], [ 8, 98 ], [ 8, -100 ], [ 9, -101 ])
    assert_equal [ Date.new(2026, 9, 8), BigDecimal(98) ], [ closest.date, closest.amount ], "both reversals take the nearest amounts between them"
    crossing = august.call([ 1, 100 ], [ 2, -101 ], [ 3, 102 ], [ 4, -98 ], [ 5, 101 ])
    assert_equal [ Date.new(2026, 9, 5), BigDecimal(101) ], [ crossing.date, crossing.amount ], "the larger reversal can take back the smaller credit"
    [ [ 102, 100 ], [ 100, 102 ] ].each do |earlier, later|
      tied = august.call([ 5, earlier ], [ 8, later ], [ 9, -101 ])
      assert_equal [ Date.new(2026, 9, 8), BigDecimal(later) ], [ tied.date, tied.amount ], "of two equally near credits, the earlier is taken back"
    end
    assert_equal Date.new(2026, 9, 10), august.call([ 5, -500 ], [ 6, 500 ], [ 10, 100 ]).date, "a reversal dated before its payment"
    assert_equal Date.new(2026, 9, 10), august.call([ 8, -1 ], [ 10, 100 ]).date, "tax posted first"
    assert_equal Date.new(2026, 9, 8), august.call([ 8, 60 ], [ 10, 40 ]).date, "paid in two parts"
  end

  # The mistake and its reversal are what joined the special to the payment.
  test "payments a reversed entry stood between stay two payments" do
    special = event(Date.new(2026, 7, 5), 500)
    mistake = [ event(Date.new(2026, 7, 9), 20), event(Date.new(2026, 7, 11), -20) ]
    entry = upcoming([ 9, 6, 3, 0 ].map { |back| event(Date.new(2026, 7, 15) << back, 100) } + [ special, *mistake ], as_of: Date.new(2026, 8, 1)).sole

    assert_equal [ Date.new(2026, 10, 15), BigDecimal(100) ], [ entry.date, entry.amount ]
  end

  test "tax a reversed entry stood between still comes off its payment" do
    july = [ [ 15, 100 ], [ 19, 20 ], [ 21, -20 ], [ 23, -15 ] ].map { |day, amount| event(Date.new(2026, 7, day), amount) }
    entry = upcoming([ 9, 6, 3 ].map { |back| event(Date.new(2026, 7, 15) << back, 100) } + july, as_of: Date.new(2026, 8, 1)).sole

    assert_equal [ Date.new(2026, 10, 15), BigDecimal(85) ], [ entry.date, entry.amount ]
  end

  # A second 40 makes it a guess which entries the -100 took back, and so do
  # twice as many tens, and six days are too far from the first part. There they
  # all stay.
  test "parts taken back in one sum do not join two payments, unless it is a guess which they were" do
    { [ [ 9, 60 ], [ 10, 40 ], [ 11, -100 ] ] => 200, [ [ 8, 60 ], [ 9, 30 ], [ 10, 10 ], [ 11, -100 ] ] => 200,
      [ [ 9, 60 ], [ 9, 40 ], [ 11, 40 ], [ 12, -100 ] ] => 740, [ [ 7, 60 ], [ 9, 40 ], [ 13, -100 ] ] => 700,
      [ *[ [ 9, 10 ] ] * 10, [ 12, -100 ] ] => 200, [ *[ [ 9, 10 ] ] * 11, [ 12, -110 ] ] => 200,
      [ *[ [ 9, 10 ] ] * 20, [ 12, -100 ] ] => 800 }.each do |entries, amount|
      july = [ [ 5, 500 ], *entries, [ 15, 200 ] ].map { |day, paid| event(Date.new(2026, 7, day), paid) }
      entry = upcoming([ 9, 6, 3 ].map { |back| event(Date.new(2026, 7, 15) << back, 200) } + july, as_of: Date.new(2026, 8, 1)).sole

      assert_equal [ Date.new(2026, 10, amount == 200 ? 15 : 5), BigDecimal(amount) ], [ entry.date, entry.amount ], entries.inspect
    end
  end

  # The parts come again after the reversal, so four sets of two come to it. It
  # took back the two before it. A reversal can also be dated before its parts,
  # and credits that only come near it are not parts.
  test "a reversal takes back the parts before it, not the same ones paid again" do
    { [ [ 9, 60 ], [ 10, 40 ], [ 11, -100 ], [ 13, 60 ], [ 14, 40 ] ] => [ 13, 100 ],
      [ [ 9, -100 ], [ 10, 60 ], [ 11, 40 ], [ 15, 200 ] ] => [ 15, 200 ],
      [ [ 6, 60 ], [ 8, 37 ], [ 10, -100 ], [ 11, 100 ], [ 15, 200 ] ] => [ 15, 200 ] }.each do |entries, (day, amount)|
      july = [ [ 5, 500 ], *entries ].map { |on, paid| event(Date.new(2026, 7, on), paid) }
      entry = upcoming([ 9, 6, 3 ].map { |back| event(Date.new(2026, 7, 15) << back, 200) } + july, as_of: Date.new(2026, 8, 1)).sole

      assert_equal [ Date.new(2026, 10, day), BigDecimal(amount) ], [ entry.date, entry.amount ], entries.inspect
    end
  end

  # The regular 100 on the 15th is as much as the parts together. With a second
  # 40 it is a guess which parts went, and still not the 100 that came later.
  test "a reversal takes back the parts before it, not a later payment of the same amount" do
    { [ [ 9, 60 ], [ 10, 40 ], [ 11, -100 ] ] => [ 15, 100 ], [ [ 9, 60 ], [ 9, 40 ], [ 11, 40 ], [ 12, -100 ], [ 17, 30 ] ] => [ 5, 670 ] }.each do |entries, (day, amount)|
      july = [ [ 5, 500 ], *entries, [ 15, 100 ] ].map { |on, paid| event(Date.new(2026, 7, on), paid) }
      entry = upcoming([ 9, 6, 3 ].map { |back| event(Date.new(2026, 7, 15) << back, 100) } + july, as_of: Date.new(2026, 8, 1)).sole

      assert_equal [ Date.new(2026, 10, day), BigDecimal(amount) ], [ entry.date, entry.amount ], entries.inspect
    end
  end

  # Each amount is rounded on its own, so parts can come to a cent more or less
  # than their reversal. Two cents is not rounding, and where one set comes to it
  # exactly, another that is a cent off makes no guess of it. Nor does one take a
  # part that another reversal comes to exactly.
  test "parts a cent off their reversal are the ones it took back" do
    { [ [ 9, 60 ], [ 10, 40 ], [ 11, -100 ] ] => 100, [ [ 9, 60 ], [ 10, "39.99" ], [ 11, -100 ] ] => 100,
      [ [ 9, 60 ], [ 10, "40.01" ], [ 11, -100 ] ] => 100, [ [ 9, 60 ], [ 10, "39.98" ], [ 11, -100 ] ] => "599.98",
      [ [ 9, 60 ], [ 9, 40 ], [ 11, "39.99" ], [ 12, -100 ] ] => "139.99",
      [ [ 9, -100 ], [ 10, 60 ], [ 10, "39.99" ] ] => 100,
      [ [ 9, 60 ], [ 9, 50 ], [ 10, "39.99" ], [ 10, -90 ], [ 10, -110 ] ] => "549.99",
      [ [ 9, 60 ], [ 9, 50 ], [ 10, "39.99" ], [ 10, -110 ], [ 10, -90 ] ] => "549.99" }.each do |entries, amount|
      july = [ [ 5, 500 ], *entries, [ 15, 100 ] ].map { |day, paid| event(Date.new(2026, 7, day), paid) }
      entry = upcoming([ 9, 6, 3 ].map { |back| event(Date.new(2026, 7, 15) << back, 100) } + july, as_of: Date.new(2026, 8, 1)).sole

      assert_equal BigDecimal(amount), entry.amount, entries.inspect
    end
  end

  test "a cent is not rounding in a payment of a few cents" do
    earlier = [ 9, 6, 3 ].map { |back| event(Date.new(2026, 7, 9) << back, "0.05") }
    july = [ [ 9, "0.03" ], [ 10, "0.03" ], [ 10, "-0.05" ] ].map { |day, paid| event(Date.new(2026, 7, day), paid) }

    assert_equal BigDecimal("0.01"), upcoming(earlier + july, as_of: Date.new(2026, 8, 1)).sole.amount
  end

  # 98 is near enough to 100 to be what a reversal took back at another day's
  # rate, but 60 and 40 are it exactly. Where another reversal needs one of them,
  # alone or as a part, or there is a second pair, it is the 98 after all. One
  # dated before them does not need them.
  test "a reversal takes back the parts that come to it before a credit that is only near" do
    { [ [ 9, 60 ], [ 10, 40 ], [ 10, -100 ] ] => [ 15, 200 ],
      [ [ 9, 60 ], [ 10, 40 ], [ 10, -100 ], [ 10, -60 ] ] => [ 10, 240 ],
      [ [ 9, 60 ], [ 10, 40 ], [ 10, -100 ], [ 10, -59 ] ] => [ 10, 240 ],
      [ [ 8, -110 ], [ 9, 60 ], [ 10, 40 ], [ 10, 50 ], [ 10, -100 ] ] => [ 10, 240 ],
      [ [ 6, -59 ], [ 9, 60 ], [ 10, 40 ], [ 10, -100 ] ] => [ 10, 240 ],
      [ [ 9, 60 ], [ 9, 40 ], [ 10, "39.99" ], [ 10, -100 ] ] => [ 5, "337.99" ],
      [ [ 9, 60 ], [ 9, 40 ], [ 10, 40 ], [ 10, -100 ] ] => [ 9, 340 ],
      [ [ 5, 100 ], [ 9, 60 ], [ 10, 40 ], [ 10, -100 ] ] => [ 5, 398 ],
      [ [ 9, 60 ], [ 9, 40 ], [ 9, 50 ], [ 10, -100 ], [ 10, -110 ] ] => [ 15, 200 ],
      [ [ 9, 60 ], [ 9, 40 ], [ 9, 50 ], [ 10, -110 ], [ 10, -100 ] ] => [ 15, 200 ],
      [ [ 5, 60 ], [ 6, -60 ], [ 9, 60 ], [ 10, 40 ], [ 10, -100 ] ] => [ 15, 200 ] }.each do |entries, (day, amount)|
      july = [ [ 5, 98 ], *entries, [ 15, 200 ] ].map { |on, paid| event(Date.new(2026, 7, on), paid) }
      entry = upcoming([ 9, 6, 3 ].map { |back| event(Date.new(2026, 7, 15) << back, 200) } + july, as_of: Date.new(2026, 8, 1)).sole

      assert_equal [ Date.new(2026, 10, day), BigDecimal(amount) ], [ entry.date, entry.amount ], entries.inspect
    end
  end

  # The special is on the step back from July and April's payment is ten days
  # off it, but only April's has January's a step before it.
  test "a special nearer the step than the regular payment does not end the run" do
    dates = [ Date.new(2026, 1, 30), Date.new(2026, 4, 20), Date.new(2026, 7, 10), Date.new(2026, 10, 10) ]
    regular = ->(*kept) { kept.map { |date| event(date, 100) } }
    special = event(Date.new(2026, 4, 10), 500)
    as_of = Date.new(2026, 10, 20)

    [ regular.call(*dates), regular.call(*dates) + [ special ] ].each do |events|
      entry = upcoming(events, as_of: as_of).sole
      assert_equal [ Date.new(2027, 1, 10), BigDecimal(100), 4 ], [ entry.date, entry.amount, entry.payments ]
    end
    assert_empty upcoming(regular.call(*dates.drop(1)) + [ special ], as_of: as_of), "three payments and a special"
  end

  # Through 28 September a run goes back to June, but passes over two payments,
  # more than six allow. Through 8 October, nearest the step, it is five in a row.
  test "a longer run that passes over too many payments does not displace one that does not" do
    dates = [ [ 2025, 6, 20 ], [ 2025, 8, 1 ], [ 2025, 9, 28 ], [ 2025, 10, 8 ], [ 2026, 1, 10 ], [ 2026, 4, 10 ], [ 2026, 7, 10 ], [ 2026, 10, 10 ] ]
    entry = upcoming(dates.map { |date| event(Date.new(*date), 100) }, as_of: Date.new(2026, 10, 20)).sole

    assert_equal [ Date.new(2027, 1, 10), 5 ], [ entry.date, entry.payments ]
  end

  # One dividend, credited on the 6th and the 20th of June. On 22 September the
  # first account's next one is over its two weeks late and the second's is not.
  # What was last paid is still both.
  test "an account whose own payment is overdue stays in the amount paid together" do
    events = quarterly(4, last: Date.new(2026, 6, 6)) + quarterly(4, last: Date.new(2026, 6, 20), account: "second")
    { Date.new(2026, 9, 20) => 6, Date.new(2026, 9, 22) => 20 }.each do |as_of, day|
      entry = upcoming(events, as_of: as_of).sole

      assert_equal [ Date.new(2026, 9, day), BigDecimal(8) ], [ entry.date, entry.amount ], as_of.to_s
    end
  end

  test "a security no longer held has no entry" do
    assert_empty upcoming(quarterly(12, last: Date.new(2026, 7, 15)), positions: [ [ "first", @msft.id ] ])
  end

  test "entries are sorted by date" do
    rows = [ row(@aapl, quarterly(4, last: Date.new(2026, 8, 20))), row(@msft, quarterly(4, last: Date.new(2026, 7, 15))) ]
    calendar = Portfolio::IncomeCalendar.new(rows: rows, positions: [ [ "first", @aapl.id ], [ "first", @msft.id ] ], as_of: @as_of)

    assert_equal [ @msft, @aapl ], calendar.upcoming.map(&:security)
  end

  private
    # `count` payments a quarter apart, oldest first, of 1, 2, 3 ... each.
    def quarterly(count, last:, account: "first")
      count.times.map { |i| event(last << (3 * (count - 1 - i)), i + 1, account: account) }
    end

    def paid(*dates)
      dates.map { |date| event(date, 10) }
    end

    # Taken one at a time, the 100 comes to the -100 exactly, and the 105 and 5
    # together to the -110 exactly, and neither leaves the -96 anything: the 115
    # stands with it as a payment of 19. Read together, the three reversals are
    # each near one of the three hundred-odd credits, and only the 5 is left.
    test "reversals take back as many credits together as any of them does alone" do
      events = [ 100, 105, 115, 5, -100, -96, -110 ].map { |amount| event(Date.new(2026, 7, 10), amount) }

      assert_equal [ 5 ], Portfolio::IncomeCalendar.send(:payments_from, events).map { |payment| payment.amount.to_i }
    end

    # Each of the three parts was rounded on its own, so together they can be a
    # cent and a half off, not two: 98 is nearer 100 than 99.98 is to rounding,
    # so it is the credit at another day's rate, and the three parts are a
    # payment of their own.
    test "two cents is not the rounding of three parts" do
      events = [ 98, 60, 30, "9.98", -100 ].map { |amount| event(Date.new(2026, 7, 10), amount) }

      assert_equal [ BigDecimal("99.98") ], Portfolio::IncomeCalendar.send(:payments_from, events).map(&:amount)
    end

    # The same history as the longer-run test, with January's payment nine days
    # early: the run through September then passes over two payments, and the
    # five through the 8th is the only one that is a run at all.
    test "the longest way back that is no run does not displace a shorter one that is" do
      dates = [ [ 2025, 6, 20 ], [ 2025, 8, 1 ], [ 2025, 9, 28 ], [ 2025, 10, 8 ], [ 2026, 1, 1 ], [ 2026, 4, 10 ], [ 2026, 7, 10 ], [ 2026, 10, 10 ] ]
      entry = upcoming(dates.map { |date| event(Date.new(*date), 100) }, as_of: Date.new(2026, 10, 20)).sole

      assert_equal [ Date.new(2027, 1, 10), 5 ], [ entry.date, entry.payments ]
    end

    # Withheld tax matches nothing, so however much there is, -100 took back the
    # 105 and -96 the 100, in either order.
    test "withholding entries do not leave a reversal unmatched, in either order" do
      tax = Array.new(7, -1)

      [ [ -100, -96 ], [ -96, -100 ] ].each do |reversals|
        events = [ 100, 105, 20, *reversals, *tax ].map { |amount| event(Date.new(2026, 7, 15), amount) }

        assert_equal [ 13 ], Portfolio::IncomeCalendar.send(:payments_from, events).map { |payment| payment.amount.to_i }, reversals.inspect
      end
    end

    # Were the -100 to take the 98, 100 less the tax would be left.
    test "withheld tax does not keep a reversal from the parts it took back" do
      events = [ 98, 60, 40, -100, *Array.new(8, -1) ].map { |amount| event(Date.new(2026, 7, 15), amount) }

      assert_equal [ 90 ], Portfolio::IncomeCalendar.send(:payments_from, events).map { |payment| payment.amount.to_i }
    end

    # Each of the eight is near most of the fourteen: too many ways to try.
    test "a search that grows too large falls back to matching in passes" do
      events = [ *100..113, *(100..107).map(&:-@) ].map { |amount| event(Date.new(2026, 7, 15), amount) }

      assert_equal [ (108..113).sum ], Portfolio::IncomeCalendar.send(:payments_from, events).map { |payment| payment.amount.to_i }
    end

    # Nor do payments each reversed in full.
    test "nine reversals are still matched together, in either order" do
      pairs = (1..7).map { |i| 1000 * i }

      [ [ -100, -96 ], [ -96, -100 ] ].each do |reversals|
        events = [ 100, 105, 20, *pairs, *reversals, *pairs.map(&:-@) ].map { |amount| event(Date.new(2026, 7, 15), amount) }

        assert_equal [ 20 ], Portfolio::IncomeCalendar.send(:payments_from, events).map { |payment| payment.amount.to_i }, reversals.inspect
      end
    end

    # Seven payments each reversed in full say nothing about the 98 and the parts
    # the -100 took back, however many there are.
    test "unrelated reversals do not keep another from the parts it took back" do
      [ 7, 20 ].each do |count|
        pairs = (1..count).map { |i| 1000 * i + i }
        events = [ 98, 60, 40, -100, *pairs, *pairs.map(&:-@) ].map { |amount| event(Date.new(2026, 7, 15), amount) }

        assert_equal [ 98 ], Portfolio::IncomeCalendar.send(:payments_from, events).map { |payment| payment.amount.to_i }, count.to_s
      end
    end

    # The -183 and -100 share credits, so which is read first must not decide.
    test "reversals matched in passes do not depend on the order they are read in" do
      credits = [ 13, 170, 31, 69, 87, "64.5", "85.5", 119 ]
      left = [ -183, -100, -150 ].permutation.map do |reversals|
        events = [ *credits, *reversals ].map { |amount| event(Date.new(2026, 7, 15), amount) }
        (events - Portfolio::IncomeCalendar.send(:reversed_in_passes, events)).map(&:amount).sort
      end

      assert_equal [ [ 87, 119 ] ], left.uniq
    end

    test "small credits paid later do not hide the parts a reversal took back" do
      july = ->(*entries) { Portfolio::IncomeCalendar.send(:payments_from, entries.map { |day, amount| event(Date.new(2026, 7, day), amount) }).map { |payment| [ payment.date.day, payment.amount.to_i ] } }

      [ 9, 20 ].each do |count|
        later = (1..count).map { |amount| [ 13, amount ] }

        assert_equal [ [ 13, later.sum(&:last) ] ], july.call([ 9, 60 ], [ 9, 40 ], [ 11, -100 ], *later)
        assert_equal [ [ 9, 98 + later.sum(&:last) ] ], july.call([ 9, 98 ], [ 9, 60 ], [ 9, 40 ], [ 11, -100 ], *later)
      end
    end

    # Equal entries are tried once, or there would be too many ways to search.
    test "equal payments or reversals do not keep another from its parts" do
      near = (1..6).map { |i| 100 + i * BigDecimal("0.25") }

      [ [ *[ 100 ] * 5, *[ -100 ] * 6 ], [ *[ 100 ] * 6, -100, *near.map(&:-@) ], [ *near, *[ -100 ] * 7 ] ].each do |others|
        events = [ 98, 60, 40, *others ].map { |amount| event(Date.new(2026, 7, 15), amount) }

        assert_equal [ 98 ], Portfolio::IncomeCalendar.send(:payments_from, events).map { |payment| payment.amount.to_i }, others.inspect
      end
    end

    # Two 40s could each be the 60's other part, until the -40 takes one back.
    # Left unmatched, they join July's 500 special to the payment on the 15th.
    test "a reversal that was a guess is matched once another leaves it one set of parts" do
      regular = [ [ 2025, 10, 15 ], [ 2026, 1, 15 ], [ 2026, 4, 15 ] ].map { |date| event(Date.new(*date), 200) }
      july = [ [ 5, 500 ], [ 9, 60 ], [ 9, 40 ], [ 11, 40 ], [ 12, -100 ], [ 13, -40 ], [ 15, 200 ] ]
      entry = upcoming(regular + july.map { |day, amount| event(Date.new(2026, 7, day), amount) }, as_of: Date.new(2026, 8, 1)).sole

      assert_equal [ Date.new(2026, 10, 15), BigDecimal(200) ], [ entry.date, entry.amount ]
    end

    def event(date, amount, account: "first")
      Portfolio::IncomeBySecurity::Event.new(entry_id: SecureRandom.uuid, account_id: account, date: date, label: "Dividend", amount: BigDecimal(amount))
      end

    def row(security, events)
      Portfolio::IncomeBySecurity::Row.new(kind: :security, security: security, amount: events.sum(&:amount), events: events, reinvested: BigDecimal(0))
    end

    def upcoming(events, positions: [ [ "first", @aapl.id ], [ "second", @aapl.id ] ], as_of: @as_of)
      Portfolio::IncomeCalendar.new(rows: [ row(@aapl, events) ], positions: positions, as_of: as_of).upcoming
    end
end
