# frozen_string_literal: true

require "test_helper"

# we-promise/sure#3891: a loan's rate, read from what the bank reported.
#
# The rows numbered below are the acceptance rows of that issue. Every rate in
# a payload is a FRACTION as a string, the way
# `/v1/account-details` reports it: "0.0675" is 6.75%.
class RedbarkAccount::LoanDetailsProcessorTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @redbark_account = redbark_accounts(:savings_account)
    @family = @redbark_account.redbark_item.family
    @as_of = Date.new(2026, 9, 21)

    @account = @family.accounts.create!(
      name: "Mortgage",
      balance: 400_000,
      currency: "AUD",
      accountable: Loan.new(rate_type: "variable", interest_rate: 6.25, term_months: 360, start_date: Date.new(2024, 1, 1))
    )
    @loan = @account.accountable

    @redbark_account.ensure_account_provider!(@account)
    @redbark_account.reload
  end

  # Row 1: the detection that is the whole point of the slice.
  test "a reported rate that differs from the rate in force is recorded on the sync date" do
    detail lendingRate: "0.0675"

    process

    assert_equal({ "2026-09-21" => BigDecimal("6.75") }, rates,
                 "the detected rate was not recorded against the injected sync date")
  end

  # Row 13: the date is the caller's, not the clock's. Travelling the clock
  # away from `as_of` is the only way to tell the two apart.
  test "the row is keyed by the injected date, never by today" do
    detail lendingRate: "0.0675"

    travel_to Date.new(2026, 12, 25) do
      process
    end

    assert_equal [ "2026-09-21" ], schedule.keys,
                 "the processor read the clock instead of the date it was given"
  end

  # Row 2: the same payload on two syncs is one change, not two -- and the
  # second must not write to the loan at all.
  test "the same reported rate twice records one row and writes once" do
    detail lendingRate: "0.0675"

    assert_difference -> { DataEnrichment.where(enrichable: @loan).count }, 1 do
      process
    end

    # The second sync REFRESHES the snapshot -- same payload, new stamp. Without
    # this the freshness gate stops the second pass and the dedup this row is
    # named for is never reached, so the test would pass with the dedup deleted.
    detail lendingRate: "0.0675", fetched_at: (@as_of + 1).in_time_zone

    assert_no_difference -> { DataEnrichment.where(enrichable: @loan).count } do
      RedbarkAccount::LoanDetailsProcessor.new(@redbark_account.reload, as_of: @as_of + 1).process
    end

    assert_equal 1, schedule.size, "a second sync recorded the same rate again"
  end

  # Row 3.
  test "a reported rate equal to the rate in force records nothing" do
    detail lendingRate: "0.0625"

    process

    assert_empty schedule, "a rate that had not moved was recorded as a change"
  end

  # The processor's loan can be loaded before another writer records the same
  # rate. The schedule lock reloads it, so the decision sees that rate in force;
  # deciding on the stale copy would add a second row for a rate already held.
  test "a rate another writer recorded after the loan was loaded is not recorded again" do
    # The processor reads the loan through this cached association.
    @redbark_account.current_account.accountable
    Loan.find(@loan.id).enrich_attributes({ variable_rate_schedule: { "2026-03-01" => "7" } }, source: "redbark")
    detail lendingRate: "0.07"

    process

    assert_equal({ "2026-03-01" => BigDecimal("7") }, rates,
                 "the rate was decided on a loan loaded before the concurrent write")
  end

  # Rows 4 and 10: a fixed loan's rate does not move, so a bank disagreeing is
  # something to surface rather than something to write.
  test "a different rate on a fixed loan writes nothing and is logged" do
    @loan.update!(rate_type: "fixed")
    detail lendingRate: "0.0675"

    assert_difference -> { DebugLogEntry.count }, 1 do
      process
    end

    @loan.reload
    assert_empty schedule
    assert_equal 6.25, @loan.interest_rate.to_f, "a fixed loan's base rate was overwritten"
    assert_equal "fixed", @loan.rate_type
  end

  # Row 5: a hand-edited schedule stops detection for that loan. The lock is
  # what the form sets when a user edits the rows.
  test "a locked schedule is not added to" do
    @loan.lock_attr!(:variable_rate_schedule)
    detail lendingRate: "0.0675"

    process

    assert_empty schedule, "a locked schedule was written by the provider"
  end

  # Row 6, second half: no headline rate, one VARIABLE entry -> use it.
  test "a single variable entry is used when there is no headline rate" do
    detail lendingRates: [ { "rateType" => "VARIABLE", "rate" => "0.0699" } ]

    process

    assert_equal({ "2026-09-21" => BigDecimal("6.99") }, rates)
  end

  # Row 6, first half: several candidates -> record nothing, say so.
  test "several variable entries record nothing and are logged" do
    detail lendingRates: [
      { "rateType" => "VARIABLE", "rate" => "0.0699" },
      { "rateType" => "VARIABLE", "rate" => "0.0725" }
    ]

    assert_difference -> { DebugLogEntry.count }, 1 do
      process
    end

    assert_empty schedule
  end

  # The payload does not say which balance band the account sits in, so a band
  # matters only when the bands disagree.
  test "a single tiered variable entry whose band holds the balance is used" do
    detail lendingRates: [ tiered("0.0699", 0, 500_000) ]

    process

    assert_equal({ "2026-09-21" => BigDecimal("6.99") }, rates)
  end

  # The balance is 400,000: the band that applies to it is missing, so the
  # rate reported for another band is not the loan's.
  test "tiered entries whose bands miss the balance record nothing and are logged" do
    detail lendingRates: [ tiered("0.0699", 0, 250_000), tiered("0.0699", 250_000, 300_000) ]

    process

    assert_empty schedule, "a rate that applies to another balance band was recorded as the loan's rate"
    assert_equal "Redbark reported a tiered rate whose bands miss the loan's balance; recording none",
                 DebugLogEntry.order(:created_at).last.message
  end

  test "a single tiered entry whose band misses the balance records nothing" do
    detail lendingRates: [ tiered("0.0699", 0, 250_000) ]

    process

    assert_empty schedule, "a rate that applies to another balance band was recorded as the loan's rate"
  end

  # The likeliest real shape: the top band has no maximum.
  test "an open top band holds the balance" do
    detail lendingRates: [ tiered("0.0693", 0, 300_000), tiered("0.0693", 300_000, nil) ]

    process

    assert_equal({ "2026-09-21" => BigDecimal("6.93") }, rates)
  end

  test "a band with no minimum starts at zero" do
    detail lendingRates: [ tiered("0.0693", nil, 500_000) ]

    process

    assert_equal({ "2026-09-21" => BigDecimal("6.93") }, rates)
  end

  test "empty-string bounds count as absent" do
    detail lendingRates: [ tiered("0.0693", "", "") ]

    process

    assert_equal({ "2026-09-21" => BigDecimal("6.93") }, rates)
  end

  test "a balance on a band's upper bound is inside it" do
    detail lendingRates: [ tiered("0.0693", 0, 400_000) ]

    process

    assert_equal({ "2026-09-21" => BigDecimal("6.93") }, rates)
  end

  test "a balance on a band's lower bound is inside it" do
    detail lendingRates: [ tiered("0.0693", 400_000, 500_000) ]

    process

    assert_equal({ "2026-09-21" => BigDecimal("6.93") }, rates)
  end

  # One entry can carry several bands; the balance sits in the second.
  test "an entry whose second band holds the balance is used" do
    detail lendingRates: [ {
      "rateType" => "VARIABLE", "rate" => "0.0693",
      "tiers" => [
        { "name" => "DEBIT", "minimumValue" => 0, "maximumValue" => 250_000 },
        { "name" => "DEBIT", "minimumValue" => 250_000 }
      ]
    } ]

    process

    assert_equal({ "2026-09-21" => BigDecimal("6.93") }, rates)
  end

  test "an entry whose bands all miss the balance records nothing" do
    detail lendingRates: [ {
      "rateType" => "VARIABLE", "rate" => "0.0693",
      "tiers" => [
        { "name" => "DEBIT", "minimumValue" => 0, "maximumValue" => 250_000 },
        { "name" => "DEBIT", "minimumValue" => 250_000, "maximumValue" => 300_000 }
      ]
    } ]

    process

    assert_empty schedule, "a rate whose bands all miss the balance was recorded as the loan's rate"
  end

  test "a variable entry with a blank rate makes the rate unknown and is logged" do
    detail lendingRates: [
      { "rateType" => "VARIABLE", "rate" => "0.0699" },
      { "rateType" => "VARIABLE", "rate" => "" }
    ]

    assert_difference -> { DebugLogEntry.count }, 1 do
      process
    end

    assert_empty schedule, "the remaining entry was taken as agreed while another reported no rate"
    assert_equal "Redbark reported a variable rate with no value; recording none",
                 DebugLogEntry.order(:created_at).last.message
  end

  # Most payloads carry no headline rate; its absence is not worth a line.
  test "a missing headline rate is not logged" do
    detail lendingRate: nil, lendingRates: [ { "rateType" => "VARIABLE", "rate" => "0.0699" } ]

    assert_no_difference -> { DebugLogEntry.count } do
      process
    end

    assert_equal({ "2026-09-21" => BigDecimal("6.99") }, rates)
  end

  test "a band in a unit other than dollars does not hold the balance" do
    detail lendingRates: [ tiered("0.0693", 0, 500_000, unit: "PERCENT") ]

    process

    assert_empty schedule, "a band measured in another unit was read as dollars"
  end

  test "a band with an unparseable bound does not hold the balance" do
    detail lendingRates: [ tiered("0.0693", 0, "lots") ]

    process

    assert_empty schedule, "a band whose bound could not be read was taken to hold the balance"
  end

  # Until a balances fetch lands, the account holds a placeholder 0 that every
  # band starting at zero would hold.
  test "a tiered rate is not read against a balance never fetched" do
    @redbark_account.update!(current_balance: nil)
    @account.update!(balance: 0)
    @loan.update!(interest_rate: nil)
    detail lendingRates: [ tiered("0.0699", 0, 250_000) ]

    process

    assert_nil @loan.reload.interest_rate, "a band was matched against a placeholder balance"
  end

  test "a tier that holds a fetched balance is still read" do
    @redbark_account.update!(current_balance: 0)
    @account.update!(balance: 0)
    @loan.update!(interest_rate: nil)
    detail lendingRates: [ tiered("0.0699", 0, 250_000) ]

    process

    assert_equal 6.99, @loan.reload.interest_rate.to_f
  end

  test "a variable entry with an unusable rate makes the rate unknown" do
    detail lendingRates: [
      { "rateType" => "VARIABLE", "rate" => "0.0699" },
      { "rateType" => "VARIABLE", "rate" => "abc" }
    ]

    process

    assert_empty schedule, "the remaining entry was taken as agreed while another could not be read"
    assert_equal "Redbark reported an unparseable rate", DebugLogEntry.order(:created_at).last.message,
                 "an unreadable rate was reported as a disagreement between rates"
  end

  # The shape Bankwest reports: one product rate split across two bands.
  test "tiered variable entries that agree are used" do
    detail lendingRate: nil, lendingRates: [
      tiered("0.0693", 0, 420_151.97),
      tiered("0.0693", 420_151.97, 10_000_000_000_000)
    ]

    process

    assert_equal({ "2026-09-21" => BigDecimal("6.93") }, rates)
  end

  test "untiered variable entries that agree are used" do
    detail lendingRates: [
      { "rateType" => "VARIABLE", "rate" => "0.0699" },
      { "rateType" => "VARIABLE", "rate" => "0.0699" }
    ]

    process

    assert_equal({ "2026-09-21" => BigDecimal("6.99") }, rates)
  end

  test "tiered variable entries that disagree record nothing and are logged" do
    detail lendingRates: [
      tiered("0.0699", 0, 250_000),
      tiered("0.0725", 250_000, 10_000_000)
    ]

    assert_difference -> { DebugLogEntry.count }, 1 do
      process
    end

    assert_empty schedule, "a rate that applies to one balance band was recorded as the loan's rate"
    assert_equal "Redbark reported several variable rates; recording none",
                 DebugLogEntry.order(:created_at).last.message
  end

  # An untiered entry applies at any balance, so a tiered entry beside it does
  # not make the rate ambiguous.
  test "an untiered entry wins over a tiered entry at another rate" do
    detail lendingRates: [
      { "rateType" => "VARIABLE", "rate" => "0.0699" },
      tiered("0.0725", 0, 10_000_000)
    ]

    assert_no_difference -> { DebugLogEntry.count } do
      process
    end

    assert_equal({ "2026-09-21" => BigDecimal("6.99") }, rates)
  end

  test "tiered rates that differ only past the stored precision agree" do
    detail lendingRates: [
      tiered("0.069301", 0, 420_151.97),
      tiered("0.069299", 420_151.97, 10_000_000_000_000)
    ]

    process

    assert_equal({ "2026-09-21" => BigDecimal("6.93") }, rates)
  end

  test "a tiered entry with an unusable rate makes the rate unknown" do
    detail lendingRates: [
      tiered("0.0693", 0, 420_151.97),
      tiered("not-a-rate", 420_151.97, 10_000_000_000_000)
    ]

    process

    assert_empty schedule, "a rate one band could not report was recorded as agreed"
  end

  test "agreeing tiered entries on a fixed loan write nothing and are logged" do
    @loan.update!(rate_type: "fixed")
    detail lendingRates: [
      tiered("0.0693", 0, 420_151.97),
      tiered("0.0693", 420_151.97, 10_000_000_000_000)
    ]

    assert_difference -> { DebugLogEntry.count }, 1 do
      process
    end

    @loan.reload
    assert_empty schedule
    assert_equal 6.25, @loan.interest_rate.to_f, "a fixed loan's base rate was overwritten"
    assert_equal "Redbark reported a rate for a fixed loan; recording nothing",
                 DebugLogEntry.order(:created_at).last.message
  end

  # The headline rate is read before any entry.
  test "a headline rate wins over agreeing tiered entries" do
    detail lendingRate: "0.0675", lendingRates: [
      tiered("0.0693", 0, 420_151.97),
      tiered("0.0693", 420_151.97, 10_000_000_000_000)
    ]

    process

    assert_equal({ "2026-09-21" => BigDecimal("6.75") }, rates)
  end

  test "a blank loan takes an agreeing tiered rate as its base rate" do
    @loan.update!(rate_type: nil, interest_rate: nil)
    detail lendingRates: [
      tiered("0.0693", 0, 420_151.97),
      tiered("0.0693", 420_151.97, 10_000_000_000_000)
    ]

    process

    @loan.reload
    assert_equal "variable", @loan.rate_type
    assert_equal 6.93, @loan.interest_rate.to_f
    assert_empty schedule, "a first sighting invented a change that never happened"
  end

  # Rows 12a-c: a loan whose rate was never recorded is not a loan whose rate
  # just moved.
  test "a first sighting sets the base rate and records no change" do
    @loan.update!(interest_rate: nil)
    detail lendingRate: "0.0675"

    process

    @loan.reload
    assert_equal 6.75, @loan.interest_rate.to_f
    assert_empty schedule, "a first sighting invented a change that never happened"
  end

  test "a first sighting leaves a locked base rate untouched" do
    @loan.update!(interest_rate: nil)
    @loan.lock_attr!(:interest_rate)
    detail lendingRate: "0.0675"

    process

    assert_nil @loan.reload.interest_rate
    assert_empty schedule, "a locked blank rate was routed around through the schedule"
  end

  # A refused first sighting is not a stalled loan. The rate is still blank, so
  # the next sync is a first sighting again and retries the base rate -- it
  # must not fall through to recording a change dated on a day nothing moved.
  test "a refused first sighting writes no schedule row and is retried next sync" do
    @loan.update!(interest_rate: nil)
    # Any validation failure refuses the whole save; a future start date is
    # one the model rejects without touching the rate.
    @loan.update_columns(start_date: Date.new(3000, 1, 1))
    detail lendingRate: "0.0675"

    assert_difference -> { DebugLogEntry.count }, 1 do
      process
    end

    assert_nil @loan.reload.interest_rate, "the refused base rate was stored"
    assert_empty schedule, "a refused first sighting was recorded as a change instead"

    # The next sync loads the loan afresh; reloading stands in for that.
    @loan.update_columns(start_date: Date.new(2024, 1, 1))
    @redbark_account.reload
    process

    assert_equal 6.75, @loan.reload.interest_rate.to_f, "the first sighting was not retried"
    assert_empty schedule, "the retried first sighting recorded a change"
  end

  # Row 11.
  test "a blank rate type becomes variable when the bank calls the product variable" do
    @loan.update!(rate_type: nil, interest_rate: nil)
    detail lendingRates: [ { "rateType" => "VARIABLE", "rate" => "0.0699" } ]

    process

    @loan.reload
    assert_equal "variable", @loan.rate_type
    assert_equal 6.99, @loan.interest_rate.to_f
  end

  # Row 17: provenance, so a user can see where a row came from.
  test "a detected change records its provenance as redbark" do
    detail lendingRate: "0.0675"

    process

    enrichment = DataEnrichment.find_by(enrichable: @loan, attribute_name: "variable_rate_schedule")
    assert_not_nil enrichment, "no provenance was recorded for the detected change"
    assert_equal "redbark", enrichment.source
  end

  # Row 8.
  test "loan terms are filled only where blank" do
    @loan.update!(start_date: nil, term_months: nil, initial_balance: nil)
    detail(
      lendingRate: "0.0625",
      loanDetails: {
        "originalStartDate" => "2020-03-15", "loanEndDate" => "2050-03-15",
        "originalLoanAmount" => "512000.00"
      }
    )

    process

    @loan.reload
    assert_equal Date.new(2020, 3, 15), @loan.start_date
    assert_equal 360, @loan.term_months
    assert_equal 512_000, @loan.initial_balance.to_f
  end

  test "loan terms already set are left alone" do
    @loan.update!(start_date: Date.new(2019, 1, 1), term_months: 240, initial_balance: 100)
    detail(
      lendingRate: "0.0625",
      loanDetails: {
        "originalStartDate" => "2020-03-15", "loanEndDate" => "2050-03-15",
        "originalLoanAmount" => "512000.00"
      }
    )

    process

    @loan.reload
    assert_equal Date.new(2019, 1, 1), @loan.start_date
    assert_equal 240, @loan.term_months
    assert_equal 100, @loan.initial_balance.to_f
  end

  # A snapshot this sync did not refresh is a previous answer, not a current
  # one. Acting on it writes last week's rate back over a correction the user
  # has made since -- as though the bank had just reported it.
  test "a snapshot from an earlier sync is not acted on" do
    detail lendingRate: "0.0675", fetched_at: (@as_of - 3).in_time_zone

    process

    assert_empty schedule,
                 "a stale snapshot was recorded as though the bank had just reported it"
  end

  # The boundary, one second wide: a snapshot stamped at 23:59:59 yesterday is
  # a previous sync's answer even though it is barely a moment old. Nothing in
  # the gate measures age -- it asks which sync stored it -- and the same
  # boundary is why RedbarkItem::Syncer now hands one clock to both phases.
  test "a snapshot stamped a second before the sync date is not acted on" do
    detail lendingRate: "0.0675", fetched_at: (@as_of - 1).end_of_day

    process

    assert_empty schedule,
                 "a snapshot from the previous day was treated as this sync's"
  end

  test "a snapshot refreshed today is acted on" do
    detail lendingRate: "0.0675", fetched_at: @as_of.in_time_zone

    process

    assert_equal({ "2026-09-21" => BigDecimal("6.75") }, rates)
  end

  # The syncer dates a sync in the family's zone. A snapshot stamped at 19:00
  # UTC on the 20th was fetched on the 21st in Sydney, so it is this sync's.
  test "a snapshot is judged fresh on the family's calendar" do
    @family.update!(timezone: "Australia/Sydney")
    detail lendingRate: "0.0675", fetched_at: Time.utc(2026, 9, 20, 19, 0, 0)

    process

    assert_equal({ "2026-09-21" => BigDecimal("6.75") }, rates)
  end

  # A bank reporting an end date centuries out is reporting a placeholder. The
  # term is not stored, and the rate still lands.
  test "an implausible term is not stored and does not cost the loan its rate" do
    @loan.update!(start_date: nil, initial_balance: nil, term_months: nil)
    detail(
      lendingRate: "0.0675",
      loanDetails: { "originalStartDate" => "1900-01-01", "loanEndDate" => "3000-01-01" }
    )

    process

    assert_nil @loan.reload.term_months,
               "a term beyond Loan::Simulator::MAX_PERIODS (#{Loan::Simulator::MAX_PERIODS}) was stored"
    assert_equal({ "2026-09-21" => BigDecimal("6.75") }, rates)
  end

  # The longest term the form accepts is kept: the cap is a boundary, not a
  # blanket refusal of long loans.
  test "a term at the form's limit is stored" do
    @loan.update!(start_date: nil, initial_balance: nil, term_months: nil)
    detail(
      lendingRate: "0.0675",
      loanDetails: { "originalStartDate" => "1990-01-01", "loanEndDate" => "2090-01-01" }
    )

    process

    assert_equal Loan::Simulator::MAX_PERIODS, @loan.reload.term_months
  end

  # A term is whole months. An end date before the origination day in its month
  # has not reached the anniversary, so the last month is not complete: counting
  # it overstates the term by one, as Plaid's student loan term does not.
  test "a term stops at the last complete month" do
    @loan.update!(start_date: nil, initial_balance: nil, term_months: nil)
    detail(
      lendingRate: "0.0675",
      loanDetails: { "originalStartDate" => "2024-01-15", "loanEndDate" => "2025-01-10" }
    )

    process

    assert_equal 11, @loan.reload.term_months,
                 "an end date four days short of the anniversary was counted as a full twelfth month"
  end

  test "a term ending on the anniversary day counts that month" do
    @loan.update!(start_date: nil, initial_balance: nil, term_months: nil)
    detail(
      lendingRate: "0.0675",
      loanDetails: { "originalStartDate" => "2024-01-15", "loanEndDate" => "2025-01-15" }
    )

    process

    assert_equal 12, @loan.reload.term_months
  end

  # `Loan#original_balance` reads a zero or negative initial balance as
  # unrecorded and falls back to the first valuation, while the form would still
  # show the stored figure. A principal that is not a positive finite number is
  # not stored at all.
  test "a principal that is not positive is not stored" do
    [ "0", "-400000", "NaN", "Infinity" ].each do |amount|
      @loan.update!(initial_balance: nil)
      detail(lendingRate: "0.0675", loanDetails: { "originalLoanAmount" => amount })

      process

      assert_nil @loan.reload.initial_balance, "an originalLoanAmount of #{amount} was stored as the principal"
    end
  end

  # `enrich_attributes` logs the enrichment inside its transaction and then
  # calls `save`, which returns false on a refusal without rolling back, so the
  # row that says Redbark supplied the value would outlive a loan that rejected
  # it.
  test "a refused write leaves no provenance behind" do
    @loan.update_columns(start_date: nil)
    @account.set_opening_anchor_balance(balance: 400_000, date: Date.new(2024, 1, 1))
    detail(lendingRate: "0.0675", loanDetails: { "originalStartDate" => "3000-01-01" })

    assert_no_difference -> { DataEnrichment.where(enrichable: @loan, attribute_name: "start_date").count } do
      process
    end
  end

  # Terms are applied BEFORE the rate, and `enrich_attributes` leaves a refused
  # value assigned on the loan. A start date in the future is refused by the
  # model, and left assigned it would make the rate write that follows fail
  # for the start date it was still carrying -- the loan would lose a rate
  # change it had every right to. Asserts the rate lands, which is the thing
  # the refusal was taking away.
  test "a start date the model refuses does not cost the loan its rate" do
    @loan.update_columns(start_date: nil)
    # With no start date the model measures a rate change against the account's
    # opening date, which would otherwise be today and refuse the 21st.
    @account.set_opening_anchor_balance(balance: 400_000, date: Date.new(2024, 1, 1))
    detail(lendingRate: "0.0675", loanDetails: { "originalStartDate" => "3000-01-01" })

    process

    assert_nil @loan.reload.start_date, "a start date in the future was stored"
    assert_equal({ "2026-09-21" => BigDecimal("6.75") }, rates,
                 "the rate was refused for the start date the loan was still carrying")
  end

  # The other half: a refusal must not leave its ERRORS behind for the next
  # write to find. `enrich_attributes` returns early WITHOUT saving when every
  # attribute is locked, so the write that follows a refusal never clears them
  # itself -- it reports the previous attribute's errors as its own refusal.
  #
  # The loan here has a LOCKED schedule, so the rate write is a genuine no-op:
  # exactly one thing was refused, so exactly one line belongs in the log.
  test "a refusal does not leave its errors for a locked write to report" do
    @loan.update_columns(start_date: nil)
    @account.set_opening_anchor_balance(balance: 400_000, date: Date.new(2024, 1, 1))
    @loan.lock_attr!(:variable_rate_schedule)
    detail(lendingRate: "0.0675", loanDetails: { "originalStartDate" => "3000-01-01" })

    assert_difference -> { DebugLogEntry.count }, 1 do
      process
    end

    assert_empty schedule, "a locked schedule was written by the provider"
  end

  # The processor reads rates to three decimals. Comparing the four a bank
  # sends against three stored would make an unchanged rate look changed EVERY
  # sync, and the loan would gain a row a day for ever.
  test "a rate with more precision than the loan stores does not re-record every sync" do
    @loan.update!(variable_rate_schedule: { "2026-09-01" => 6.499 })
    detail lendingRate: "0.064994"

    process

    assert_equal [ "2026-09-01" ], schedule.keys,
                 "the same rate was recorded again because it was compared at a precision the loan does not keep"
  end

  # Row 14: an account the provider reported nothing for.
  test "no payload writes nothing and does not raise" do
    @redbark_account.update!(raw_account_details_payload: nil)

    assert_nothing_raised { process }
    assert_empty schedule
  end

  # Row 16: a shape that is neither absent nor an array.
  test "a malformed lendingRates shape writes nothing, does not raise, and is logged" do
    detail lendingRates: "not-an-array"

    assert_difference -> { DebugLogEntry.count }, 1 do
      assert_nothing_raised { process }
    end

    assert_empty schedule
  end

  # Row 15: the model refuses 150%, and the sync survives it.
  test "a rate the model refuses is logged rather than raised" do
    detail lendingRate: "1.5"

    assert_difference -> { DebugLogEntry.count }, 1 do
      assert_nothing_raised { process }
    end

    assert_empty schedule, "a rate outside the valid range was recorded"
  end

  # The boundary of row 15: 100% is the form's own ceiling and is kept; a
  # negative rate is as meaningless as 150%.
  test "a rate at the ceiling is recorded and a negative one is not" do
    detail lendingRate: "1.0"
    process
    assert_equal({ "2026-09-21" => BigDecimal(100) }, rates)

    @loan.update_columns(variable_rate_schedule: {})
    detail lendingRate: "-0.01"
    assert_difference -> { DebugLogEntry.count }, 1 do
      process
    end
    assert_empty schedule
  end

  # The bound is checked on the percentage before it is rounded to three
  # places, which would carry a reading just outside it onto 0 or 100.
  test "a rate just outside the bound is not rounded into it" do
    [ "-0.000004", "1.000004" ].each do |reported|
      @loan.update_columns(variable_rate_schedule: {})
      detail lendingRate: reported
      assert_difference -> { DebugLogEntry.count }, 1, "#{reported} was not logged" do
        process
      end
      assert_empty schedule, "#{reported} was recorded"
    end
  end

  test "a rate just inside the ceiling rounds onto it and is recorded" do
    detail lendingRate: "0.999996"
    process
    assert_equal({ "2026-09-21" => BigDecimal(100) }, rates)
  end

  # Row 9: the detected row reaches the engine, for a cut as well as a rise.
  test "a detected cut re-amortises from the detection date" do
    detail lendingRate: "0.0525"

    process

    events = Loan::RateResolver.for(@loan.reload)
                               .re_amortisation_events(Date.new(2026, 1, 1), Date.new(2027, 1, 1))

    assert_includes events.map { |event| event[:date] }, Date.new(2026, 9, 21),
                    "the detected change did not reach the rate resolver, so nothing re-amortises"
  end

  private
    # Stamped as fetched on the sync's own date, which is what the importer
    # does on a successful refresh. `fetched_at:` lets a test make the snapshot
    # stale on purpose.
    # `in_time_zone`, never `Date#to_time`. `to_time` builds midnight in the
    # SYSTEM zone, which the database stores as UTC and reads back shifted: on
    # a machine at UTC+10, midnight on the 21st comes back as 14:00 on the
    # 20th, `details_fetched_this_sync?` compares the 20th against an `as_of`
    # of the 21st, and every test that expects a write fails -- locally only,
    # while passing on a UTC CI runner.
    def detail(fetched_at: @as_of.in_time_zone, **payload)
      @redbark_account.update!(
        raw_account_details_payload: { "accountId" => @redbark_account.redbark_account_id }.merge(
          payload.transform_keys(&:to_s)
        ),
        account_details_fetched_at: fetched_at
      )
    end

    def process
      RedbarkAccount::LoanDetailsProcessor.new(@redbark_account, as_of: @as_of).process
    end

    # A nil bound is left out of the tier, as a bank omitting it would.
    def tiered(rate, minimum, maximum, unit: nil)
      tier = { "name" => "DEBIT", "minimumValue" => minimum, "maximumValue" => maximum, "unitOfMeasure" => unit }.compact
      { "rateType" => "VARIABLE", "rate" => rate, "tiers" => [ tier ] }
    end

    def schedule
      (@loan.reload.variable_rate_schedule || {}).stringify_keys
    end

    # Assert the VALUE rather than the representation the processor passed in.
    def rates
      schedule.transform_values { |rate| BigDecimal(rate.to_s) }
    end
end
