require "test_helper"

class Balance::IntegrityCheckerTest < ActiveSupport::TestCase
  include LedgerTestingHelper

  test "clean account with no gap returns no flagged gaps" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 10.days.ago.to_date, balance: 1000 },
        { type: "transaction", date: 5.days.ago.to_date, amount: -100 },
        { type: "reconciliation", date: 3.days.ago.to_date, balance: 1100 }
      ]
    )

    assert_empty Balance::IntegrityChecker.new(account).flagged_gaps
  end

  test "a real, persistent gap is flagged only once it has been open longer than MIN_DAYS_OPEN" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 10.days.ago.to_date, balance: 1000 },
        # Bank silently adds 50 that never gets imported as a transaction.
        { type: "reconciliation", date: 7.days.ago.to_date, balance: 1050 },
        { type: "reconciliation", date: 6.days.ago.to_date, balance: 1050 },
        { type: "reconciliation", date: 5.days.ago.to_date, balance: 1050 },
        { type: "reconciliation", date: 4.days.ago.to_date, balance: 1050 },
        { type: "reconciliation", date: 3.days.ago.to_date, balance: 1050 },
        { type: "reconciliation", date: 2.days.ago.to_date, balance: 1050 }
      ]
    )

    checker = Balance::IntegrityChecker.new(account)
    gap = checker.latest_flagged_gap

    assert gap
    assert_equal 7.days.ago.to_date, gap.first_open_waypoint.date
    assert_in_delta 50, gap.difference, 0.01

    # Not yet flagged while the gap is MIN_DAYS_OPEN days old or younger.
    short_checker = Balance::IntegrityChecker.new(account)
    last_unflagged_date = 3.days.ago.to_date
    assert_not short_checker.flagged_gaps.any? { |g| g.latest_waypoint.date == last_unflagged_date }
  end

  test "a self-resolving one-day outlier is never flagged" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 10.days.ago.to_date, balance: 1000 },
        # A pending-timing blip that reverses itself the next day.
        { type: "reconciliation", date: 5.days.ago.to_date, balance: 1000 - 6547 },
        { type: "reconciliation", date: 4.days.ago.to_date, balance: 1000 },
        { type: "reconciliation", date: 3.days.ago.to_date, balance: 1000 },
        { type: "reconciliation", date: 2.days.ago.to_date, balance: 1000 }
      ]
    )

    assert_nil Balance::IntegrityChecker.new(account).latest_flagged_gap
  end

  test "split transactions are handled correctly via excluding_split_parents" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 10.days.ago.to_date, balance: 1000 },
        { type: "transaction", date: 5.days.ago.to_date, amount: -100 }
      ]
    )

    parent_entry = account.entries.find_by!(date: 5.days.ago.to_date)
    parent_entry.update!(excluded: true)
    account.entries.create!(
      name: "Split 1", date: 5.days.ago.to_date, amount: -60, currency: "USD",
      entryable: Transaction.new, parent_entry: parent_entry
    )
    account.entries.create!(
      name: "Split 2", date: 5.days.ago.to_date, amount: -40, currency: "USD",
      entryable: Transaction.new, parent_entry: parent_entry
    )
    account.entries.create!(
      name: "Valuation", date: 3.days.ago.to_date, amount: 1100, currency: "USD",
      entryable: Valuation.new(kind: "reconciliation")
    )
    account.entries.create!(
      name: "Valuation", date: 2.days.ago.to_date, amount: 1100, currency: "USD",
      entryable: Valuation.new(kind: "reconciliation")
    )
    account.entries.create!(
      name: "Valuation", date: 1.day.ago.to_date, amount: 1100, currency: "USD",
      entryable: Valuation.new(kind: "reconciliation")
    )

    assert_nil Balance::IntegrityChecker.new(account).latest_flagged_gap
  end

  test "excluded (non-split) transactions still count toward the flow" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 10.days.ago.to_date, balance: 1000 },
        { type: "transaction", date: 5.days.ago.to_date, amount: -100 }
      ]
    )
    account.entries.find_by!(date: 5.days.ago.to_date).update!(excluded: true)
    [ 3, 2, 1 ].each do |n|
      account.entries.create!(
        name: "Valuation", date: n.days.ago.to_date, amount: 1100, currency: "USD",
        entryable: Valuation.new(kind: "reconciliation")
      )
    end

    assert_nil Balance::IntegrityChecker.new(account).latest_flagged_gap
  end

  test "liability accounts (credit card) use the inverse sign convention" do
    account = create_account_with_ledger(
      account: { type: CreditCard, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 10.days.ago.to_date, balance: 500 },
        # 100 of debt appears that was never imported as a transaction.
        { type: "reconciliation", date: 7.days.ago.to_date, balance: 600 },
        { type: "reconciliation", date: 6.days.ago.to_date, balance: 600 },
        { type: "reconciliation", date: 5.days.ago.to_date, balance: 600 },
        { type: "reconciliation", date: 4.days.ago.to_date, balance: 600 },
        { type: "reconciliation", date: 3.days.ago.to_date, balance: 600 },
        { type: "reconciliation", date: 2.days.ago.to_date, balance: 600 }
      ]
    )

    gap = Balance::IntegrityChecker.new(account).latest_flagged_gap

    assert gap
    assert_in_delta 100, gap.difference, 0.01
  end

  test "MIN_DAYS_OPEN boundary: exactly at the threshold is not yet flagged" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 10.days.ago.to_date, balance: 1000 },
        { type: "reconciliation", date: 5.days.ago.to_date, balance: 1050 },
        { type: "reconciliation", date: 3.days.ago.to_date, balance: 1050 }
      ]
    )

    # (3.days.ago - 5.days.ago) == 2 == min_days_open passed here; strictly-greater-than required.
    checker = Balance::IntegrityChecker.new(account, min_days_open: 2)
    assert_nil checker.latest_flagged_gap
  end

  test "MIN_DAYS_OPEN boundary: just past the threshold is flagged" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 10.days.ago.to_date, balance: 1000 },
        { type: "reconciliation", date: 5.days.ago.to_date, balance: 1050 },
        { type: "reconciliation", date: 2.days.ago.to_date, balance: 1050 }
      ]
    )

    checker = Balance::IntegrityChecker.new(account, min_days_open: 2)
    gap = checker.latest_flagged_gap
    assert gap
    assert_equal 5.days.ago.to_date, gap.first_open_waypoint.date
  end

  test "account with zero or one waypoint returns no gaps without raising" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: []
    )
    assert_empty Balance::IntegrityChecker.new(account).flagged_gaps

    account_with_one = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 3.days.ago.to_date, balance: 1000 }
      ]
    )
    assert_empty Balance::IntegrityChecker.new(account_with_one).flagged_gaps
  end

  test "flagged_gaps can hold multiple entries for the same ongoing gap, but latest_flagged_gap returns the current one" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 10.days.ago.to_date, balance: 1000 },
        { type: "reconciliation", date: 8.days.ago.to_date, balance: 1050 },
        { type: "reconciliation", date: 7.days.ago.to_date, balance: 1050 },
        { type: "reconciliation", date: 6.days.ago.to_date, balance: 1050 },
        { type: "reconciliation", date: 5.days.ago.to_date, balance: 1050 },
        { type: "reconciliation", date: 4.days.ago.to_date, balance: 1050 },
        { type: "reconciliation", date: 3.days.ago.to_date, balance: 1050 },
        { type: "reconciliation", date: 2.days.ago.to_date, balance: 1050 }
      ]
    )

    checker = Balance::IntegrityChecker.new(account)
    gaps = checker.flagged_gaps

    assert_operator gaps.size, :>, 1
    latest = checker.latest_flagged_gap
    assert_equal 2.days.ago.to_date, latest.latest_waypoint.date
  end

  test "a resolved gap returns nil from latest_flagged_gap even though flagged_gaps still has historical entries" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 10.days.ago.to_date, balance: 1000 },
        { type: "reconciliation", date: 8.days.ago.to_date, balance: 1050 },
        { type: "reconciliation", date: 7.days.ago.to_date, balance: 1050 },
        { type: "reconciliation", date: 6.days.ago.to_date, balance: 1050 },
        { type: "reconciliation", date: 5.days.ago.to_date, balance: 1050 },
        { type: "reconciliation", date: 4.days.ago.to_date, balance: 1050 },
        { type: "reconciliation", date: 3.days.ago.to_date, balance: 1050 },
        # User finds and enters the missing transaction; the books catch up
        # to the balance the bank has been reporting all along.
        { type: "transaction", date: 2.days.ago.to_date, amount: -50 },
        { type: "reconciliation", date: 1.day.ago.to_date, balance: 1050 }
      ]
    )

    checker = Balance::IntegrityChecker.new(account)

    assert_operator checker.flagged_gaps.size, :>, 0, "historical gap entries should still exist"
    assert_nil checker.latest_flagged_gap, "the gap resolved, so the current state must show nil"
  end

  test "irregular waypoint spacing does not crash and still computes sensible days_open" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 20.days.ago.to_date, balance: 1000 },
        { type: "reconciliation", date: 10.days.ago.to_date, balance: 1050 },
        { type: "reconciliation", date: 2.days.ago.to_date, balance: 1050 }
      ]
    )

    gap = Balance::IntegrityChecker.new(account).latest_flagged_gap
    assert gap
    assert_equal 10.days.ago.to_date, gap.first_open_waypoint.date
    assert_equal 8, (gap.latest_waypoint.date - gap.first_open_waypoint.date).to_i
  end

  # Regression: two waypoints landing on the same date (no DB constraint
  # forbids it, only an app-level uniqueness validation a concurrent write
  # could race) must not make latest_flagged_gap key off the date alone —
  # otherwise a later, same-date waypoint that actually resolves the gap
  # could be shadowed by an earlier one on that date that didn't.
  test "a newer same-day correction wins even when its UUID sorts first" do
    account = linked_account_without_entries
    start = 12.days.ago.to_date
    add_linked_entry(account, date: start, amount: 1000, kind: "reconciliation")
    add_linked_entry(account, date: start + 1, amount: 1050, kind: "reconciliation")
    # Skip date uniqueness to simulate concurrent snapshots.
    ids = Array.new(2) { SecureRandom.uuid }.sort.reverse
    [ 1050, 1000 ].each_with_index do |amount, index|
      account.entries.build(
        id: ids[index], name: "Valuation", date: start + 7, amount: amount, currency: account.currency,
        created_at: (start + 7).in_time_zone + index.hours,
        entryable: Valuation.new(kind: "reconciliation")
      ).save!(validate: false)
    end

    checker = Balance::IntegrityChecker.new(account)
    assert_equal 1, checker.flagged_gaps.size
    assert_nil checker.latest_flagged_gap
  end

  # Account.create_and_sync writes a linked account's opening anchor as the
  # balance at link time, dated before the imported history; the provider
  # history then runs forward from it. That anchor is a placeholder, so it
  # must not be read as a waypoint the ledger has to reach.
  test "a linked account's placeholder opening anchor does not create a gap" do
    account = accounts(:connected)
    account.entries.destroy_all
    assert account.linked?, "test requires a linked account"

    [
      { date: 2.years.ago.to_date, amount: 1000, kind: "opening_anchor" },
      { date: 30.days.ago.to_date, amount: -500, kind: nil }, # imported deposit
      { date: 20.days.ago.to_date, amount: 200, kind: nil },  # imported payment
      { date: 5.days.ago.to_date, amount: 1000, kind: "reconciliation" },
      { date: 4.days.ago.to_date, amount: 1000, kind: "reconciliation" },
      { date: 3.days.ago.to_date, amount: 1000, kind: "reconciliation" },
      { date: Date.current, amount: 1000, kind: "current_anchor" }
    ].each do |e|
      account.entries.create!(
        name: "Entry", date: e[:date], amount: e[:amount], currency: account.currency,
        entryable: e[:kind] ? Valuation.new(kind: e[:kind]) : Transaction.new
      )
    end

    assert_nil Balance::IntegrityChecker.new(account).latest_flagged_gap
  end

  test "a linked account still flags a gap that opens between provider-reported balances" do
    account = accounts(:connected)
    account.entries.destroy_all

    [
      { date: 2.years.ago.to_date, amount: 1000, kind: "opening_anchor" },
      { date: 10.days.ago.to_date, amount: 1000, kind: "reconciliation" },
      { date: 8.days.ago.to_date, amount: 1050, kind: "reconciliation" },
      { date: 7.days.ago.to_date, amount: 1050, kind: "reconciliation" },
      { date: 2.days.ago.to_date, amount: 1050, kind: "current_anchor" }
    ].each do |e|
      account.entries.create!(
        name: "Valuation", date: e[:date], amount: e[:amount], currency: account.currency,
        entryable: Valuation.new(kind: e[:kind])
      )
    end

    gap = Balance::IntegrityChecker.new(account).latest_flagged_gap

    assert gap
    assert_equal 10.days.ago.to_date, gap.anchor_waypoint.date
    assert_in_delta 50, gap.difference, 0.01
  end

  # A linked account's reconciliation and current anchor hold the balance the
  # bank reported at the day's sync, not at the end of the day. Transactions
  # booked later that day, dated the same day, are in the ledger but not in
  # the snapshot. On a busy account that differs every day, so the residual
  # never settles even though no transaction is missing.
  test "same-day transactions booked after a linked account's sync do not create a gap" do
    freeze_time
    account = accounts(:connected)
    account.entries.destroy_all

    balance = 1000
    add_linked_entry(account, date: 10.days.ago.to_date, amount: balance, kind: "reconciliation")
    (3..8).reverse_each do |days_ago|
      date = days_ago.days.ago.to_date
      spent = 10 * days_ago
      # Snapshot first, then the day's purchase is booked, dated the same day.
      add_linked_entry(account, date: date, amount: balance, kind: "reconciliation")
      add_linked_entry(account, date: date, amount: spent)
      balance -= spent
    end
    # Quiet days at the end: the snapshots are exact again.
    add_linked_entry(account, date: 2.days.ago.to_date, amount: balance, kind: "reconciliation")
    add_linked_entry(account, date: 1.day.ago.to_date, amount: balance, kind: "current_anchor")

    assert_empty Balance::IntegrityChecker.new(account).flagged_gaps
  end

  test "a missing transaction on a busy linked account is still flagged" do
    freeze_time
    account = accounts(:connected)
    account.entries.destroy_all

    add_linked_entry(account, date: 10.days.ago.to_date, amount: 1000, kind: "reconciliation")
    # The bank received a 50 deposit (day 9) that was never imported.
    # Day 8: snapshot taken before the day's purchase was booked.
    add_linked_entry(account, date: 8.days.ago.to_date, amount: 1050, kind: "reconciliation")
    add_linked_entry(account, date: 8.days.ago.to_date, amount: 30)
    add_linked_entry(account, date: 6.days.ago.to_date, amount: 1020, kind: "reconciliation")
    add_linked_entry(account, date: 5.days.ago.to_date, amount: 1020, kind: "reconciliation")
    add_linked_entry(account, date: 4.days.ago.to_date, amount: 1020, kind: "reconciliation")
    add_linked_entry(account, date: 4.days.ago.to_date, amount: 15)
    add_linked_entry(account, date: 2.days.ago.to_date, amount: 1005, kind: "current_anchor")

    gap = Balance::IntegrityChecker.new(account).latest_flagged_gap

    assert gap
    assert_equal 10.days.ago.to_date, gap.anchor_waypoint.date
    assert_equal 8.days.ago.to_date, gap.first_open_waypoint.date
    assert_equal 2.days.ago.to_date, gap.latest_waypoint.date
    assert_in_delta 50, gap.difference, 0.01
  end

  test "a missing transaction smaller than a busy day's activity is flagged on the next exact snapshot" do
    freeze_time
    account = accounts(:connected)
    account.entries.destroy_all

    add_linked_entry(account, date: 10.days.ago.to_date, amount: 1000, kind: "reconciliation")
    # A 25 deposit (day 9) was never imported. Day 8's snapshot already has
    # the day's 30 purchase, so its residual (25) looks like timing.
    add_linked_entry(account, date: 8.days.ago.to_date, amount: 995, kind: "reconciliation")
    add_linked_entry(account, date: 8.days.ago.to_date, amount: 30)
    add_linked_entry(account, date: 6.days.ago.to_date, amount: 995, kind: "reconciliation")
    add_linked_entry(account, date: 5.days.ago.to_date, amount: 995, kind: "reconciliation")
    add_linked_entry(account, date: 1.day.ago.to_date, amount: 995, kind: "current_anchor")

    gap = Balance::IntegrityChecker.new(account).latest_flagged_gap

    assert gap
    assert_equal 10.days.ago.to_date, gap.anchor_waypoint.date
    assert_equal 6.days.ago.to_date, gap.first_open_waypoint.date
    assert_in_delta 25, gap.difference, 0.01
  end

  test "busy days between exact snapshots neither hide nor move an open gap" do
    freeze_time
    account = accounts(:connected)
    account.entries.destroy_all

    add_linked_entry(account, date: 12.days.ago.to_date, amount: 1000, kind: "reconciliation")
    # A 40 deposit (day 11) was never imported. Day 10 is quiet, every later
    # sync day has 50 of purchases booked after the snapshot.
    add_linked_entry(account, date: 10.days.ago.to_date, amount: 1040, kind: "reconciliation")
    balance = 1040
    (3..9).reverse_each do |days_ago|
      add_linked_entry(account, date: days_ago.days.ago.to_date, amount: balance, kind: "reconciliation")
      add_linked_entry(account, date: days_ago.days.ago.to_date, amount: 50)
      balance -= 50
    end
    add_linked_entry(account, date: 2.days.ago.to_date, amount: balance, kind: "current_anchor")
    add_linked_entry(account, date: 2.days.ago.to_date, amount: 50)

    gap = Balance::IntegrityChecker.new(account).latest_flagged_gap

    assert gap, "a gap open since an exact snapshot must stay open across busy days"
    assert_equal 10.days.ago.to_date, gap.first_open_waypoint.date
    assert_equal 2.days.ago.to_date, gap.latest_waypoint.date
    assert_in_delta 40, gap.difference, 0.01
  end

  test "a day with only pending transactions is not an exact snapshot" do
    freeze_time
    account = accounts(:connected)
    account.entries.destroy_all

    add_linked_entry(account, date: 8.days.ago.to_date, amount: 1000, kind: "reconciliation")
    # The bank's snapshots include a 20 card authorization the ledger leaves
    # out while it is pending.
    (3..6).reverse_each do |days_ago|
      add_linked_entry(account, date: days_ago.days.ago.to_date, amount: 980, kind: "reconciliation")
    end
    (3..6).each do |days_ago|
      account.entries.create!(
        name: "Card hold", date: days_ago.days.ago.to_date, amount: 20, currency: account.currency,
        entryable: Transaction.new(extra: { "plaid" => { "pending" => true } })
      )
    end

    assert_nil Balance::IntegrityChecker.new(account).latest_flagged_gap
  end

  test "linked liability accounts read late charges with the liability sign" do
    freeze_time
    account = create_account_with_ledger(
      account: { type: CreditCard, currency: "USD" },
      entries: [
        { type: "reconciliation", date: 10.days.ago.to_date, balance: 500 },
        # Each snapshot is taken before that day's 40 charge is booked.
        *(5..8).flat_map do |days_ago|
          [
            { type: "reconciliation", date: days_ago.days.ago.to_date, balance: 500 + 40 * (8 - days_ago) },
            { type: "transaction", date: days_ago.days.ago.to_date, amount: 40 }
          ]
        end,
        { type: "reconciliation", date: 3.days.ago.to_date, balance: 660 }
      ]
    )
    Balance::IntegrityChecker.any_instance.stubs(:linked?).returns(true)

    assert_empty Balance::IntegrityChecker.new(account).flagged_gaps
  end

  test "a gap that opens on a busy day reports only the part the day's activity cannot explain" do
    freeze_time
    account = accounts(:connected)
    account.entries.destroy_all

    add_linked_entry(account, date: 10.days.ago.to_date, amount: 1000, kind: "reconciliation")
    # A 50 deposit (day 9) was never imported, and every later sync day has a
    # purchase booked after the snapshot, so no exact snapshot follows.
    ledger = 1000
    { 7 => 100, 5 => 10, 4 => 10, 2 => 10 }.each do |days_ago, purchase|
      add_linked_entry(account, date: days_ago.days.ago.to_date, amount: ledger + 50, kind: "reconciliation")
      add_linked_entry(account, date: days_ago.days.ago.to_date, amount: purchase)
      ledger -= purchase
    end

    gap = Balance::IntegrityChecker.new(account).latest_flagged_gap

    assert gap
    assert_equal 7.days.ago.to_date, gap.first_open_waypoint.date
    assert_in_delta 50, gap.difference, 0.01, "the 100 purchase booked after day 7's sync is timing, not part of the gap"
  end

  # A purchase dated day 10 that the bank only booked on day 3: the snapshots
  # in between are 30 higher than the ledger. From day 3 on the history
  # agrees again, but every later day has activity, so no exact snapshot
  # follows.
  test "an open gap closes on a busy day once the history agrees again" do
    freeze_time
    account = accounts(:connected)
    account.entries.destroy_all

    # The purchase falls outside the first balance’s settlement window.
    add_linked_entry(account, date: 17.days.ago.to_date, amount: 1000, kind: "reconciliation")
    add_linked_entry(account, date: 10.days.ago.to_date, amount: 30)
    (4..9).reverse_each do |days_ago|
      add_linked_entry(account, date: days_ago.days.ago.to_date, amount: 1000, kind: "reconciliation")
    end
    assert Balance::IntegrityChecker.new(account).latest_flagged_gap, "the late booking opens a gap first"

    ledger = 970
    (1..3).reverse_each do |days_ago|
      ledger -= 10
      add_linked_entry(account, date: days_ago.days.ago.to_date, amount: 10)
      add_linked_entry(account, date: days_ago.days.ago.to_date, amount: ledger, kind: "reconciliation")
    end

    assert_nil Balance::IntegrityChecker.new(account).latest_flagged_gap
  end

  test "an open gap closes on a busy day when the snapshot misses only that day's late bookings" do
    freeze_time
    account = accounts(:connected)
    account.entries.destroy_all

    add_linked_entry(account, date: 15.days.ago.to_date, amount: 1000, kind: "reconciliation")
    add_linked_entry(account, date: 8.days.ago.to_date, amount: 30)
    (4..7).reverse_each do |days_ago|
      add_linked_entry(account, date: days_ago.days.ago.to_date, amount: 1000, kind: "reconciliation")
    end

    # Each snapshot is taken before that day's 10 purchase is booked.
    ledger = 970
    (1..3).reverse_each do |days_ago|
      add_linked_entry(account, date: days_ago.days.ago.to_date, amount: ledger, kind: "reconciliation")
      add_linked_entry(account, date: days_ago.days.ago.to_date, amount: 10)
      ledger -= 10
    end

    assert_nil Balance::IntegrityChecker.new(account).latest_flagged_gap
  end

  test "a gap that is still there stays open across busy days" do
    freeze_time
    account = accounts(:connected)
    account.entries.destroy_all

    add_linked_entry(account, date: 10.days.ago.to_date, amount: 1000, kind: "reconciliation")
    # A 30 deposit (day 9) was never imported.
    (5..8).reverse_each do |days_ago|
      add_linked_entry(account, date: days_ago.days.ago.to_date, amount: 1030, kind: "reconciliation")
    end

    # Each snapshot is taken before that day's 10 purchase is booked.
    ledger = 1000
    (1..4).reverse_each do |days_ago|
      add_linked_entry(account, date: days_ago.days.ago.to_date, amount: ledger + 30, kind: "reconciliation")
      add_linked_entry(account, date: days_ago.days.ago.to_date, amount: 10)
      ledger -= 10
    end

    gap = Balance::IntegrityChecker.new(account).latest_flagged_gap

    assert gap
    assert_equal 8.days.ago.to_date, gap.first_open_waypoint.date
    assert_equal 1.day.ago.to_date, gap.latest_waypoint.date
    assert_in_delta 30, gap.difference, 0.01
  end

  test "a gap that partly closes on busy days reports the smaller figure" do
    freeze_time
    account = accounts(:connected)
    account.entries.destroy_all

    add_linked_entry(account, date: 10.days.ago.to_date, amount: 1000, kind: "reconciliation")
    # A 40 charge (day 9) was never imported.
    (6..8).reverse_each do |days_ago|
      add_linked_entry(account, date: days_ago.days.ago.to_date, amount: 960, kind: "reconciliation")
    end

    # A 30 refund (day 5) was never imported either, so 10 is left. Every
    # later day has a 50 purchase that the snapshot already includes.
    ledger = 1000
    (1..4).reverse_each do |days_ago|
      ledger -= 50
      add_linked_entry(account, date: days_ago.days.ago.to_date, amount: 50)
      add_linked_entry(account, date: days_ago.days.ago.to_date, amount: ledger - 10, kind: "reconciliation")
    end

    gap = Balance::IntegrityChecker.new(account).latest_flagged_gap

    assert gap
    assert_equal 8.days.ago.to_date, gap.first_open_waypoint.date
    assert_in_delta(-10, gap.difference, 0.01)
    assert_in_delta gap.actual_value - gap.implied_value, gap.difference, 0.01
  end

  test "open_gap_for returns the open gap of a linked depository account" do
    account = accounts(:connected)
    add_gap_waypoints(account)

    gap = Balance::IntegrityChecker.open_gap_for(account)

    assert gap
    assert_in_delta 50, gap.difference, 0.01
  end

  test "open_gap_for ignores manual accounts" do
    account = families(:dylan_family).accounts.create!(
      name: "Manual Checking", accountable: Depository.new, currency: "USD",
      balance: 0, cash_balance: 0, status: "active"
    )
    add_linked_entry(account, date: 11.days.ago.to_date, amount: 1000, kind: "opening_anchor")
    add_gap_waypoints(account)
    assert Balance::IntegrityChecker.new(account).latest_flagged_gap, "the mismatch itself is there"

    assert_nil Balance::IntegrityChecker.open_gap_for(account)
  end

  test "open_gap_for ignores account types outside Depository and CreditCard" do
    account = accounts(:connected)
    add_gap_waypoints(account)
    account.stubs(:accountable_type).returns("Investment")

    assert_nil Balance::IntegrityChecker.open_gap_for(account)
  end

  test "open_gap_for ignores accounts with entries in another currency" do
    account = accounts(:connected)
    add_gap_waypoints(account)
    account.entries.create!(
      name: "Foreign txn", date: 6.days.ago.to_date, amount: -10, currency: "EUR",
      entryable: Transaction.new
    )

    assert_nil Balance::IntegrityChecker.open_gap_for(account)
  end

  # Some banks take weekend card payments off the reported balance at once
  # but book them, dated, only on Tuesday. Until the bookings arrive the
  # snapshots run ahead of the ledger from Saturday to Tuesday.
  test "a weekend of card payments the bank books on Tuesday is not flagged" do
    account = accounts(:connected)
    account.entries.destroy_all
    friday = 20.days.ago.to_date.prev_occurring(:friday)

    add_linked_entry(account, date: friday, amount: 1000, kind: "reconciliation")
    add_linked_entry(account, date: friday + 1, amount: 922.13, kind: "reconciliation")
    add_linked_entry(account, date: friday + 2, amount: 909.13, kind: "reconciliation")
    add_linked_entry(account, date: friday + 3, amount: 844.66, kind: "reconciliation")
    add_linked_entry(account, date: friday + 4, amount: 844.66, kind: "current_anchor")

    assert_nil Balance::IntegrityChecker.new(account).latest_flagged_gap
  end

  # An unrelated purchase of the same size as the open gap, booked after a
  # busy day's sync, must not pass for the missing transaction.
  test "a same-sized purchase booked after a busy day's sync keeps the open gap" do
    freeze_time
    account = accounts(:connected)
    account.entries.destroy_all

    add_linked_entry(account, date: 12.days.ago.to_date, amount: 1000, kind: "reconciliation")
    (5..10).reverse_each do |days_ago|
      add_linked_entry(account, date: days_ago.days.ago.to_date, amount: 950, kind: "reconciliation")
    end
    add_linked_entry(account, date: 4.days.ago.to_date, amount: 50)
    add_linked_entry(account, date: 4.days.ago.to_date, amount: 950, kind: "reconciliation")
    add_linked_entry(account, date: 3.days.ago.to_date, amount: 900, kind: "current_anchor")

    gap = Balance::IntegrityChecker.new(account).latest_flagged_gap

    assert gap
    assert_equal 10.days.ago.to_date, gap.first_open_waypoint.date
    assert_in_delta(-50, gap.difference, 0.01)
  end

  test "a first balance can already include a purchase booked after the weekend" do
    account = linked_account_without_entries
    saturday = 20.days.ago.to_date.prev_occurring(:saturday)
    add_linked_entry(account, date: saturday, amount: 950, kind: "reconciliation")
    add_linked_entry(account, date: saturday + 3, amount: 50)
    [ 3, 4, 10 ].each do |day|
      add_linked_entry(account, date: saturday + day, amount: 950, kind: "reconciliation")
    end

    assert_empty Balance::IntegrityChecker.new(account).flagged_gaps

    [ 11, 16 ].each do |day|
      add_linked_entry(account, date: saturday + day, amount: 930, kind: "reconciliation")
    end
    gap = Balance::IntegrityChecker.new(account).latest_flagged_gap
    assert_equal saturday + 11, gap.first_open_waypoint.date
    assert_equal(-20, gap.difference)
  end

  test "a purchase already reconciled cannot explain a later gap of the same size" do
    account = linked_account_without_entries
    start = 12.days.ago.to_date
    add_linked_entry(account, date: start, amount: 1000, kind: "reconciliation")
    add_linked_entry(account, date: start + 1, amount: 50)
    add_linked_entry(account, date: start + 2, amount: 950, kind: "reconciliation")
    add_linked_entry(account, date: start + 3, amount: 1000, kind: "reconciliation")
    add_linked_entry(account, date: start + 8, amount: 1000, kind: "reconciliation")

    gap = Balance::IntegrityChecker.new(account).latest_flagged_gap
    assert_equal start + 3, gap.first_open_waypoint.date
    assert_equal 50, gap.difference
  end

  test "one outstanding authorization can explain several quiet days but not a larger gap" do
    account = linked_account_without_entries
    start = 20.days.ago.to_date
    add_linked_entry(account, date: start, amount: 1000, kind: "reconciliation")
    account.entries.create!(
      name: "Card hold", date: start + 1, amount: 20, currency: account.currency,
      entryable: Transaction.new(extra: { "plaid" => { "pending" => true } })
    )
    [ 1, 2, 8 ].each do |day|
      add_linked_entry(account, date: start + day, amount: 980, kind: "reconciliation")
    end
    assert_empty Balance::IntegrityChecker.new(account).flagged_gaps

    [ 9, 15 ].each do |day|
      add_linked_entry(account, date: start + day, amount: 970, kind: "reconciliation")
    end
    gap = Balance::IntegrityChecker.new(account).latest_flagged_gap
    assert_equal start + 9, gap.first_open_waypoint.date
    assert_equal(-10, gap.difference)
  end

  test "a reversal on a quiet day starts a new grace period" do
    account = linked_account_without_entries
    start = 20.days.ago.to_date
    add_linked_entry(account, date: start, amount: 1000, kind: "reconciliation")
    add_linked_entry(account, date: start + 1, amount: 1050, kind: "reconciliation")
    add_linked_entry(account, date: start + 6, amount: 980, kind: "reconciliation")
    add_linked_entry(account, date: start + 10, amount: 980, kind: "reconciliation")
    assert_nil Balance::IntegrityChecker.new(account).latest_flagged_gap

    add_linked_entry(account, date: start + 11, amount: 980, kind: "reconciliation")
    gap = Balance::IntegrityChecker.new(account).latest_flagged_gap
    assert_equal start + 6, gap.first_open_waypoint.date
    assert_equal(-20, gap.difference)
  end

  test "a reversal on a busy day restarts the grace period even above the subset limit" do
    account = linked_account_without_entries
    start = 20.days.ago.to_date
    add_linked_entry(account, date: start, amount: 1000, kind: "reconciliation")
    add_linked_entry(account, date: start + 1, amount: 1050, kind: "reconciliation")
    11.times { add_linked_entry(account, date: start + 6, amount: 1) }
    add_linked_entry(account, date: start + 6, amount: 889, kind: "reconciliation")
    assert_nil Balance::IntegrityChecker.new(account).latest_flagged_gap

    11.times { add_linked_entry(account, date: start + 11, amount: 1) }
    add_linked_entry(account, date: start + 11, amount: 879, kind: "reconciliation")
    gap = Balance::IntegrityChecker.new(account).latest_flagged_gap
    assert_equal start + 6, gap.first_open_waypoint.date
    assert_equal(-100, gap.difference)
  end

  test "a quiet day between staggered postings keeps the original settlement deadline" do
    account = linked_account_without_entries
    start = 15.days.ago.to_date
    add_linked_entry(account, date: start, amount: 950, kind: "reconciliation")
    add_linked_entry(account, date: start + 1, amount: 20)
    add_linked_entry(account, date: start + 3, amount: 30)
    [ 1, 2, 3, 4, 9 ].each do |day|
      add_linked_entry(account, date: start + day, amount: 950, kind: "reconciliation")
    end

    assert_empty Balance::IntegrityChecker.new(account).flagged_gaps
  end

  test "settling an early posting does not extend the opening window" do
    account = linked_account_without_entries
    start = 15.days.ago.to_date
    add_linked_entry(account, date: start, amount: 950, kind: "reconciliation")
    add_linked_entry(account, date: start + 1, amount: 20)
    add_linked_entry(account, date: start + 2, amount: 950, kind: "reconciliation")
    add_linked_entry(account, date: start + 5, amount: 30)
    [ 6, 11 ].each do |day|
      add_linked_entry(account, date: start + day, amount: 950, kind: "reconciliation")
    end

    gap = Balance::IntegrityChecker.open_gap_for(account)
    assert_equal start + 6, gap.first_open_waypoint.date
    assert_equal 30, gap.difference
  end

  test "a reconciled Enable Banking hold no longer hides a missing debit" do
    account = linked_account_without_entries
    start = 15.days.ago.to_date
    add_linked_entry(account, date: start, amount: 1000, kind: "reconciliation")
    hold = account.entries.create!(
      name: "Card hold", date: start + 1, amount: 100, currency: account.currency, source: "enable_banking",
      entryable: Transaction.new(extra: { "enable_banking" => { "pending" => true } })
    )
    account.entries.create!(
      name: "Purchase", date: start + 2, amount: 100, currency: account.currency, source: "enable_banking",
      entryable: Transaction.new
    )
    assert_equal 1, Entry.reconcile_pending_duplicates(account: account)[:reconciled]
    assert hold.reload.auto_excluded_pending?
    assert hold.entryable.pending?

    add_linked_entry(account, date: start + 3, amount: 900, kind: "reconciliation")
    [ 4, 10 ].each do |day|
      add_linked_entry(account, date: start + day, amount: 850, kind: "reconciliation")
    end

    gap = Balance::IntegrityChecker.open_gap_for(account)
    assert gap
    assert_equal(-50, gap.difference)
    assert_equal start + 4, gap.first_open_waypoint.date
  end

  test "a foreign hold prevents a single-currency estimate only while active" do
    account = linked_account_without_entries
    add_gap_waypoints(account)
    hold = account.entries.create!(
      name: "Foreign hold", date: 8.days.ago.to_date, amount: 100, currency: "EUR",
      entryable: Transaction.new(extra: { "enable_banking" => { "pending" => true } })
    )

    assert_nil Balance::IntegrityChecker.open_gap_for(account)

    assert hold.exclude_reconciled_pending!
    assert_equal 50, Balance::IntegrityChecker.open_gap_for(account).difference
  end

  test "reusing an explained current anchor preserves the first day of a gap" do
    Rails.configuration.x.balance.stubs(:reuse_explained_anchor).returns(true)
    account = linked_account_without_entries
    start = 10.days.ago.to_date

    (0..6).each do |day|
      travel_to start + day do
        assert account.set_current_balance(day.zero? ? 1000 : 1050, schedule_sync: false).success?
        assert_nil Balance::IntegrityChecker.open_gap_for(account) if day <= 5
      end
    end

    assert_equal 2, account.valuations.count
    gap = Balance::IntegrityChecker.open_gap_for(account)
    assert gap
    assert_equal start + 1, gap.first_open_waypoint.date
    assert_equal start + 6, gap.latest_waypoint.date
    assert_equal 50, gap.difference

    # Rotation preserves the previous gap's age, but a reversal starts afresh.
    travel_to start + 7 do
      assert account.set_current_balance(980, schedule_sync: false).success?
    end
    checker = Balance::IntegrityChecker.new(account)
    assert_nil checker.latest_flagged_gap
    assert_equal start + 1, checker.flagged_gaps.last.first_open_waypoint.date
  end

  private
    def linked_account_without_entries
      accounts(:connected).tap { |account| account.entries.destroy_all }
    end

    # A 50 deposit (day 9) that was never imported, open for six days.
    def add_gap_waypoints(account)
      add_linked_entry(account, date: 10.days.ago.to_date, amount: 1000, kind: "reconciliation")
      (2..7).reverse_each do |days_ago|
        add_linked_entry(account, date: days_ago.days.ago.to_date, amount: 1050, kind: "reconciliation")
      end
    end

    def add_linked_entry(account, date:, amount:, kind: nil)
      account.entries.create!(
        name: kind ? "Valuation" : "Purchase", date: date, amount: amount, currency: account.currency,
        entryable: kind ? Valuation.new(kind: kind) : Transaction.new
      )
    end
end
