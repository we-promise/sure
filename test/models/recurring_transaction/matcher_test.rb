require "test_helper"

class RecurringTransaction::MatcherTest < ActiveSupport::TestCase
  Matcher = RecurringTransaction::Matcher

  def setup
    @family = families(:dylan_family)
    @account = accounts(:depository)
    @family.recurring_transactions.destroy_all
    @matcher = Matcher.new(@family)
  end

  # Candidate collection excludes entries that already have a CONFIRMED
  # allocation, not a suggested one, so an unreviewed suggestion leaves its
  # charge eligible. With two series competing for it, a second run could stack
  # a second allocation on the same charge. What stops it is that the first
  # suggestion has already spoken for the entry's whole amount.
  test "repeat runs never stack a second allocation on one charge" do
    create_series(name: "Streaming Service", amount: 15.99, day_offset: 0, dedup_scope: "a")
    create_series(name: "Streaming Service", amount: 15.99, day_offset: 0, dedup_scope: "b")
    entry = create_entry(amount: 15.99, date: Date.current, name: "Streaming Service")

    3.times { Matcher.new(@family).run! }

    allocations = RecurringAllocation.where(entry_id: entry.id)
    assert_equal 1, allocations.count,
      "one charge must not fund two bills just because the first link is unreviewed"
    assert_equal 15.99, allocations.sum(:allocated_amount).to_f
  end

  test "a merchant charge near the expected amount auto-links and settles the bill" do
    # The mission's own example: Comcast expected at $119.99, charged $121.74.
    series = create_series(name: nil, merchant: merchants(:netflix), amount: 119.99, day_offset: 2)
    occurrence = first_occurrence(series)
    entry = create_entry(amount: 121.74, date: Date.current, merchant: merchants(:netflix))

    assert_equal 1, @matcher.run!

    allocation = occurrence.allocations.sole
    assert allocation.allocation_confirmed?
    assert allocation.from_auto_matched?
    assert_equal entry.id, allocation.entry_id
    assert_operator allocation.match_confidence, :>=, 0.85
    assert allocation.match_signals.key?("merchant")
    assert occurrence.reload.paid?, "single in-tolerance charge IS the bill"
  end

  # The add-bill dialog names a bill after the transaction's merchant, while
  # the bank's own text on the charge reads differently.
  test "a bill named after the merchant links a charge whose bank text differs" do
    series = create_series(name: "Netflix", amount: 15.99, day_offset: 0)
    occurrence = first_occurrence(series)
    entry = create_entry(amount: 15.99, date: Date.current, name: "NETFLIX.COM 866-579-7172 CA", merchant: merchants(:netflix))

    assert_equal series, RecurringTransaction.covering(entry), "the dialog already says this bill covers the charge"
    assert_equal 1, @matcher.run!

    allocation = occurrence.allocations.sole
    assert allocation.allocation_confirmed?
    assert_equal entry.id, allocation.entry_id
    assert allocation.match_signals.key?("name")
    assert occurrence.reload.paid?
  end

  test "a named bill ignores a charge when neither its bank text nor its merchant is the bill's name" do
    series = create_series(name: "Netflix", amount: 15.99, day_offset: 0)
    create_entry(amount: 15.99, date: Date.current, name: "AMZN MKTP US", merchant: merchants(:amazon))

    assert_equal 0, @matcher.run!
    assert_empty first_occurrence(series).allocations
  end

  test "a learned bank-text alias does not match a charge by its merchant's name" do
    series = create_series(name: "Rent", amount: 900, day_offset: 0, hints: { "name_aliases" => [ "Amazon" ] })
    entry = create_entry(amount: 900, date: Date.current, name: "AMZN MKTP US", merchant: merchants(:amazon))

    assert_nil RecurringTransaction.covering(entry)
    assert_equal 0, @matcher.run!
    assert_empty first_occurrence(series).allocations
  end

  test "candidate collection looks up no merchant per charge" do
    create_series(name: "Netflix", amount: 15.99, day_offset: 0)
    3.times { |i| create_entry(amount: 15.99, date: Date.current - i, name: "charge #{i}", merchant: merchants(:amazon)) }

    lookups = 0
    count_lookups = ->(*, payload) { lookups += 1 if payload[:sql].match?(/FROM "merchants"/) }
    ActiveSupport::Notifications.subscribed(count_lookups, "sql.active_record") { @matcher.run! }

    assert_equal 1, lookups, "one preload answers every entry in the window"
  end

  test "a weaker match lands in the review queue, not on the bill" do
    # A week overdue, paid today at the edge of the amount band: plausible,
    # not certain.
    series = create_series(name: "CITY WATER", amount: 80, day_offset: -7)
    occurrence = first_occurrence(series)
    create_entry(amount: 85.50, date: Date.current, name: "CITY WATER")

    @matcher.run!

    allocation = occurrence.allocations.sole
    assert allocation.allocation_suggested?
    assert occurrence.reload.scheduled?, "suggestions never move paid state"
  end

  test "two look-alike bills competing for one charge demote to suggestions" do
    twin_a = create_series(name: "GYM", amount: 40, day_offset: -3)
    twin_b = create_series(name: "GYM", amount: 40, day_offset: -3, dedup_scope: "second")
    create_entry(amount: 40, date: Date.current - 3, name: "GYM")

    @matcher.run!

    states = (first_occurrence(twin_a).allocations.to_a +
              first_occurrence(twin_b).allocations.to_a).map(&:state)
    assert_equal [ "suggested" ], states.uniq
    assert_equal 1, states.size, "one entry is proposed once, to the better candidate"
  end

  test "a rejected pair is never suggested again" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: -7)
    occurrence = first_occurrence(series)
    create_entry(amount: 85.50, date: Date.current, name: "CITY WATER")

    @matcher.run!
    suggestion = occurrence.allocations.sole
    RecurringTransaction::Allocator.new(occurrence).reject_suggestion!(suggestion)

    assert_equal 0, @matcher.run!
    assert_equal 0, occurrence.reload.allocations.count
  end

  test "a pending charge is suggested at most, never auto-linked" do
    series = create_series(name: nil, merchant: merchants(:netflix), amount: 119.99, day_offset: 1)
    occurrence = first_occurrence(series)
    create_entry(amount: 119.99, date: Date.current, merchant: merchants(:netflix),
                 extra: { "simplefin" => { "pending" => true } })

    @matcher.run!

    assert occurrence.allocations.sole.allocation_suggested?
  end

  # Splitting a charge excludes the parent so its children are not counted
  # twice, but the parent is still the payment the bank made. Split before the
  # matcher ran, the bill used to stay overdue although it had been paid.
  test "a charge split before matching still settles the bill" do
    series = create_series(name: "MORTGAGE", amount: 1000, day_offset: 0)
    occurrence = first_occurrence(series)
    entry = create_entry(amount: 1000, date: Date.current, name: "MORTGAGE")
    entry.split!([ { name: "Interest", amount: 400 }, { name: "Principal", amount: 600 } ])

    assert_equal 1, @matcher.run!

    allocation = occurrence.allocations.sole
    assert allocation.allocation_confirmed?
    assert_equal entry.id, allocation.entry_id
    assert occurrence.reload.paid?
  end

  # The bank took the money whatever the user does with the parts, and the
  # matcher already settled the bill this way when it ran before the split.
  test "a split charge whose children are all excluded still settles the bill" do
    series = create_series(name: "MORTGAGE", amount: 1000, day_offset: 0)
    occurrence = first_occurrence(series)
    entry = create_entry(amount: 1000, date: Date.current, name: "MORTGAGE")
    entry.split!([ { name: "Interest", amount: 400, excluded: "1" }, { name: "Principal", amount: 600, excluded: "1" } ])
    assert entry.child_entries.all?(&:excluded?)

    assert_equal 1, @matcher.run!

    assert_equal entry.id, occurrence.allocations.sole.entry_id
    assert occurrence.reload.paid?
  end

  # A split parent and its children are the same money. With two bills from
  # one merchant, the parent paying one and a child paying the other would
  # count 20.99 of bills against 15.99 spent.
  test "a charge split before matching pays one bill, never one through the parent and another through a child" do
    subscription = create_series(merchant: merchants(:netflix), amount: 15.99, day_offset: 0)
    add_on = create_series(merchant: merchants(:netflix), amount: 5, day_offset: 0, dedup_scope: "add-on")
    entry = create_entry(amount: 15.99, date: Date.current, merchant: merchants(:netflix))
    entry.split!([ { name: "Add-on", amount: 5 }, { name: "Plan", amount: 10.99 } ])

    @matcher.run!

    assert_equal [ entry.id ], first_occurrence(subscription).allocations.map(&:entry_id),
      "the parent is the bank charge, so on a tie it pays before a child"
    assert_empty first_occurrence(add_on).allocations
  end

  test "a charge split after matching keeps paying only the bill it already paid" do
    subscription = create_series(merchant: merchants(:netflix), amount: 15.99, day_offset: 0)
    add_on = create_series(merchant: merchants(:netflix), amount: 5, day_offset: 0, dedup_scope: "add-on")
    entry = create_entry(amount: 15.99, date: Date.current, merchant: merchants(:netflix))

    @matcher.run!
    entry.split!([ { name: "Add-on", amount: 5 }, { name: "Plan", amount: 10.99 } ])
    Matcher.new(@family).run!

    assert_equal [ entry.id ], first_occurrence(subscription).allocations.map(&:entry_id)
    assert_empty first_occurrence(add_on).allocations
  end

  # The subscription is 16.00, so the parent scores below the exact 5.00 child.
  # Confidence alone would hand the charge to the add-on, where matching
  # before the split pays the subscription.
  test "a split parent pays its bill even when a child outscores it" do
    subscription = create_series(merchant: merchants(:netflix), amount: 16, day_offset: 0)
    add_on = create_series(merchant: merchants(:netflix), amount: 5, day_offset: 0, dedup_scope: "add-on")
    entry = create_entry(amount: 15.99, date: Date.current, merchant: merchants(:netflix))
    entry.split!([ { name: "Add-on", amount: 5 }, { name: "Plan", amount: 10.99 } ])

    @matcher.run!

    assert_equal [ entry.id ], first_occurrence(subscription).allocations.map(&:entry_id)
    assert_empty first_occurrence(add_on).allocations
  end

  # Siblings are different money: each part can pay its own bill.
  test "the parts of a split charge can each pay their own bill" do
    subscription = create_series(merchant: merchants(:netflix), amount: 15.99, day_offset: 0)
    add_on = create_series(merchant: merchants(:netflix), amount: 5, day_offset: 0, dedup_scope: "add-on")
    entry = create_entry(amount: 20.99, date: Date.current, merchant: merchants(:netflix))
    plan, extra = entry.split!([ { name: "Plan", amount: 15.99 }, { name: "Add-on", amount: 5 } ])

    assert_equal 2, @matcher.run!

    assert_equal [ plan.id ], first_occurrence(subscription).allocations.map(&:entry_id)
    assert_equal [ extra.id ], first_occurrence(add_on).allocations.map(&:entry_id)
  end

  test "a charge the user excluded never settles a bill" do
    series = create_series(name: "MORTGAGE", amount: 1000, day_offset: 0)
    occurrence = first_occurrence(series)
    create_entry(amount: 1000, date: Date.current, name: "MORTGAGE").update!(excluded: true)

    assert_equal 0, @matcher.run!
    assert_empty occurrence.allocations
  end

  # The payment review queue is where suggestions land, and income review has
  # no home there: a paycheck is not a bill anyone needs to approve paying.
  test "an income series never suggests, while the same shape on a bill does" do
    income = create_series(name: "ACME PAYROLL", amount: -1840, day_offset: -7, bill_type: "income")
    bill = create_series(name: "CITY WATER", amount: 80, day_offset: -7)
    create_entry(amount: -1900, date: Date.current, name: "ACME PAYROLL")
    create_entry(amount: 85.50, date: Date.current, name: "CITY WATER")

    @matcher.run!

    assert_equal 0, first_occurrence(income).allocations.count,
      "a near-miss deposit must not queue income for payment review"
    assert first_occurrence(bill).allocations.sole.allocation_suggested?,
      "the identical near-miss on a bill still suggests"
  end

  test "an exact income match still auto-links and closes the payday" do
    income = create_series(name: "ACME PAYROLL", amount: -1840, day_offset: 0, bill_type: "income")
    occurrence = first_occurrence(income)
    create_entry(amount: -1840, date: Date.current, name: "ACME PAYROLL")

    assert_equal 1, @matcher.run!

    assert occurrence.allocations.sole.allocation_confirmed?
    assert occurrence.reload.paid?, "the exact tier is what advances the paycheck planner"
  end

  test "weekly windows clamp so one payment cannot satisfy two weeks" do
    series = create_series(name: "CLEANER", amount: 100, day_offset: 0, preset: "weekly")
    occurrences = series.recurring_occurrences.order(:due_on).limit(2).to_a
    entry = create_entry(amount: 100, date: occurrences.first.due_on, name: "CLEANER")

    @matcher.run!

    linked = RecurringAllocation.where(entry: entry)
    assert_equal 1, linked.count
    assert_equal occurrences.first.id, linked.sole.recurring_occurrence_id
  end

  test "an overdue occurrence stays matchable, and a very late payment queues for review" do
    series = create_series(name: "OLD RENT", amount: 500, day_offset: -20)
    occurrence = first_occurrence(series)
    assert_equal :overdue, occurrence.derived_state

    create_entry(amount: 500, date: Date.current, name: "OLD RENT")

    @matcher.run!

    # Three weeks of date distance drags an otherwise perfect match below the
    # auto-link bar on purpose: suggest, never silently guess. One click
    # settles it.
    suggestion = occurrence.allocations.sole
    assert suggestion.allocation_suggested?

    RecurringTransaction::Allocator.new(occurrence).confirm_suggestion!(suggestion)
    assert occurrence.reload.paid?
  end

  test "a months-deep backlog matches each payment to its own occurrence" do
    # The Curbside bug: every overdue occurrence's window reaches today, so
    # without nearest-occurrence assignment each exact payment gains
    # same-series runner-ups and demotes to a discarded suggestion.
    series = create_series(name: "CURBSIDE CUTS & SHAVE", amount: 150, day_offset: -19)
    RecurringTransaction::OccurrenceGenerator.new(series).backfill!(from: Date.current - 100)

    past = series.recurring_occurrences.where("due_on <= ?", Date.current).order(:due_on).to_a
    assert_operator past.size, :>=, 3
    past.each { |occurrence| create_entry(amount: 150, date: occurrence.due_on, name: "CURBSIDE CUTS & SHAVE") }

    @matcher.run_backfill!

    past.each do |occurrence|
      assert occurrence.reload.paid?, "#{occurrence.due_on} must close against its own payment"
      assert_equal occurrence.due_on, occurrence.allocations.sole.paid_on
    end
  end

  # Pausing keeps the open leftover, and a late payment must still reach it:
  # the window of an overdue leftover runs to today, paused or not.
  test "a late payment still matches a paused bill's overdue leftover" do
    series = create_series(name: "POWER CO", amount: 60, day_offset: -20)
    occurrence = first_occurrence(series)
    series.mark_inactive!
    assert_not occurrence.overdue?
    entry = create_entry(amount: 60, date: Date.current, name: "POWER CO")

    @matcher.run!

    assert_equal entry, occurrence.allocations.sole.entry
  end

  test "backfill mode writes confirmed history only, never suggestions" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: -7)
    exact_series = create_series(name: "POWER CO", amount: 60, day_offset: 2)
    create_entry(amount: 85.50, date: Date.current, name: "CITY WATER")
    create_entry(amount: 60, date: Date.current, name: "POWER CO")

    @matcher.run_backfill!

    assert_equal 0, first_occurrence(series).allocations.count
    assert first_occurrence(exact_series).allocations.sole.allocation_confirmed?
  end

  test "repair re-attaches an allocation whose entry was replaced under it" do
    series = create_series(name: "POWER CO", amount: 60, day_offset: 2)
    occurrence = first_occurrence(series)
    original = create_entry(amount: 60, date: Date.current, name: "POWER CO")
    @matcher.run!
    allocation = occurrence.allocations.sole

    original.destroy!
    assert_nil allocation.reload.entry_id

    replacement = create_entry(amount: 60, date: allocation.paid_on, name: "POWER CO POSTED")
    @matcher.repair_orphans!

    assert_equal replacement.id, allocation.reload.entry_id
  end

  test "repair re-attaches a payment the bill knows only by its merchant's name" do
    series = create_series(name: "Netflix", amount: 15.99, day_offset: 0)
    occurrence = first_occurrence(series)
    original = create_entry(amount: 15.99, date: Date.current, name: "CARD 123 NFLX", merchant: merchants(:netflix))
    @matcher.run!
    allocation = occurrence.allocations.sole

    original.destroy!
    assert_nil allocation.reload.entry_id

    replacement = create_entry(amount: 15.99, date: allocation.paid_on, name: "CARD 123 NFLX POSTED", merchant: merchants(:netflix))
    @matcher.repair_orphans!

    assert_equal replacement.id, allocation.reload.entry_id
  end

  test "repair does not re-attach a charge whose merchant is named like a learned alias" do
    series = create_series(name: "Rent", amount: 900, day_offset: 0, hints: { "name_aliases" => [ "Amazon" ] })
    occurrence = first_occurrence(series)
    original = create_entry(amount: 900, date: Date.current, name: "Amazon")
    @matcher.run!
    allocation = occurrence.allocations.sole

    original.destroy!
    create_entry(amount: 900, date: allocation.paid_on, name: "CARD 123 MKTP", merchant: merchants(:amazon))
    @matcher.repair_orphans!

    assert_nil allocation.reload.entry_id
  end

  test "repair leaves a charge naming another bill's reference to that bill" do
    series = create_series(name: "Netflix", amount: 15.99, day_offset: 0)
    other = create_series(name: "Family Plan", amount: 15.99, day_offset: 0, dedup_scope: "sam", hints: { "bank_reference" => "Family Plan Sam" })
    occurrence = first_occurrence(series)
    original = create_entry(amount: 15.99, date: Date.current, name: "CARD 123 NFLX", merchant: merchants(:netflix))
    allocation = occurrence.allocations.create!(
      entry: original, allocated_amount: 15.99, currency: "USD", state: "confirmed", source: "user_confirmed", paid_on: original.date
    )

    original.destroy!
    foreign = create_entry(amount: 15.99, date: allocation.paid_on, name: "CARD 123 NFLX", merchant: merchants(:netflix), notes: "Family Plan Sam")
    @matcher.repair_orphans!

    assert_nil allocation.reload.entry_id

    @matcher.run!

    assert_nil allocation.reload.entry_id
    assert_equal foreign.id, first_occurrence(other).allocations.sole.entry_id
  end

  test "repair gives the replacement transaction the bill's category" do
    category = @family.categories.create!(name: "Utilities", color: "#e99537", lucide_icon: "zap")
    series = create_series(name: "POWER CO", amount: 60, day_offset: 2)
    series.update!(category: category)
    occurrence = series.recurring_occurrences.order(:due_on).first
    original = create_entry(amount: 60, date: Date.current, name: "POWER CO")
    @matcher.run!
    allocation = occurrence.allocations.sole
    original.destroy!

    replacement = create_entry(amount: 60, date: allocation.paid_on, name: "POWER CO POSTED")
    @matcher.repair_orphans!

    assert_equal category, replacement.transaction.reload.category
  end

  test "repair leaves a replacement alone when the person rejected it for the bill" do
    series = create_series(name: "POWER CO", amount: 60, day_offset: 2)
    occurrence = first_occurrence(series)
    original = create_entry(amount: 60, date: Date.current, name: "POWER CO")
    @matcher.run!
    allocation = occurrence.allocations.sole
    original.destroy!

    replacement = create_entry(amount: 60, date: allocation.paid_on, name: "POWER CO POSTED")
    RecurringMatchRejection.create!(recurring_transaction: series, entry: replacement)
    @matcher.repair_orphans!

    assert_nil allocation.reload.entry_id
  end

  test "repair re-attaches a recurring transfer's payment by its account pair, not its name" do
    series = create_series(name: "Payment to Loan", amount: 500, day_offset: 0, destination: accounts(:loan))
    occurrence = first_occurrence(series)
    original = create_transfer(amount: 500, date: Date.current, to: accounts(:loan), name: "LOAN DD 1234")
    @matcher.run!
    allocation = occurrence.allocations.sole

    original.destroy!
    assert_nil allocation.reload.entry_id

    create_transfer(amount: 500, date: allocation.paid_on, to: accounts(:credit_card), name: "LOAN DD 1234")
    replacement = create_transfer(amount: 500, date: allocation.paid_on, to: accounts(:loan), name: "REF 998877")
    Matcher.new(@family).repair_orphans!

    assert_equal replacement.id, allocation.reload.entry_id
  end

  test "candidate collection looks up no transfer per ordinary charge" do
    create_series(name: "Payment to Loan", amount: 500, day_offset: 0, destination: accounts(:loan))
    create_transfer(amount: 500, date: Date.current, to: accounts(:loan))
    3.times { |i| create_entry(amount: 500, date: Date.current - i, name: "charge #{i}") }

    lookups = 0
    count_lookups = ->(*, payload) { lookups += 1 if payload[:sql].match?(/FROM "transfers".*LIMIT/m) }
    ActiveSupport::Notifications.subscribed(count_lookups, "sql.active_record") { @matcher.run! }

    assert_equal 0, lookups, "the batch preload already answers every entry in the window"
  end

  test "manually attaching an alien-named entry teaches an alias" do
    series = create_series(name: "Watson Property", amount: 2150, day_offset: 5)
    occurrence = first_occurrence(series)
    entry = create_entry(amount: 2150, date: Date.current + 4, name: "WPM LLC WEB PMT")

    RecurringTransaction::Allocator.new(occurrence).allocate!(entry: entry)

    assert_includes series.reload.matcher_hints["name_aliases"], "WPM LLC WEB PMT"
  end

  test "a single out-of-band settlement widens the learned tolerance; a partial teaches nothing" do
    series = create_series(name: "POWER CO", amount: 100, day_offset: 5)
    occurrence = first_occurrence(series)
    settlement = create_entry(amount: 118, date: Date.current + 4, name: "POWER CO")
    RecurringTransaction::Allocator.new(occurrence).allocate!(entry: settlement)
    assert_in_delta 18.0, series.reload.matcher_hints["learned_tolerance_pct"], 0.1

    rent = create_series(name: "BIG RENT", amount: 2150, day_offset: 5)
    rent_occurrence = first_occurrence(rent)
    partial = create_entry(amount: 537.50, date: Date.current + 4, name: "BIG RENT")
    RecurringTransaction::Allocator.new(rent_occurrence).allocate!(entry: partial)

    assert_nil rent.reload.matcher_hints["learned_tolerance_pct"],
               "a rent installment is not evidence rent varies"
  end

  test "confirming a suggestion settles the bill" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: -7)
    occurrence = first_occurrence(series)
    create_entry(amount: 85.50, date: Date.current, name: "CITY WATER")
    @matcher.run!

    RecurringTransaction::Allocator.new(occurrence).confirm_suggestion!(occurrence.allocations.sole)

    assert occurrence.reload.paid?
    assert occurrence.allocations.sole.from_user_confirmed?
  end

  # explain is what lets a surface show a person WHY something matched. The
  # payment picker used to rank by amount distance alone and never consult the
  # engine, which is how a Twitch charge could outrank the 7-Eleven charge for
  # a 7-Eleven bill.
  test "explain returns the signals behind a strong match" do
    series = create_series(name: nil, merchant: merchants(:netflix), amount: 15.99, day_offset: 0)
    occurrence = first_occurrence(series)
    entry = create_entry(amount: 15.99, date: occurrence.due_on, merchant: merchants(:netflix))

    explanation = @matcher.explain(occurrence, entry)

    assert_not_nil explanation
    assert_equal 0.40, explanation.signals[:merchant]
    assert_equal 0.30, explanation.signals[:amount], "an exact amount scores the full 0.30"
    assert_equal 0.20, explanation.signals[:date], "landing on the due date scores the full 0.20"
    assert_operator explanation.confidence, :>=, Matcher::EXACT_TIER
  end

  test "explain refuses an entry from another merchant outright" do
    series = create_series(name: nil, merchant: merchants(:netflix), amount: 15.99, day_offset: 0)
    occurrence = first_occurrence(series)
    other = create_entry(amount: 15.99, date: occurrence.due_on, merchant: merchants(:amazon))

    assert_nil @matcher.explain(occurrence, other),
      "a same-amount same-day charge from a different merchant is not a weak match, it is not a match"
  end

  test "explain refuses an entry outside the date window" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0)
    occurrence = first_occurrence(series)
    entry = create_entry(amount: 80, date: occurrence.due_on - 60, name: "CITY WATER")

    assert_nil @matcher.explain(occurrence, entry)
  end

  test "explain refuses an amount outside the tolerance band" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0)
    occurrence = first_occurrence(series)
    entry = create_entry(amount: 400, date: occurrence.due_on, name: "CITY WATER")

    assert_nil @matcher.explain(occurrence, entry),
      "outside tolerance the score is a flat zero, and zero must not reach a picker"
  end


  # Allocations store magnitudes, entries store signs. A magnitude-only lookup
  # never matched a reposted paycheck, so orphaned income stayed orphaned.
  test "repair finds a reposted income entry by its signed amount" do
    series = create_series(name: "PAYCHECK CO", amount: -1840, day_offset: 0, bill_type: "income")
    occurrence = first_occurrence(series)
    original = create_entry(amount: -1840, date: Date.current, name: "PAYCHECK CO")
    @matcher.run!
    allocation = occurrence.allocations.sole

    original.destroy!
    assert_nil allocation.reload.entry_id

    replacement = create_entry(amount: -1840, date: allocation.paid_on, name: "PAYCHECK CO POSTED")
    @matcher.repair_orphans!

    assert_equal replacement.id, allocation.reload.entry_id
  end

  # Same day, same amount, different merchant is a coincidental twin, not the
  # bill's own repost, and attaching it reports the bill paid by a stranger.
  test "repair refuses a same-amount entry that is not the series' identity" do
    series = create_series(name: "POWER CO", amount: 60, day_offset: 0)
    occurrence = first_occurrence(series)
    original = create_entry(amount: 60, date: Date.current, name: "POWER CO")
    @matcher.run!
    allocation = occurrence.allocations.sole

    original.destroy!
    create_entry(amount: 60, date: allocation.paid_on, name: "SUSHI PALACE")

    @matcher.repair_orphans!

    assert_nil allocation.reload.entry_id, "a stranger with the same price is not the bill"
  end

  test "a recurring transfer is paid by the transfer into its destination account" do
    series = create_series(name: "Payment to Loan", amount: 500, day_offset: 0, destination: accounts(:loan))
    occurrence = first_occurrence(series)
    outflow = create_transfer(amount: 500, date: Date.current, to: accounts(:loan))

    assert_equal 1, @matcher.run!

    allocation = occurrence.allocations.sole
    assert allocation.allocation_confirmed?
    assert_equal outflow.id, allocation.entry_id
    assert allocation.match_signals.key?("transfer")
    assert occurrence.reload.paid?
  end

  test "a recurring transfer ignores transfers into another account and plain charges" do
    series = create_series(name: "Payment to Loan", amount: 500, day_offset: 0, destination: accounts(:loan))
    create_transfer(amount: 500, date: Date.current, to: accounts(:credit_card))
    create_entry(amount: 500, date: Date.current, name: "Payment to Loan")

    assert_equal 0, @matcher.run!
    assert_empty series.recurring_occurrences.flat_map(&:allocations)
  end

  test "an ordinary bill never matches a transfer leg, even with the same name" do
    series = create_series(name: "MORTGAGE DD", amount: 500, day_offset: 0)
    create_transfer(amount: 500, date: Date.current, to: accounts(:loan), name: "MORTGAGE DD")

    assert_equal 0, @matcher.run!
    assert_empty series.recurring_occurrences.flat_map(&:allocations)
  end

  test "backfill closes a recurring transfer's past occurrence from its transfer" do
    series = create_series(name: "Payment to Loan", amount: 500, day_offset: -30, destination: accounts(:loan))
    occurrence = first_occurrence(series)
    create_transfer(amount: 500, date: occurrence.due_on, to: accounts(:loan))

    @matcher.run_backfill!

    assert occurrence.reload.paid?
  end

  test "explain scores a recurring transfer's own transfer and refuses others" do
    series = create_series(name: "Payment to Loan", amount: 500, day_offset: 0, destination: accounts(:loan))
    occurrence = first_occurrence(series)
    own = create_transfer(amount: 500, date: Date.current, to: accounts(:loan))
    other = create_transfer(amount: 500, date: Date.current, to: accounts(:credit_card))

    explanation = Matcher.new(@family).explain(occurrence, own)
    assert_operator explanation.confidence, :>=, Matcher::EXACT_TIER
    assert explanation.signals.key?(:transfer)
    assert_nil Matcher.new(@family).explain(occurrence, other)
  end

  # An ended series (a deleted or dismissed bill) is a tombstone, as for the
  # Allocator: the payments it holds stay with it as history, but they can be
  # linked again by an active series.
  test "an active transfer series links the payments an ended detected twin holds" do
    ended = create_series(name: "Allowance", amount: 250, day_offset: -10, destination: accounts(:loan), bill_type: "transfer", dedup_scope: "detected")
    active = create_series(name: "Allowance", amount: 250, day_offset: -10, destination: accounts(:loan), bill_type: "transfer", dedup_scope: "manual")
    [ ended, active ].each { |series| RecurringTransaction::OccurrenceGenerator.new(series).backfill!(from: Date.current - 130) }
    cycles = ended.recurring_occurrences.order(:due_on).first(3)
    entries = cycles.map { |cycle| create_transfer(amount: 250, date: cycle.due_on, to: accounts(:loan)) }
    held = entries.zip(cycles).map do |entry, cycle|
      RecurringTransaction::Allocator.new(cycle).allocate_matched!(entry: entry, state: "confirmed", confidence: 1, signals: { transfer: true })
    end
    ended.update_columns(status: "ended")

    @matcher.run_backfill!

    assert_equal entries.map(&:id).sort, RecurringAllocation.joins(:recurring_occurrence)
                                                            .where(recurring_occurrences: { recurring_transaction_id: active.id }).pluck(:entry_id).sort
    assert_equal held.map(&:id).sort, RecurringAllocation.joins(:recurring_occurrence)
                                                         .where(recurring_occurrences: { recurring_transaction_id: ended.id }).pluck(:id).sort
  end

  test "linking from an ended series is idempotent" do
    ended = create_series(name: "CITY WATER", amount: 80, day_offset: -10, dedup_scope: "old")
    active = create_series(name: "CITY WATER", amount: 80, day_offset: -10, dedup_scope: "new")
    [ ended, active ].each { |series| RecurringTransaction::OccurrenceGenerator.new(series).backfill!(from: Date.current - 100) }
    cycle = ended.recurring_occurrences.order(:due_on).first
    entry = create_entry(amount: 80, date: cycle.due_on, name: "CITY WATER")
    RecurringTransaction::Allocator.new(cycle).allocate_matched!(entry: entry, state: "confirmed", confidence: 1, signals: { name: true })
    ended.update_columns(status: "ended")

    @matcher.run_backfill!
    state = RecurringAllocation.order(:id).pluck(:entry_id, :recurring_occurrence_id, :state)
    Matcher.new(@family).run_backfill!

    assert_equal state, RecurringAllocation.order(:id).pluck(:entry_id, :recurring_occurrence_id, :state)
    assert_equal [ ended.id, active.id ].sort, RecurringAllocation.where(entry_id: entry.id).map { |a| a.recurring_occurrence.recurring_transaction_id }.sort
  end

  test "a live run links a payment an ended duplicate holds to the active bill" do
    ended = create_series(name: "CITY WATER", amount: 80, day_offset: -10, dedup_scope: "old")
    active = create_series(name: "CITY WATER", amount: 80, day_offset: -10, dedup_scope: "new")
    [ ended, active ].each { |series| RecurringTransaction::OccurrenceGenerator.new(series).backfill!(from: Date.current - 40) }
    cycle = ended.recurring_occurrences.where(due_on: ..Date.current).order(:due_on).last
    entry = create_entry(amount: 80, date: cycle.due_on, name: "CITY WATER")
    RecurringTransaction::Allocator.new(cycle).allocate_matched!(entry: entry, state: "confirmed", confidence: 1, signals: { name: true })
    ended.update_columns(status: "ended")

    @matcher.run!

    assert RecurringAllocation.joins(:recurring_occurrence)
                              .exists?(entry_id: entry.id, recurring_occurrences: { recurring_transaction_id: active.id })
  end

  test "an ended series' own open cycles do not make a payment ambiguous for the active twin" do
    ended = create_series(name: "CITY WATER", amount: 80, day_offset: -10, dedup_scope: "old")
    active = create_series(name: "CITY WATER", amount: 80, day_offset: -10, dedup_scope: "new")
    [ ended, active ].each { |series| RecurringTransaction::OccurrenceGenerator.new(series).backfill!(from: Date.current - 40) }
    cycle = active.recurring_occurrences.order(:due_on).first
    entry = create_entry(amount: 80, date: cycle.due_on, name: "CITY WATER")
    ended.update_columns(status: "ended")

    @matcher.run_backfill!

    assert_equal cycle.id, RecurringAllocation.find_by!(entry_id: entry.id).recurring_occurrence_id
  end

  test "an ended series keeps its allocation when no active series matches the payment" do
    ended = create_series(name: "CITY WATER", amount: 80, day_offset: -10)
    RecurringTransaction::OccurrenceGenerator.new(ended).backfill!(from: Date.current - 100)
    cycle = ended.recurring_occurrences.order(:due_on).first
    entry = create_entry(amount: 80, date: cycle.due_on, name: "CITY WATER")
    allocation = RecurringTransaction::Allocator.new(cycle).allocate_matched!(entry: entry, state: "confirmed", confidence: 1, signals: { name: true })
    ended.update_columns(status: "ended")

    @matcher.run_backfill!

    assert RecurringAllocation.exists?(allocation.id)
  end

  test "a person's own link on an ended series is never removed" do
    ended = create_series(name: "CITY WATER", amount: 80, day_offset: -10, dedup_scope: "old")
    create_series(name: "CITY WATER", amount: 80, day_offset: -10, dedup_scope: "new")
    RecurringTransaction::OccurrenceGenerator.new(ended).backfill!(from: Date.current - 100)
    cycle = ended.recurring_occurrences.order(:due_on).first
    entry = create_entry(amount: 80, date: cycle.due_on, name: "CITY WATER")
    chosen = cycle.allocations.create!(entry: entry, allocated_amount: 80, currency: "USD", state: "confirmed", source: "user_confirmed", paid_on: entry.date)
    ended.update_columns(status: "ended")

    @matcher.run_backfill!

    assert RecurringAllocation.exists?(chosen.id)
  end

  test "an active series the person rejected for a payment does not take it from an ended one" do
    ended = create_series(name: "CITY WATER", amount: 80, day_offset: -10, dedup_scope: "old")
    active = create_series(name: "CITY WATER", amount: 80, day_offset: -10, dedup_scope: "new")
    RecurringTransaction::OccurrenceGenerator.new(ended).backfill!(from: Date.current - 100)
    RecurringTransaction::OccurrenceGenerator.new(active).backfill!(from: Date.current - 100)
    cycle = ended.recurring_occurrences.order(:due_on).first
    entry = create_entry(amount: 80, date: cycle.due_on, name: "CITY WATER")
    allocation = RecurringTransaction::Allocator.new(cycle).allocate_matched!(entry: entry, state: "confirmed", confidence: 1, signals: { name: true })
    RecurringMatchRejection.create!(recurring_transaction: active, entry: entry)
    ended.update_columns(status: "ended")

    @matcher.run_backfill!

    assert_equal [ allocation.id ], RecurringAllocation.where(entry_id: entry.id).pluck(:id)
  end

  test "a paused series still takes a late payment into its open cycle" do
    paused = create_series(name: "CITY WATER", amount: 80, day_offset: -10)
    RecurringTransaction::OccurrenceGenerator.new(paused).backfill!(from: Date.current - 40)
    cycle = paused.recurring_occurrences.order(:due_on).first
    entry = create_entry(amount: 80, date: cycle.due_on, name: "CITY WATER")
    paused.update_columns(status: "paused")

    @matcher.run_backfill!

    assert_equal cycle.id, RecurringAllocation.find_by!(entry_id: entry.id).recurring_occurrence_id
  end

  # --- Bank reference (Verwendungszweck) -------------------------------------

  test "a bank reference lets a variable bill link although the amount is outside tolerance" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    occurrence = series.recurring_occurrences.order(:due_on).first
    entry = create_entry(amount: 130, date: Date.current, name: "CITY WATER", notes: "VN 4711 Abschlag Nov, IBAN DE02 1234")

    assert_equal 1, @matcher.run!

    allocation = occurrence.allocations.sole
    assert_equal entry.id, allocation.entry_id
    assert allocation.allocation_confirmed?
    assert_equal "VN 4711", allocation.match_signals["reference"],
      "only the matched reference is stored"
    assert_not_includes allocation.match_signals.to_json, "IBAN",
      "the third-party note itself is never persisted"
  end

  test "the same variable payment without a reference stays unmatched" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0)
    create_entry(amount: 130, date: Date.current, name: "CITY WATER", notes: "VN 4711 Abschlag")

    assert_equal 0, @matcher.run!
    assert_equal 0, series.recurring_occurrences.order(:due_on).first.allocations.count
  end

  test "a reference payment settles its cycle at half the expected figure, showing the real amount paid" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    occurrence = series.recurring_occurrences.order(:due_on).first
    half = create_entry(amount: 40, date: Date.current, name: "CITY WATER", notes: "VN 4711")

    assert_equal 1, @matcher.run!

    allocation = occurrence.allocations.sole
    assert_equal half.id, allocation.entry_id
    assert allocation.allocation_confirmed?
    assert_equal 40, allocation.allocated_amount.to_f
    assert occurrence.reload.paid?, "the reference says this is the cycle's payment, whatever it amounted to"
  end

  test "a reference payment of three times the expected figure is allocated whole and settles the cycle" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    occurrence = series.recurring_occurrences.order(:due_on).first
    entry = create_entry(amount: 240, date: Date.current, name: "CITY WATER", notes: "VN 4711")

    assert_equal 1, @matcher.run!

    allocation = occurrence.allocations.sole
    assert_equal 240, allocation.allocated_amount.to_f, "the real paid amount, not what the cycle still needed"
    assert occurrence.reload.paid?
    assert_equal 0, @matcher.run!, "a second run neither stacks nor raises on the used-up entry"
    assert_equal entry.id, occurrence.allocations.sole.entry_id
  end

  test "a series without a reference still needs a payment within tolerance to settle its cycle" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0)
    occurrence = series.recurring_occurrences.order(:due_on).first
    create_entry(amount: 81, date: Date.current, name: "CITY WATER")
    @matcher.run!
    assert occurrence.reload.paid?

    other = create_series(name: "POWER CO", amount: 100, day_offset: 0)
    other_occurrence = other.recurring_occurrences.order(:due_on).first
    create_entry(amount: 60, date: Date.current, name: "POWER CO")
    @matcher.run!
    assert_equal 0, other_occurrence.reload.allocations.count, "amount outside tolerance never matches without a reference"
  end

  test "a reference match with an off amount is only a suggestion for a pending charge" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    create_entry(amount: 130, date: Date.current, name: "CITY WATER", notes: "VN 4711",
                 extra: { "simplefin" => { "pending" => true } })

    @matcher.run!

    assert series.recurring_occurrences.order(:due_on).first.allocations.sole.allocation_suggested?
  end

  test "reference matching ignores case and runs of whitespace" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0, hints: { "bank_reference" => "vn   4711" })
    create_entry(amount: 130, date: Date.current, name: "CITY WATER", notes: "Abschlag VN\n4711 Nov")

    assert_equal 1, @matcher.run!
    assert series.recurring_occurrences.order(:due_on).first.allocations.sole.match_signals.key?("reference")
  end

  test "a note naming the reference on another account cannot pull in a foreign charge" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    accounts(:credit_card).entries.create!(
      date: Date.current, amount: 130, currency: "USD", name: "CITY WATER", notes: "VN 4711",
      entryable: Transaction.new
    )

    assert_equal 0, @matcher.run!
    assert_equal 0, series.recurring_occurrences.order(:due_on).first.allocations.count
  end

  test "an absent note or reference changes no score" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    occurrence = series.recurring_occurrences.order(:due_on).first
    plain = create_entry(amount: 80, date: Date.current, name: "CITY WATER")
    other_note = create_entry(amount: 80, date: Date.current, name: "CITY WATER", notes: "something else")

    baseline = @matcher.explain(occurrence, plain)
    assert_equal baseline.confidence, @matcher.explain(occurrence, other_note).confidence
    assert_not baseline.signals.key?(:reference)
  end

  test "a reference match breaks a tie between two otherwise identical bills" do
    first = create_series(name: "GYM", amount: 40, day_offset: 0, dedup_scope: "a", hints: { "bank_reference" => "KV-111" })
    second = create_series(name: "GYM", amount: 40, day_offset: 0, dedup_scope: "b", hints: { "bank_reference" => "KV-222" })
    entry = create_entry(amount: 40, date: Date.current, name: "GYM", notes: "KV-222 membership")

    assert_equal 1, @matcher.run!

    assert_equal 0, first.recurring_occurrences.order(:due_on).first.allocations.count
    allocation = second.recurring_occurrences.order(:due_on).first.allocations.sole
    assert_equal entry.id, allocation.entry_id
    assert allocation.allocation_confirmed?
  end

  test "a note naming another series' reference on the same account excludes this series" do
    mine = create_series(name: "GYM", amount: 40, day_offset: 0, dedup_scope: "a", hints: { "bank_reference" => "KV-111" })
    create_series(name: "GYM", amount: 40, day_offset: 0, dedup_scope: "b", hints: { "bank_reference" => "KV-222" })
    entry = create_entry(amount: 40, date: Date.current, name: "GYM", notes: "KV-222")

    assert_nil @matcher.explain(mine.recurring_occurrences.order(:due_on).first, entry)
  end

  test "a reference match is exact tier even with a far-off amount and signals the deviation" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    entry = create_entry(amount: 400, date: Date.current - 1, name: "CITY WATER", notes: "VN 4711")

    explanation = @matcher.explain(series.recurring_occurrences.order(:due_on).first, entry)

    assert_operator explanation.confidence, :>=, Matcher::EXACT_TIER
    assert_equal "VN 4711", explanation.signals[:reference]
    assert_equal 0.0, explanation.signals[:amount]
  end

  test "a second reference payment in the same cycle is linked as an extra payment on that occurrence" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    occurrence = series.recurring_occurrences.order(:due_on).first
    first = create_entry(amount: 80, date: Date.current, name: "CITY WATER", notes: "VN 4711")
    second = create_entry(amount: 95, date: Date.current - 1, name: "CITY WATER", notes: "VN 4711")

    assert_equal 2, @matcher.run!

    assert_equal [ first.id, second.id ].sort, occurrence.allocations.pluck(:entry_id).sort
    assert occurrence.reload.paid?
    assert_equal 0, Matcher.new(@family).run!, "no duplicate links on rerun"
    assert_equal 2, occurrence.allocations.count
  end

  test "a reference payment arriving after the cycle was paid is linked on a later run" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    occurrence = series.recurring_occurrences.order(:due_on).first
    create_entry(amount: 80, date: Date.current, name: "CITY WATER", notes: "VN 4711")
    @matcher.run!
    assert occurrence.reload.paid?

    later = create_entry(amount: 70, date: Date.current, name: "CITY WATER", notes: "VN 4711 Nachzahlung")
    assert_equal 1, Matcher.new(@family).run!

    assert_equal 2, occurrence.allocations.count
    assert_includes occurrence.allocations.pluck(:entry_id), later.id
    assert_equal 0, Matcher.new(@family).run!
  end

  test "a run closes an occurrence whose reference allocation was linked before the settle rule existed" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    occurrence = series.recurring_occurrences.order(:due_on).first
    create_entry(amount: 60, date: Date.current, name: "CITY WATER", notes: "VN 4711")
    @matcher.run!
    occurrence.reload.reopen!
    assert occurrence.reload.scheduled?

    assert_equal 0, Matcher.new(@family).run_backfill!

    assert occurrence.reload.paid?, "the existing reference allocation settles the cycle on the next run"
    assert_equal 60, occurrence.allocations.sole.allocated_amount.to_f
  end

  test "a stale suggestion for a reference payment is confirmed instead of blocking the link" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    occurrence = series.recurring_occurrences.order(:due_on).first
    entry = create_entry(amount: 70, date: Date.current, name: "CITY WATER", notes: "VN 4711")
    occurrence.allocations.create!(entry: entry, allocated_amount: 70, currency: "USD", source_amount: 70, source_currency: "USD",
                                   state: "suggested", source: "auto_matched", match_confidence: 0.7, match_signals: {}, paid_on: entry.date)

    assert_equal 1, Matcher.new(@family).run_backfill!

    allocation = occurrence.allocations.sole
    assert allocation.allocation_confirmed?
    assert occurrence.reload.paid?
  end

  test "a stale suggestion on another occurrence does not use up the entry the reference now links" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    occurrence = series.recurring_occurrences.order(:due_on).first
    other = series.recurring_occurrences.order(:due_on).second
    assert other, "a later cycle exists"
    entry = create_entry(amount: 70, date: Date.current, name: "CITY WATER", notes: "VN 4711")
    other.allocations.create!(entry: entry, allocated_amount: 70, currency: "USD", source_amount: 70, source_currency: "USD",
                              state: "suggested", source: "auto_matched", match_confidence: 0.7, match_signals: {}, paid_on: entry.date)

    assert_equal 1, Matcher.new(@family).run_backfill!

    assert_equal [ occurrence.id ], RecurringAllocation.where(entry_id: entry.id).pluck(:recurring_occurrence_id)
    assert RecurringAllocation.find_by!(entry_id: entry.id).allocation_confirmed?
  end


  test "a paid occurrence takes no extra payment without the reference" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    occurrence = series.recurring_occurrences.order(:due_on).first
    create_entry(amount: 80, date: Date.current, name: "CITY WATER", notes: "VN 4711")
    @matcher.run!

    create_entry(amount: 80, date: Date.current, name: "CITY WATER", notes: "no reference")

    assert_equal 0, Matcher.new(@family).run!
    assert_equal 1, occurrence.allocations.count
  end

  test "a reference payment links regardless of the date window: three days before the due date" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 3, hints: { "bank_reference" => "VN 4711" })
    occurrence = series.recurring_occurrences.order(:due_on).first
    entry = create_entry(amount: 80, date: Date.current, name: "CITY WATER", notes: "VN 4711")

    assert_equal 1, @matcher.run!

    assert_equal entry.id, occurrence.allocations.sole.entry_id
    assert occurrence.reload.paid?
  end

  test "without the reference the same early payment stays outside the window" do
    create_series(name: "CITY WATER", amount: 80, day_offset: 3)
    create_entry(amount: 80, date: Date.current, name: "CITY WATER", notes: "no reference")

    assert_equal 0, @matcher.run!
  end

  test "a reference payment goes to the nearest occurrence by due date, whatever the distance" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    occurrences = series.recurring_occurrences.order(:due_on).to_a
    later = occurrences.second
    assert later, "a later cycle exists"
    entry = create_entry(amount: 80, date: later.due_on - 11, name: "CITY WATER", notes: "VN 4711")

    Matcher.new(@family).run_backfill!

    assert_equal later.id, RecurringAllocation.find_by!(entry_id: entry.id).recurring_occurrence_id
  end

  # The reference only says which bill; the month is date arithmetic. A payment
  # that arrives late goes to the oldest open overdue cycle inside the matching
  # window, even when the next cycle is nearer by due date.
  test "a late reference payment settles the oldest open overdue cycle, not the nearer next one" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: -45, hints: { "bank_reference" => "VN 4711" })
    RecurringTransaction::OccurrenceGenerator.new(series).backfill!(from: Date.current - 100)
    overdue, following = series.recurring_occurrences.order(:due_on).select(&:scheduled?).first(2)
    entry = create_entry(amount: 80, date: overdue.due_on + 20, name: "CITY WATER", notes: "VN 4711")
    assert_operator (following.due_on - entry.date).to_i, :<, 20, "the next cycle is the nearer one"

    Matcher.new(@family).run_backfill!

    assert_equal overdue.id, RecurringAllocation.find_by!(entry_id: entry.id).recurring_occurrence_id
    assert overdue.reload.paid?
    assert following.reload.scheduled?
  end

  test "the same late payment without the reference still goes to the nearest cycle in its window" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: -45)
    RecurringTransaction::OccurrenceGenerator.new(series).backfill!(from: Date.current - 100)
    overdue, following = series.recurring_occurrences.order(:due_on).select(&:scheduled?).first(2)
    entry = create_entry(amount: 80, date: overdue.due_on + 20, name: "CITY WATER")

    Matcher.new(@family).run!

    allocation = RecurringAllocation.find_by!(entry_id: entry.id)
    assert_equal overdue.id, allocation.recurring_occurrence_id
    assert following.reload.scheduled?
  end

  test "a run re-homes a late reference payment confirmed on the next cycle to the overdue one" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: -45, hints: { "bank_reference" => "VN 4711" })
    RecurringTransaction::OccurrenceGenerator.new(series).backfill!(from: Date.current - 100)
    overdue, following = series.recurring_occurrences.order(:due_on).select(&:scheduled?).first(2)
    entry = create_entry(amount: 80, date: overdue.due_on + 20, name: "CITY WATER", notes: "VN 4711")
    stale = RecurringTransaction::Allocator.new(following).allocate_matched!(entry: entry, state: "confirmed", confidence: 1, signals: { reference: "VN 4711" })

    Matcher.new(@family).run_backfill!

    assert_equal overdue.id, stale.reload.recurring_occurrence_id
    assert overdue.reload.paid?
    assert following.reload.scheduled?
  end

  test "a tie between a paid and an open occurrence goes to the open one" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: -10, hints: { "bank_reference" => "VN 4711" })
    RecurringTransaction::OccurrenceGenerator.new(series).backfill!(from: Date.current - 100)
    first, second = series.recurring_occurrences.order(:due_on).first(2)
    create_entry(amount: 80, date: first.due_on, name: "CITY WATER", notes: "VN 4711")
    @matcher.run!
    assert first.reload.paid?
    midpoint = first.due_on + ((second.due_on - first.due_on).to_i / 2)
    entry = create_entry(amount: 80, date: midpoint, name: "CITY WATER", notes: "VN 4711")
    tie = (entry.date - first.due_on).to_i == (second.due_on - entry.date).to_i

    Matcher.new(@family).run!

    expected = tie ? second : (entry.date - first.due_on).to_i < (second.due_on - entry.date).to_i ? first : second
    assert_equal expected.id, RecurringAllocation.find_by!(entry_id: entry.id).recurring_occurrence_id
  end

  test "a reference payment long before the series' first cycle is left alone without error" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    old = create_entry(amount: 80, date: Date.current - 400, name: "CITY WATER", notes: "VN 4711")

    assert_equal 0, Matcher.new(@family).run_backfill!
    assert_equal 0, RecurringAllocation.where(entry_id: old.id).count
    assert_operator series.recurring_occurrences.count, :>, 0
  end

  test "a reference payment within a cycle before the series' first cycle attaches to that first cycle" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    first = series.recurring_occurrences.order(:due_on).first
    entry = create_entry(amount: 80, date: first.due_on - 20, name: "CITY WATER", notes: "VN 4711")

    assert_equal 1, Matcher.new(@family).run_backfill!
    assert_equal first.id, RecurringAllocation.find_by!(entry_id: entry.id).recurring_occurrence_id
  end

  test "a reference payment the person unlinked is not linked again by the next run" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    first = series.recurring_occurrences.order(:due_on).first
    entry = create_entry(amount: 80, date: first.due_on - 20, name: "CITY WATER", notes: "VN 4711")
    assert_equal 1, @matcher.run!
    allocation = RecurringAllocation.find_by!(entry_id: entry.id)

    RecurringTransaction::Allocator.new(allocation.recurring_occurrence).unallocate!(allocation, reject: true)

    assert_equal 0, @matcher.run!
    assert_nil RecurringAllocation.find_by(entry_id: entry.id)
  end

  test "a rejection recorded while a run is underway still keeps the payment off the bill" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    first = series.recurring_occurrences.order(:due_on).first
    entry = create_entry(amount: 80, date: first.due_on - 20, name: "CITY WATER", notes: "VN 4711")
    RecurringMatchRejection.create!(recurring_transaction: series, entry: entry)
    # The run read its rejections before this one was recorded.
    @matcher.stubs(:rejected_pairs).returns(Set.new)

    assert_equal 0, @matcher.run!
    assert_nil RecurringAllocation.find_by(entry_id: entry.id)
  end

  test "an unlinked payment attached again by hand stays attached after the next run" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    first = series.recurring_occurrences.order(:due_on).first
    entry = create_entry(amount: 80, date: first.due_on - 20, name: "CITY WATER", notes: "VN 4711")
    @matcher.run!
    allocation = RecurringAllocation.find_by!(entry_id: entry.id)
    RecurringTransaction::Allocator.new(first).unallocate!(allocation, reject: true)

    manual = RecurringTransaction::Allocator.new(first).allocate!(entry: entry)
    @matcher.run!

    assert RecurringAllocation.exists?(manual.id)
    assert_equal [ manual.id ], RecurringAllocation.where(entry_id: entry.id).pluck(:id)
  end

  test "a payment released without a rejection is linked again by the next run" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    first = series.recurring_occurrences.order(:due_on).first
    entry = create_entry(amount: 80, date: first.due_on - 20, name: "CITY WATER", notes: "VN 4711")
    @matcher.run!
    allocation = RecurringAllocation.find_by!(entry_id: entry.id)

    RecurringTransaction::Allocator.new(allocation.recurring_occurrence).unallocate!(allocation)

    assert_equal 1, @matcher.run!
    assert RecurringAllocation.exists?(entry_id: entry.id)
  end

  # Earlier builds paired a payment with a farther cycle when the nearest one
  # was taken; those confirmed allocations are re-homed to the nearest cycle.
  test "a run re-homes an auto-created reference allocation to the nearest cycle and swaps the cycles' states" do
    series = create_series(name: "Home Loan", amount: 1200.00, day_offset: -40, hints: { "bank_reference" => "REF 123 456" })
    RecurringTransaction::OccurrenceGenerator.new(series).backfill!(from: Date.current - 140)
    cycles = series.recurring_occurrences.order(:due_on).to_a
    old_cycle = cycles.first
    near = cycles.find { |cycle| cycle.due_on >= Date.current - 40 } || cycles.last
    (cycles - [ old_cycle, near ]).each { |cycle| cycle.close!("skipped", source: "user") }
    entry = create_entry(amount: 1200.00, date: near.due_on - 3, name: "Example Bank", notes: "REF 123 456 Rate")
    stale = RecurringTransaction::Allocator.new(old_cycle).allocate_matched!(entry: entry, state: "confirmed", confidence: 1, signals: { reference: "REF 123 456" })
    assert old_cycle.reload.paid?

    @matcher.run_backfill!

    assert_equal near.id, stale.reload.recurring_occurrence_id, "moved to the nearest cycle"
    assert_equal 1, RecurringAllocation.where(entry_id: entry.id).count
    assert near.reload.paid?
    assert old_cycle.reload.scheduled?, "the cycle it was wrongly settling is open again"
  end

  # Two bills for the same payee and amount told apart only by their references:
  # a confirmed name-identity allocation of one bill sitting on a payment that
  # carries the other bill's reference is released so the right bill can link it.
  test "a run releases a confirmed auto allocation whose note names another bill's reference and the other bill links it" do
    alex = create_series(name: "Lens Plan", amount: 20.90, day_offset: -10, hints: { "bank_reference" => "Lens Plan Alex" })
    sam = create_series(name: "Lens Plan", amount: 20.90, day_offset: -10, dedup_scope: "sam", hints: { "bank_reference" => "Lens Plan Sam" })
    [ alex, sam ].each { |series| RecurringTransaction::OccurrenceGenerator.new(series).backfill!(from: Date.current - 100) }
    month = alex.recurring_occurrences.where(due_on: ..Date.current).order(:due_on).last
    own = create_entry(amount: 20.90, date: month.due_on, name: "Lens Shop", notes: "Lens Plan Alex")
    foreign = create_entry(amount: 20.90, date: month.due_on, name: "Lens Shop", notes: "Lens Plan Sam")
    allocator = RecurringTransaction::Allocator.new(month)
    allocator.allocate_matched!(entry: own, state: "confirmed", confidence: 1, signals: { reference: "Lens Plan Alex" })
    allocator.allocate_matched!(entry: foreign, state: "confirmed", confidence: 1, signals: { name: true })

    @matcher.run_backfill!

    assert_equal [ own.id ], alex.recurring_occurrences.flat_map { |cycle| cycle.allocations.pluck(:entry_id) }
    assert_equal [ foreign.id ], sam.recurring_occurrences.flat_map { |cycle| cycle.allocations.pluck(:entry_id) }
    assert sam.recurring_occurrences.where(due_on: ..Date.current).order(:due_on).last.reload.paid?
  end

  test "releasing foreign-reference allocations is idempotent" do
    alex = create_series(name: "Lens Plan", amount: 20.90, day_offset: -10, hints: { "bank_reference" => "Lens Plan Alex" })
    sam = create_series(name: "Lens Plan", amount: 20.90, day_offset: -10, dedup_scope: "sam", hints: { "bank_reference" => "Lens Plan Sam" })
    [ alex, sam ].each { |series| RecurringTransaction::OccurrenceGenerator.new(series).backfill!(from: Date.current - 100) }
    month = alex.recurring_occurrences.order(:due_on).first
    foreign = create_entry(amount: 20.90, date: month.due_on, name: "Lens Shop", notes: "Lens Plan Sam")
    RecurringTransaction::Allocator.new(month).allocate_matched!(entry: foreign, state: "confirmed", confidence: 1, signals: { name: true })

    @matcher.run_backfill!
    state = RecurringAllocation.order(:id).pluck(:entry_id, :recurring_occurrence_id, :state)
    Matcher.new(@family).run_backfill!

    assert_equal state, RecurringAllocation.order(:id).pluck(:entry_id, :recurring_occurrence_id, :state)
  end

  test "a person's own choice is never released for naming another bill's reference" do
    alex = create_series(name: "Lens Plan", amount: 20.90, day_offset: -10, hints: { "bank_reference" => "Lens Plan Alex" })
    create_series(name: "Lens Plan", amount: 20.90, day_offset: -10, dedup_scope: "sam", hints: { "bank_reference" => "Lens Plan Sam" })
    month = RecurringTransaction::OccurrenceGenerator.new(alex).backfill!(from: Date.current - 100) && alex.recurring_occurrences.order(:due_on).first
    entry = create_entry(amount: 20.90, date: month.due_on, name: "Lens Shop", notes: "Lens Plan Sam")
    chosen = month.allocations.create!(entry: entry, allocated_amount: 20.90, currency: "USD", state: "confirmed", source: "user_confirmed", paid_on: entry.date)

    @matcher.run_backfill!

    assert RecurringAllocation.exists?(chosen.id)
  end

  test "a reference-only bill releases an auto allocation whose note lacks its reference" do
    series = create_series(name: "Lens Plan", amount: 20.90, day_offset: -10, hints: { "bank_reference" => "Lens Plan Alex", "reference_only" => true })
    RecurringTransaction::OccurrenceGenerator.new(series).backfill!(from: Date.current - 100)
    month = series.recurring_occurrences.order(:due_on).last
    bare = create_entry(amount: 20.90, date: month.due_on, name: "Lens Plan", notes: "monthly fee")
    kept = create_entry(amount: 20.90, date: month.due_on, name: "Lens Shop", notes: "Lens Plan Alex")
    allocator = RecurringTransaction::Allocator.new(month)
    allocator.allocate_matched!(entry: bare, state: "confirmed", confidence: 1, signals: { name: true })
    allocator.allocate_matched!(entry: kept, state: "confirmed", confidence: 1, signals: { reference: "Lens Plan Alex" })

    @matcher.run_backfill!

    assert_nil RecurringAllocation.find_by(entry_id: bare.id)
    assert RecurringAllocation.exists?(entry_id: kept.id)
  end

  test "a reference-only bill leaves paid older cycles untouched when the note lacks the reference" do
    series = create_series(name: "Lens Plan", amount: 20.90, day_offset: -10, hints: { "bank_reference" => "Lens Plan Alex", "reference_only" => true })
    RecurringTransaction::OccurrenceGenerator.new(series).backfill!(from: Date.current - 160)
    older = series.recurring_occurrences.order(:due_on).first(3)
    allocations = older.map do |cycle|
      entry = create_entry(amount: 20.90, date: cycle.due_on, name: "Lens Plan", notes: "monthly fee")
      RecurringTransaction::Allocator.new(cycle).allocate_matched!(entry: entry, state: "confirmed", confidence: 1, signals: { name: true })
    end
    assert older.all? { |cycle| cycle.reload.paid? }

    @matcher.run_backfill!
    Matcher.new(@family).run!

    allocations.each { |allocation| assert RecurringAllocation.exists?(allocation.id) }
    assert older.all? { |cycle| cycle.reload.paid? }
  end

  test "reconciliation only loads allocations on a reference-only bill, with a reference signal, or whose note names a reference" do
    watched = create_series(name: "City Water", amount: 80, day_offset: -10, dedup_scope: "w", hints: { "bank_reference" => "VN 4711" })
    only = create_series(name: "Lens Plan", amount: 20.90, day_offset: -10, dedup_scope: "o", hints: { "bank_reference" => "Lens Plan Alex", "reference_only" => true })
    plain = create_series(name: "Rent", amount: 900, day_offset: -10, dedup_scope: "p")
    bystander = create_series(name: "Gym", amount: 30, day_offset: -10, dedup_scope: "b")
    [ watched, only, plain, bystander ].each { |series| RecurringTransaction::OccurrenceGenerator.new(series).backfill!(from: Date.current - 40) }

    link = lambda do |series, amount, notes, signals|
      cycle = series.recurring_occurrences.order(:due_on).first
      entry = create_entry(amount: amount, date: cycle.due_on, name: series.name, notes: notes)
      RecurringTransaction::Allocator.new(cycle).allocate_matched!(entry: entry, state: "confirmed", confidence: 1, signals: signals)
      entry
    end
    on_reference_only = link.call(only, 20.90, "monthly fee", { name: true })
    with_signal = link.call(watched, 80, "unrelated text", { reference: "VN 4711" })
    naming_reference = link.call(plain, 900, "paid VN 4711 by mistake", { name: true })
    link.call(bystander, 30, "membership", { name: true })

    seen = []
    RecurringTransaction::Matcher.any_instance.stubs(:contradicted_allocation?).with { |_, entry| seen << entry.id }.returns(false)

    Matcher.new(@family).run!

    assert_equal [ on_reference_only.id, with_signal.id, naming_reference.id ].sort, seen.uniq.sort
  end

  test "re-homing is idempotent" do
    series = create_series(name: "Home Loan", amount: 100, day_offset: -40, hints: { "bank_reference" => "REF 123 456" })
    RecurringTransaction::OccurrenceGenerator.new(series).backfill!(from: Date.current - 140)
    cycles = series.recurring_occurrences.order(:due_on).to_a
    near = cycles.find { |cycle| cycle.due_on >= Date.current - 40 } || cycles.last
    entry = create_entry(amount: 100, date: near.due_on, name: "Example Bank", notes: "REF 123 456")
    RecurringTransaction::Allocator.new(cycles.first).allocate_matched!(entry: entry, state: "confirmed", confidence: 1, signals: { reference: "REF 123 456" })

    @matcher.run_backfill!
    snapshot = RecurringAllocation.pluck(:id, :recurring_occurrence_id, :updated_at)
    Matcher.new(@family).run_backfill!
    Matcher.new(@family).run!

    assert_equal snapshot, RecurringAllocation.pluck(:id, :recurring_occurrence_id, :updated_at)
  end

  test "re-homing never touches hand-made or non-reference allocations" do
    series = create_series(name: "Home Loan", amount: 100, day_offset: -40, hints: { "bank_reference" => "REF 123 456" })
    RecurringTransaction::OccurrenceGenerator.new(series).backfill!(from: Date.current - 140)
    cycles = series.recurring_occurrences.order(:due_on).to_a
    far = cycles.first
    near = cycles.find { |cycle| cycle.due_on >= Date.current - 40 } || cycles.last
    by_hand = create_entry(amount: 100, date: near.due_on, name: "Example Bank", notes: "REF 123 456")
    no_signal = create_entry(amount: 100, date: near.due_on - 1, name: "Example Bank", notes: "REF 123 456")
    kept = RecurringTransaction::Allocator.new(far).allocate_matched!(entry: no_signal, state: "confirmed", confidence: 1, signals: { name: 0.35 })
    hand = far.allocations.create!(entry: by_hand, allocated_amount: 100, currency: "USD", source_amount: 100, source_currency: "USD",
                                   state: "confirmed", source: "user_confirmed", match_signals: { "reference" => "REF 123 456" }, paid_on: by_hand.date)

    @matcher.run_backfill!

    assert_equal far.id, hand.reload.recurring_occurrence_id, "a user's own choice stays"
    assert_equal far.id, kept.reload.recurring_occurrence_id, "an allocation without the reference signal stays"
  end


  test "a rejected reference payment is never linked, however near" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: 3, hints: { "bank_reference" => "VN 4711" })
    entry = create_entry(amount: 80, date: Date.current, name: "CITY WATER", notes: "VN 4711")
    RecurringMatchRejection.create!(recurring_transaction: series, entry: entry)

    assert_equal 0, @matcher.run!
  end

  test "reference identity matches whatever the amount" do
    create_series(name: "Strom", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    create_entry(amount: 400, date: Date.current, name: "Example Energy GmbH", notes: "VN 4711")

    assert_equal 1, @matcher.run!
  end

  test "reference identity still needs the right sign and account" do
    create_series(name: "Strom", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    create_entry(amount: -80, date: Date.current, name: "Example Energy GmbH", notes: "VN 4711")
    accounts(:credit_card).entries.create!(
      date: Date.current, amount: 80, currency: "USD", name: "Example", notes: "VN 4711", entryable: Transaction.new
    )

    assert_equal 0, @matcher.run!
  end

  test "a differently named payee without the reference still does not match" do
    create_series(name: "Strom", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    create_entry(amount: 80, date: Date.current, name: "Example Energy GmbH", notes: "other contract")

    assert_equal 0, @matcher.run!
  end

  test "a reference never makes an ordinary bill claim a transfer leg" do
    create_series(name: "Strom", amount: 500, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    create_transfer(amount: 500, date: Date.current, to: accounts(:loan), notes: "VN 4711")

    assert_equal 0, @matcher.run!
  end

  test "explain accepts a reference-identified payee" do
    series = create_series(name: "Strom", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    entry = create_entry(amount: 80, date: Date.current, name: "Example Energy GmbH", notes: "VN 4711")

    assert_not_nil @matcher.explain(series.recurring_occurrences.order(:due_on).first, entry)
  end

  test "repair re-attaches a reposted payment by reference although its name changed" do
    series = create_series(name: "Strom", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    occurrence = series.recurring_occurrences.order(:due_on).first
    original = create_entry(amount: 80, date: Date.current, name: "Example Energy GmbH", notes: "VN 4711")
    @matcher.run!
    allocation = occurrence.allocations.sole
    original.destroy!
    replacement = create_entry(amount: 80, date: allocation.paid_on, name: "PENDING EXAMPLE", notes: "VN 4711")

    Matcher.new(@family).repair_orphans!

    assert_equal replacement.id, allocation.reload.entry_id
  end

  test "reference-only: the reference is the only identity, a matching name without it never links" do
    series = create_series(name: "Strom", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711", "reference_only" => true })
    occurrence = series.recurring_occurrences.order(:due_on).first
    create_entry(amount: 80, date: Date.current, name: "Strom", notes: "other contract")
    assert_equal 0, @matcher.run!

    entry = create_entry(amount: 80, date: Date.current, name: "Example Energy GmbH", notes: "VN 4711")
    assert_equal 1, @matcher.run!
    assert_equal entry.id, occurrence.allocations.sole.entry_id
  end

  test "reference-only does not compare the merchant" do
    series = create_series(name: nil, merchant: merchants(:netflix), amount: 80, day_offset: 0,
                           hints: { "bank_reference" => "VN 4711", "reference_only" => true })
    create_entry(amount: 80, date: Date.current, name: "Other", merchant: merchants(:amazon), notes: "VN 4711")

    assert_equal 1, @matcher.run!
    assert_equal 1, series.recurring_occurrences.order(:due_on).first.allocations.count
  end

  test "reference-only scores the reference in place of the name, so scores are not inflated" do
    series = create_series(name: "Strom", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711", "reference_only" => true })
    entry = create_entry(amount: 80, date: Date.current, name: "Example", notes: "VN 4711")

    explanation = @matcher.explain(series.recurring_occurrences.order(:due_on).first, entry)

    assert_equal "VN 4711", explanation.signals[:reference]
    assert_not explanation.signals.key?(:name)
    assert_not explanation.signals.key?(:merchant)
    assert_in_delta 0.95, explanation.confidence, 0.001
  end

  test "reference-only is ignored without a reference" do
    create_series(name: "Strom", amount: 80, day_offset: 0, hints: { "reference_only" => true })
    create_entry(amount: 80, date: Date.current, name: "Strom")

    assert_equal 1, @matcher.run!
  end

  test "reference-only keeps account and sign" do
    create_series(name: "Strom", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711", "reference_only" => true })
    create_entry(amount: -80, date: Date.current, name: "Example", notes: "VN 4711")
    accounts(:credit_card).entries.create!(
      date: Date.current, amount: 80, currency: "USD", name: "Example", notes: "VN 4711", entryable: Transaction.new
    )

    assert_equal 0, @matcher.run!
  end

  test "reference-only on a recurring transfer needs the account pair and the reference" do
    series = create_series(name: "Transfer one", amount: 2000, day_offset: 0, destination: accounts(:loan), bill_type: "transfer",
                           hints: { "bank_reference" => "Contract_1", "reference_only" => true })
    create_transfer(amount: 2000, date: Date.current, to: accounts(:loan), notes: "no reference")
    create_transfer(amount: 2000, date: Date.current, to: accounts(:credit_card), notes: "Contract_1")
    assert_equal 0, @matcher.run!

    entry = create_transfer(amount: 2000, date: Date.current, to: accounts(:loan), notes: "Contract_1")
    assert_equal 1, @matcher.run!
    assert_equal entry.id, series.recurring_occurrences.order(:due_on).first.allocations.sole.entry_id
  end

  test "reference-only repair re-attaches only an entry carrying the reference" do
    series = create_series(name: "Strom", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711", "reference_only" => true })
    occurrence = series.recurring_occurrences.order(:due_on).first
    original = create_entry(amount: 80, date: Date.current, name: "Example", notes: "VN 4711")
    @matcher.run!
    allocation = occurrence.allocations.sole
    original.destroy!
    create_entry(amount: 80, date: allocation.paid_on, name: "Strom", notes: "other")
    replacement = create_entry(amount: 80, date: allocation.paid_on, name: "Whatever", notes: "VN 4711")

    Matcher.new(@family).repair_orphans!

    assert_equal replacement.id, allocation.reload.entry_id
  end

  test "backfill closes a variable bill's past occurrence by reference" do
    series = create_series(name: "CITY WATER", amount: 80, day_offset: -40, hints: { "bank_reference" => "VN 4711" })
    occurrence = series.recurring_occurrences.order(:due_on).first
    create_entry(amount: 130, date: occurrence.due_on, name: "CITY WATER", notes: "VN 4711")

    @matcher.run_backfill!

    assert occurrence.reload.paid?
  end

  # --- review follow-ups -----------------------------------------------------

  test "a future-dated entry carrying the reference settles nothing in a live run" do
    series = create_series(name: "Strom", amount: 80, day_offset: 2, hints: { "bank_reference" => "VN 4711" })
    create_entry(amount: 80, date: Date.current + 5, name: "Example Energy", notes: "VN 4711")

    assert_equal 0, @matcher.run!
    assert_empty series.recurring_occurrences.flat_map(&:allocations)
  end

  test "a recurring transfer whose reference is only on the receiving leg links outside the date window" do
    series = create_series(name: "Allowance", amount: 250, day_offset: -3, destination: accounts(:loan), bill_type: "transfer",
                           hints: { "bank_reference" => "ALLOW 77" })
    RecurringTransaction::OccurrenceGenerator.new(series).backfill!(from: Date.current - 100)
    entry = create_transfer(amount: 250, date: Date.current - 118, to: accounts(:loan), notes: "plain", inflow_notes: "ALLOW 77 monthly")

    assert_operator @matcher.run_backfill!, :>=, 1
    assert RecurringAllocation.exists?(entry_id: entry.id)
  end

  test "a reference payment nearer an old settled annual cycle than the next one lands on the old cycle" do
    due = Date.current - 250
    series = create_series(name: "Insurance", amount: 400, day_offset: -250, hints: { "bank_reference" => "POL 55" })
    RecurringTransaction::FrequencyPreset.apply(series, preset: "annual", day_of_month: due.day, month_of_year: due.month)
    series.save!
    series.recurring_occurrences.destroy_all
    RecurringTransaction::OccurrenceGenerator.new(series).backfill!(from: due - 1)
    RecurringTransaction::OccurrenceGenerator.new(series).generate!
    old_cycle = series.recurring_occurrences.order(:due_on).first
    assert_equal due, old_cycle.due_on
    first = create_entry(amount: 400, date: due, name: "Example Insurer", notes: "POL 55")
    RecurringTransaction::Allocator.new(old_cycle).allocate_matched!(entry: first, state: "confirmed", confidence: 1, signals: { reference: "POL 55" })
    assert old_cycle.reload.paid?
    extra = create_entry(amount: 120, date: due + 170, name: "Example Insurer", notes: "POL 55 extra")

    @matcher.run!

    assert_equal old_cycle.id, RecurringAllocation.find_by!(entry_id: extra.id).recurring_occurrence_id
  end

  test "orphan repair never re-attaches an opposite-sign entry or a transfer leg to an ordinary bill by reference" do
    series = create_series(name: "Strom", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    original = create_entry(amount: 80, date: Date.current, name: "Example Energy", notes: "VN 4711")
    @matcher.run!
    allocation = series.recurring_occurrences.order(:due_on).first.allocations.sole
    original.destroy!
    create_entry(amount: -80, date: allocation.paid_on, name: "Example Energy", notes: "VN 4711")
    create_transfer(amount: 80, date: allocation.paid_on, to: accounts(:loan), notes: "VN 4711")

    Matcher.new(@family).repair_orphans!

    assert_nil allocation.reload.entry_id
  end

  test "a payment moved to its nearest cycle replaces a suggestion the entry holds there and keeps both cycles consistent" do
    series = create_series(name: "Home Loan", amount: 1200.00, day_offset: -40, hints: { "bank_reference" => "REF 123 456" })
    RecurringTransaction::OccurrenceGenerator.new(series).backfill!(from: Date.current - 140)
    cycles = series.recurring_occurrences.order(:due_on).to_a
    old_cycle = cycles.first
    near = cycles.find { |cycle| cycle.due_on >= Date.current - 40 } || cycles.last
    (cycles - [ old_cycle, near ]).each { |cycle| cycle.close!("skipped", source: "user") }
    entry = create_entry(amount: 1200.00, date: near.due_on - 3, name: "Example Bank", notes: "REF 123 456 Rate")
    confirmed = RecurringTransaction::Allocator.new(old_cycle).allocate_matched!(entry: entry, state: "confirmed", confidence: 1, signals: { reference: "REF 123 456" })
    near.allocations.create!(entry: entry, allocated_amount: 10, currency: "USD", state: "suggested", source: "auto_matched", match_confidence: 0.7, match_signals: {}, paid_on: entry.date)

    @matcher.run_backfill!

    assert_equal near.id, confirmed.reload.recurring_occurrence_id
    assert_equal [ "confirmed" ], RecurringAllocation.where(entry_id: entry.id).pluck(:state)
    assert near.reload.paid?
    assert old_cycle.reload.scheduled?
  end

  test "two bills matching the same reference through different paths stay ambiguous" do
    ordinary = create_series(name: "Strom", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    only = create_series(name: "Other name", amount: 80, day_offset: 0, dedup_scope: "only", hints: { "bank_reference" => "VN 4711", "reference_only" => true })
    entry = create_entry(amount: 80, date: Date.current, name: "Strom", notes: "VN 4711")

    @matcher.run!

    assert_empty RecurringAllocation.confirmed.where(entry_id: entry.id), "a tie is never auto-confirmed"
    assert ordinary.present? && only.present?
  end

  test "two bills matching the same reference are resolved by how well the payment fits" do
    close = create_series(name: "Strom", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    create_series(name: "Strom", amount: 80, day_offset: 20, dedup_scope: "far", hints: { "bank_reference" => "VN 4711" })
    entry = create_entry(amount: 80, date: Date.current, name: "Strom", notes: "VN 4711")

    @matcher.run!

    assert_equal close.id, RecurringAllocation.find_by!(entry_id: entry.id).recurring_occurrence.recurring_transaction_id
  end

  # A charge another bill already part-holds competes for a second bill only
  # with what is left of it, so the leftover is not mistaken for the bill.
  test "a charge another bill part-holds is not suggested to a second bill for the leftover" do
    held, entry = part_held_charge(held_expected: 33.32)
    second = create_series(name: "OPENAI", amount: 33.34, day_offset: -3, dedup_scope: "b")

    3.times { Matcher.new(@family).run! }

    assert_equal [ 23.32 ], first_occurrence(held).allocations.where(entry: entry).pluck(:allocated_amount).map(&:to_f)
    assert_empty first_occurrence(second).allocations, "a 10.02 leftover is not a 33.34 bill"
    assert_nil Matcher.new(@family).explain(first_occurrence(second), entry)
  end

  test "a charge another bill part-holds is not auto-linked to a second bill for the leftover" do
    _held, entry = part_held_charge(held_expected: 31.50)
    second = create_series(name: "OPENAI", amount: 33.34, day_offset: -3, dedup_scope: "b")

    3.times { Matcher.new(@family).run! }

    assert_empty first_occurrence(second).allocations, "an 11.84 leftover is not a 33.34 bill"
    assert_equal 1, RecurringAllocation.where(entry: entry).count
  end

  test "an unpaid bill still takes the whole charge, leaving nothing for a second bill" do
    held = create_series(name: "OPENAI", amount: 33.32, day_offset: -12, dedup_scope: "a")
    entry = create_entry(amount: 33.34, date: Date.current - 3, name: "OPENAI")
    Matcher.new(@family).run!
    second = create_series(name: "OPENAI", amount: 33.34, day_offset: -3, dedup_scope: "b")

    3.times { Matcher.new(@family).run! }

    assert_equal [ 33.34 ], first_occurrence(held).allocations.where(entry: entry).pluck(:allocated_amount).map(&:to_f)
    assert_empty first_occurrence(second).allocations
  end

  test "a charge half held by another bill still matches a bill expecting the other half" do
    holder = create_series(name: "OTHER", amount: 40, day_offset: 0, dedup_scope: "holder")
    entry = create_entry(amount: 80, date: Date.current, name: "SHOP")
    hold!(first_occurrence(holder), entry, 40)
    series = create_series(name: "SHOP", amount: 40, day_offset: 0)

    Matcher.new(@family).run!

    allocation = first_occurrence(series).allocations.sole
    assert_equal 40.0, allocation.allocated_amount.to_f
    assert_equal "40.0", allocation.match_signals["amount_basis"], "the reason shown later must not measure the whole 80"
  end

  test "an exact match on what another bill's suggestion leaves is only suggested" do
    holder = create_series(name: "OTHER", amount: 40, day_offset: 0, dedup_scope: "holder")
    entry = create_entry(amount: 80, date: Date.current, name: "SHOP")
    hold!(first_occurrence(holder), entry, 40)
    series = create_series(name: "SHOP", amount: 40, day_offset: 0)

    Matcher.new(@family).run_backfill!
    assert_empty first_occurrence(series).allocations, "a backfill writes no suggestions"

    # Another bill's whole charge does not hold this one's leftover back.
    create_series(name: "GYM", amount: 25, day_offset: 0)
    create_entry(amount: 25, date: Date.current, name: "GYM")
    Matcher.new(@family).run!

    allocation = first_occurrence(series).allocations.sole
    assert_operator allocation.match_confidence, :>=, Matcher::EXACT_TIER
    assert allocation.allocation_suggested?
    assert_not first_occurrence(series).reload.paid?
  end

  test "a whole charge pays the bill ahead of a better scored leftover" do
    holder = create_series(name: "OTHER", amount: 40, day_offset: 0, dedup_scope: "holder")
    part_held = create_entry(amount: 80, date: Date.current, name: "SHOP")
    hold!(first_occurrence(holder), part_held, 40)
    whole = create_entry(amount: 40, date: Date.current - 2, name: "SHOP")
    series = create_series(name: "SHOP", amount: 40, day_offset: 0)
    leftover_score, whole_score = [ part_held, whole ].map { |entry| Matcher.new(@family).explain(first_occurrence(series), entry).confidence }
    assert_operator leftover_score, :>, whole_score
    assert_operator whole_score, :>=, Matcher::EXACT_TIER

    Matcher.new(@family).run!

    allocation = first_occurrence(series).allocations.sole
    assert_equal whole, allocation.entry
    assert allocation.allocation_confirmed?
  end

  # The holding bill matches the charge as a whole on every run. It must not
  # take its turn before a leftover that has no whole charge to wait for.
  test "a leftover is suggested while the bill holding the rest still matches the charge" do
    held, entry = part_held_charge(held_expected: 33.32)
    second = create_series(name: "OPENAI", amount: 10.02, day_offset: -3, dedup_scope: "b")
    assert_operator Matcher.new(@family).explain(first_occurrence(held), entry).confidence, :>=, Matcher::HIGH_TIER

    Matcher.new(@family).run!

    assert_equal [ 10.02, "suggested" ], first_occurrence(second).allocations.where(entry: entry).pick(:allocated_amount, :state).then { |amount, state| [ amount.to_f, state ] }
  end

  test "a payday is not matched on what another suggestion leaves of a deposit" do
    holder = create_series(name: "OTHER", amount: -1000, day_offset: 0, dedup_scope: "holder")
    deposit = create_entry(amount: -3000, date: Date.current, name: "ACME PAYROLL")
    hold!(first_occurrence(holder), deposit, 1000)
    payday = create_series(name: "ACME PAYROLL", amount: -2000, day_offset: 0, bill_type: "income")
    assert_operator Matcher.new(@family).explain(first_occurrence(payday), deposit).confidence, :>=, Matcher::EXACT_TIER

    Matcher.new(@family).run!

    assert_empty first_occurrence(payday).allocations
  end

  test "an exact leftover is only suggested when the whole charge would only be suggested" do
    holder = create_series(name: "OTHER", amount: 8, day_offset: 0, dedup_scope: "holder")
    entry = create_entry(amount: 108, date: Date.current, name: "SHOP")
    series = create_series(name: "SHOP", amount: 100, day_offset: 0)
    series.update!(amount_tolerance_pct: 10)
    assert_operator Matcher.new(@family).explain(first_occurrence(series), entry).confidence, :<, Matcher::EXACT_TIER
    hold!(first_occurrence(holder), entry, 8)
    assert_operator Matcher.new(@family).explain(first_occurrence(series), entry).confidence, :>=, Matcher::EXACT_TIER

    Matcher.new(@family).run!

    assert first_occurrence(series).allocations.sole.allocation_suggested?
  end

  test "a payday whose whole deposit matches is confirmed beside another suggestion's small hold" do
    holder = create_series(name: "OTHER", amount: -50, day_offset: 0, dedup_scope: "holder")
    deposit = create_entry(amount: -2000, date: Date.current, name: "ACME PAYROLL")
    hold!(first_occurrence(holder), deposit, 50)
    payday = create_series(name: "ACME PAYROLL", amount: -2000, day_offset: 0, bill_type: "income")

    Matcher.new(@family).run!

    assert first_occurrence(payday).allocations.sole.allocation_confirmed?
  end

  test "a leftover is suggested when another bill takes the whole charge in the same run" do
    holder = create_series(name: "OTHER", amount: 40, day_offset: 0, dedup_scope: "holder")
    part_held = create_entry(amount: 80, date: Date.current - 4, name: "SHOP")
    hold!(first_occurrence(holder), part_held, 40)
    whole = create_entry(amount: 40, date: Date.current - 1, name: "SHOP")
    winner = create_series(name: "SHOP", amount: 40, day_offset: 0, dedup_scope: "winner")
    series = create_series(name: "SHOP", amount: 40, day_offset: -4, dedup_scope: "second")
    scores = [ [ series, part_held ], [ winner, whole ], [ series, whole ] ].map { |bill, entry| Matcher.new(@family).explain(first_occurrence(bill), entry).confidence }
    assert_equal scores.sort.reverse, scores
    assert_equal scores.uniq, scores, "the leftover's turn comes before the whole charge is taken"

    Matcher.new(@family).run!

    assert_equal whole, first_occurrence(winner).allocations.sole.entry
    assert_equal part_held, first_occurrence(series).allocations.sole.entry
  end

  test "a charge with a confirmed payment is not matched to another bill for the leftover" do
    holder = create_series(name: "OTHER", amount: 40, day_offset: 0, dedup_scope: "holder")
    entry = create_entry(amount: 80, date: Date.current, name: "SHOP")
    hold!(first_occurrence(holder), entry, 40)
    first_occurrence(holder).allocations.sole.update!(state: "confirmed")
    series = create_series(name: "SHOP", amount: 40, day_offset: 0)

    Matcher.new(@family).run!

    assert_empty first_occurrence(series).allocations
  end

  test "a charge that shrank under an occurrence's own suggestion is scored on its new amount" do
    series = create_series(name: "GYM", amount: 80, day_offset: 0)
    entry = create_entry(amount: 80, date: Date.current, name: "GYM")
    hold!(first_occurrence(series), entry, 80)
    entry.update!(amount: 40)

    assert_nil Matcher.new(@family).explain(first_occurrence(series), entry),
      "a 40 charge is not an 80 bill's payment because the bill once held 80 of it"
  end

  test "a suggestion held by an ended bill does not use up the charge for an active one" do
    ended = create_series(name: "RENT", amount: 2000, day_offset: 0, dedup_scope: "old")
    entry = create_entry(amount: 2000, date: Date.current, name: "RENT")
    hold!(first_occurrence(ended), entry, 2000)
    ended.update!(status: "ended")
    series = create_series(name: "RENT", amount: 2000, day_offset: 0)

    assert_not_nil Matcher.new(@family).explain(first_occurrence(series), entry)

    Matcher.new(@family).run!

    assert_equal [ 2000.0 ], first_occurrence(series).allocations.pluck(:allocated_amount).map(&:to_f)
  end

  test "an occurrence's own suggestion does not count against it" do
    series = create_series(name: "GYM", amount: 40, day_offset: 0)
    entry = create_entry(amount: 40, date: Date.current, name: "GYM")
    hold!(first_occurrence(series), entry, 40)

    explanation = Matcher.new(@family).explain(first_occurrence(series), entry)

    assert_not_nil explanation
    assert_equal 0.30, explanation.signals[:amount]
  end

  test "a series expecting nothing gets no candidate from a fully held charge" do
    holder = create_series(name: "OTHER", amount: 15, day_offset: 0, dedup_scope: "holder")
    entry = create_entry(amount: 15, date: Date.current, name: "STREAM")
    hold!(first_occurrence(holder), entry, 15)
    zero = create_series(name: "STREAM", amount: 15, day_offset: 0, dedup_scope: "zero")
    first_occurrence(zero).update!(expected_amount: 0)

    assert_nil Matcher.new(@family).explain(first_occurrence(zero), entry)
    Matcher.new(@family).run!

    assert_empty first_occurrence(zero).allocations
  end

  test "a charge a hidden bill holds is not offered to a visible bill for the leftover" do
    hidden = create_series(name: "OPENAI", amount: 30, day_offset: 0, dedup_scope: "hidden")
    hidden.update!(account: accounts(:credit_card))
    entry = create_entry(amount: 33.34, date: Date.current, name: "OPENAI")
    RecurringTransaction::Allocator.new(first_occurrence(hidden)).allocate!(entry: entry, amount: 30)
    visible = create_series(name: "OPENAI", amount: 33.34, day_offset: 0, dedup_scope: "visible")

    assert_nil Matcher.new(@family).explain(first_occurrence(visible), entry),
      "the drawer ranks against every allocation, as the pipeline and the capacity guard do"

    Matcher.new(@family).run!

    assert_empty first_occurrence(visible).allocations
  end

  test "a reference payment on a part-held charge is scored and recorded on its whole amount" do
    holder = create_series(name: "OTHER", amount: 50, day_offset: 0, dedup_scope: "holder")
    entry = create_entry(amount: 80, date: Date.current, name: "Strom", notes: "VN 4711")
    hold!(first_occurrence(holder), entry, 50)
    close = create_series(name: "Strom", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })
    create_series(name: "Strom", amount: 80, day_offset: 20, dedup_scope: "far", hints: { "bank_reference" => "VN 4711" })

    assert_equal 0.30, Matcher.new(@family).explain(first_occurrence(close), entry).signals[:amount]

    Matcher.new(@family).run!

    allocation = RecurringAllocation.where(entry: entry).sole
    assert_equal close.id, allocation.recurring_occurrence.recurring_transaction_id
    assert allocation.allocation_confirmed?
    assert_equal 80.0, allocation.allocated_amount.to_f
    assert_equal 0.30, allocation.match_signals["amount"]
  end

  test "a reference payment on a fully held charge still links whole" do
    holder = create_series(name: "OTHER", amount: 80, day_offset: 0, dedup_scope: "holder")
    entry = create_entry(amount: 80, date: Date.current, name: "Strom", notes: "VN 4711")
    hold!(first_occurrence(holder), entry, 80)
    series = create_series(name: "Strom", amount: 80, day_offset: 0, hints: { "bank_reference" => "VN 4711" })

    Matcher.new(@family).run!

    allocation = RecurringAllocation.where(entry: entry).sole
    assert_equal first_occurrence(series).id, allocation.recurring_occurrence_id
    assert allocation.allocation_confirmed?
    assert_equal 80.0, allocation.allocated_amount.to_f
  end

  test "a reason for a suggestion whose charge is gone measures no amount" do
    series = create_series(name: "GYM", amount: 40, day_offset: 0)

    signals = Matcher.new(@family).reason_signals(first_occurrence(series), nil, { "amount" => 0.3, "amount_basis" => "40.0" })

    assert_equal({ amount: 0.3 }, signals)
  end

  # What an occurrence can have of a charge is the charge less what other
  # bills hold, however much this occurrence holds itself.
  test "a charge that shrank under two bills' holds leaves an occurrence only what the other bill does not hold" do
    other = create_series(name: "OTHER", amount: 30, day_offset: 0, dedup_scope: "other")
    series = create_series(name: "GYM", amount: 30, day_offset: 0)
    entry = create_entry(amount: 60, date: Date.current, name: "GYM")
    hold!(first_occurrence(other), entry, 30)
    hold!(first_occurrence(series), entry, 30)
    entry.update!(amount: 50)

    assert_equal "20.0", amount_basis_for(first_occurrence(series), entry)
  end

  test "an ended bill's own hold is not added back to what the charge has left" do
    other = create_series(name: "OTHER", amount: 40, day_offset: 0, dedup_scope: "other")
    series = create_series(name: "GYM", amount: 40, day_offset: 0)
    entry = create_entry(amount: 80, date: Date.current, name: "GYM")
    hold!(first_occurrence(other), entry, 40)
    hold!(first_occurrence(series), entry, 40)
    series.update!(status: "ended")

    assert_equal "40.0", amount_basis_for(first_occurrence(series), entry)
  end

  # A hold with no source amount is in the bill's currency, not the charge's,
  # so it cannot be added to what the charge has left.
  test "an occurrence's own unmeasured hold is not added to the charge's amount" do
    series = create_series(name: "GYM", amount: 50, day_offset: 0)
    entry = create_entry(amount: 50, date: Date.current, name: "GYM")
    first_occurrence(series).allocations.create!(
      entry: entry, allocated_amount: 45, currency: "USD", source_amount: nil, state: "suggested",
      source: "auto_matched", match_confidence: 0.7, match_signals: {}, paid_on: entry.date
    )

    assert_equal "50.0", amount_basis_for(first_occurrence(series), entry)
  end

  test "reading availability costs the same however many occurrences already hold the charges" do
    counts = [ 1, 5 ].map do |holders|
      occurrences, entries = holders.times.map do |i|
        series = create_series(name: "HELD #{holders}-#{i}", amount: 50, day_offset: 0, dedup_scope: "held-#{holders}-#{i}")
        entry = create_entry(amount: 50, date: Date.current, name: "HELD #{holders}-#{i}")
        hold!(first_occurrence(series), entry, 10)
        [ first_occurrence(series), entry ]
      end.transpose

      queries_during { Matcher.new(@family).preload_availability(entries, occurrences) }
    end

    assert_equal counts.first, counts.last, "queries for 1 holding occurrence vs 5"
  end

  test "a reason on a charge another bill holds unmeasured drops the amount reason" do
    other = create_series(name: "OTHER", amount: 20, day_offset: 0, dedup_scope: "other")
    series = create_series(name: "GYM", amount: 30, day_offset: 0)
    entry = create_entry(amount: 50, date: Date.current, name: "GYM")
    first_occurrence(other).allocations.create!(
      entry: entry, allocated_amount: 20, currency: "USD", source_amount: nil, state: "suggested",
      source: "auto_matched", match_confidence: 0.7, match_signals: {}, paid_on: entry.date
    )

    signals = Matcher.new(@family).reason_signals(first_occurrence(series), entry, { "amount" => 0.3, "amount_basis" => "30.0" })

    assert_nil signals[:amount], "nothing measurable is left, so no amount reason"
    assert_nil signals[:amount_basis]
  end

  private
    def queries_during(&block)
      count = 0
      counter = ->(*, payload) { count += 1 unless payload[:cached] || %w[SCHEMA TRANSACTION].include?(payload[:name]) }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record", &block)
      count
    end

    def amount_basis_for(occurrence, entry)
      Matcher.new(@family).reason_signals(occurrence, entry, { "amount" => 0.3, "amount_basis" => "1.0" })[:amount_basis]
    end

    # Bill A, part-paid by hand, then given a 33.34 charge it can only take
    # part of, because it is capped at what it still owes.
    def part_held_charge(held_expected:)
      held = create_series(name: "OPENAI", amount: held_expected, day_offset: -12, dedup_scope: "a")
      RecurringTransaction::Allocator.new(first_occurrence(held)).allocate!(amount: 10)
      entry = create_entry(amount: 33.34, date: Date.current - 3, name: "OPENAI")
      Matcher.new(@family).run!
      assert_equal 1, first_occurrence(held).allocations.where(entry: entry).count, "A holds part of the charge"
      [ held, entry ]
    end

    def hold!(occurrence, entry, amount)
      occurrence.allocations.create!(entry: entry, allocated_amount: amount, currency: "USD", source_amount: amount, source_currency: "USD",
                                     state: "suggested", source: "auto_matched", match_confidence: 0.7, match_signals: {}, paid_on: entry.date)
    end
    def create_series(amount:, day_offset:, name: nil, merchant: nil, dedup_scope: "", preset: "monthly", bill_type: "bill", destination: nil, hints: {})
      due = Date.current + day_offset

      series = @family.recurring_transactions.create!(
        name: name,
        merchant: merchant,
        account: @account,
        destination_account: destination,
        amount: amount,
        currency: "USD",
        bill_type: bill_type,
        dedup_scope: dedup_scope,
        expected_day_of_month: due.day,
        anchor_date: due,
        last_occurrence_date: due,
        next_expected_date: due,
        status: "active",
        manual: true,
        matcher_hints: hints
      )

      if preset != "monthly"
        RecurringTransaction::FrequencyPreset.apply(series, preset: preset, weekday: due.wday)
        series.save!
      end

      series
    end

    # The outflow leg of a confirmed transfer from @account into `to`.
    def create_transfer(amount:, date:, to:, name: "Transfer", notes: nil, inflow_notes: nil)
      outflow = create_entry(amount: amount, date: date, name: name, notes: notes)
      outflow.entryable.update!(kind: "loan_payment")
      inflow = to.entries.create!(
        date: date, amount: -amount, currency: "USD", name: name, notes: inflow_notes,
        entryable: Transaction.new(kind: "funds_movement")
      )
      Transfer.create!(outflow_transaction: outflow.entryable, inflow_transaction: inflow.entryable, status: "confirmed")
      outflow
    end

    def create_entry(amount:, date:, name: "charge", merchant: nil, extra: {}, notes: nil)
      @account.entries.create!(
        date: date,
        notes: notes,
        amount: amount,
        currency: "USD",
        name: name,
        entryable: Transaction.new(merchant: merchant, extra: extra)
      )
    end

    def first_occurrence(series)
      series.recurring_occurrences.order(:due_on).first
    end
end
