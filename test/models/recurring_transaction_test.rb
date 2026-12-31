require "test_helper"

class RecurringTransactionTest < ActiveSupport::TestCase
  include EntriesTestHelper
  include ActiveJob::TestHelper
  include FamilyLockTestHelper

  def setup
    @family = families(:dylan_family)
    @merchant = merchants(:netflix)
    @account = accounts(:depository)
    # Clear any existing recurring transactions
    @family.recurring_transactions.destroy_all
  end

  test "bank_reference lives in matcher_hints, squished, and blank removes it" do
    series = @family.recurring_transactions.create!(
      name: "Water", account: @account, amount: 80, currency: "USD", expected_day_of_month: 5,
      last_occurrence_date: Date.current, next_expected_date: 1.month.from_now.to_date,
      status: "active", manual: true, matcher_hints: { "name_aliases" => [ "WATER CO" ] }
    )

    series.update!(bank_reference: "  VN   4711 ")
    assert_equal "VN 4711", series.reload.bank_reference
    assert_equal [ "WATER CO" ], series.matcher_hints["name_aliases"], "other learned hints survive"

    series.update!(bank_reference: "  ")
    assert_nil series.reload.bank_reference
    assert_not series.matcher_hints.key?("bank_reference")
  end

  test "reference_only is stored in matcher_hints and only effective with a reference" do
    series = @family.recurring_transactions.create!(
      name: "Water", account: @account, amount: 80, currency: "USD", expected_day_of_month: 5,
      last_occurrence_date: Date.current, next_expected_date: 1.month.from_now.to_date,
      status: "active", manual: true
    )

    series.update!(reference_only: "1")
    assert_not series.reference_only?, "no reference, no effect"

    series.update!(bank_reference: "VN 4711")
    assert series.reference_only?

    series.update!(reference_only: "0")
    assert_not series.reference_only?
    assert_not series.matcher_hints.key?("reference_only")
  end

  test "a bank_reference too short to be distinctive is invalid" do
    series = @family.recurring_transactions.new(
      name: "Water", account: @account, amount: 80, currency: "USD", expected_day_of_month: 5,
      last_occurrence_date: Date.current, next_expected_date: 1.month.from_now.to_date,
      status: "active", manual: true, bank_reference: "ab"
    )

    assert_not series.valid?
    assert series.errors.key?(:bank_reference)
  end


  test "payable ignores a debt destination that belongs to another family" do
    foreign_card = families(:empty).accounts.create!(
      name: "Foreign Card", balance: 0, currency: "USD", accountable: CreditCard.new
    )
    transfer = @family.recurring_transactions.create!(
      name: "Card payment", account: @account, amount: 200, currency: "USD",
      expected_day_of_month: 5, last_occurrence_date: Date.current,
      next_expected_date: 1.month.from_now.to_date, status: "active", manual: true
    )
    transfer.update_column(:destination_account_id, foreign_card.id)

    assert_not_includes @family.recurring_transactions.payable, transfer,
      "a destination outside the family is not this family's obligation"
  end

  test "status is required" do
    recurring = @family.recurring_transactions.build(
      account: @account,
      merchant: @merchant,
      amount: 29.99,
      currency: "USD",
      expected_day_of_month: 15,
      last_occurrence_date: Date.current,
      next_expected_date: 1.month.from_now.to_date,
      status: nil
    )

    assert_not recurring.valid?
    assert_includes recurring.errors[:status], "can't be blank"
  end

  # end_after_count is a permitted parameter and the generator materialises a
  # finite plan whole, so an absurd value is not a silly setting: it is one
  # request deciding how far the table grows. 100,000 wrote 100,000 rows.
  test "an absurd installment plan length is refused before any row is written" do
    plan = build_recurring(bill_type: "installment", end_mode: "after_count",
                                  end_after_count: 100_000)

    assert_not plan.valid?
    assert_includes plan.errors.attribute_names, :end_after_count
  end

  test "a realistic installment plan length is accepted" do
    plan = build_recurring(bill_type: "installment", end_mode: "after_count",
                                  end_after_count: 24, anchor_date: Date.current)

    assert plan.valid?, plan.errors.full_messages.to_sentence
  end

  # category_id is permitted too, and nothing checked whose category it was.
  test "a category belonging to another family is refused" do
    other = Family.create!(name: "Other Household", currency: "USD")
    foreign = Category.create!(family: other, name: "Their Groceries", color: "#ff0000")

    bill = build_recurring(category_id: foreign.id)

    assert_not bill.valid?
    assert_includes bill.errors.attribute_names, :category_id
  end

  test "a category belonging to this family is accepted" do
    own = Category.create!(family: @family, name: "Our Groceries", color: "#00ff00")

    bill = build_recurring(category_id: own.id)

    assert bill.valid?, bill.errors.full_messages.to_sentence
  end

  test "occurrence count cannot be negative" do
    recurring = @family.recurring_transactions.build(
      account: @account,
      merchant: @merchant,
      amount: 29.99,
      currency: "USD",
      expected_day_of_month: 15,
      last_occurrence_date: Date.current,
      next_expected_date: 1.month.from_now.to_date,
      status: "active",
      occurrence_count: -1
    )

    assert_not recurring.valid?
    assert_includes recurring.errors[:occurrence_count], "must be greater than or equal to 0"
  end

  test "identify_patterns_for creates recurring transactions for patterns with 3+ occurrences" do
    # Create a series of transactions with same merchant and amount on similar days
    # Use dates within the last 3 months: today, 1 month ago, 2 months ago
    [ 0, 1, 2 ].each do |months_ago|
      transaction = Transaction.create!(
        merchant: @merchant,
        category: categories(:food_and_drink)
      )
      @account.entries.create!(
        date: months_ago.months.ago.beginning_of_month + 5.days,
        amount: 15.99,
        currency: "USD",
        name: "Netflix Subscription",
        entryable: transaction
      )
    end

    assert_difference "@family.recurring_transactions.count", 1 do
      RecurringTransaction.identify_patterns_for!(@family)
    end

    recurring = @family.recurring_transactions.last
    assert_equal @merchant, recurring.merchant
    assert_equal @account, recurring.account
    assert_equal 15.99, recurring.amount
    assert_equal "USD", recurring.currency
    assert_equal "suggested", recurring.status
    assert_equal 3, recurring.occurrence_count
  end

  test "identify_patterns_for does not create recurring transaction for less than 3 occurrences" do
    # Create only 2 transactions
    2.times do |i|
      transaction = Transaction.create!(
        merchant: @merchant,
        category: categories(:food_and_drink)
      )
      @account.entries.create!(
        date: (i + 1).months.ago.beginning_of_month + 5.days,
        amount: 15.99,
        currency: "USD",
        name: "Netflix Subscription",
        entryable: transaction
      )
    end

    assert_no_difference "@family.recurring_transactions.count" do
      RecurringTransaction.identify_patterns_for!(@family)
    end
  end

  test "calculate_next_expected_date handles end of month correctly" do
    recurring = @family.recurring_transactions.create!(
      account: @account,
      merchant: @merchant,
      amount: 29.99,
      currency: "USD",
      expected_day_of_month: 31,
      last_occurrence_date: Date.new(2025, 1, 31),
      next_expected_date: Date.new(2025, 2, 28),
      status: "active"
    )

    # February doesn't have 31 days, should return last day of February
    next_date = recurring.calculate_next_expected_date(Date.new(2025, 1, 31))
    assert_equal Date.new(2025, 2, 28), next_date
  end

  test "should_be_inactive? returns true when last occurrence is over 2 months ago" do
    recurring = @family.recurring_transactions.create!(
      account: @account,
      merchant: merchants(:amazon),
      amount: 19.99,
      currency: "USD",
      expected_day_of_month: 5,
      last_occurrence_date: 3.months.ago.to_date,
      next_expected_date: 2.months.ago.to_date,
      status: "active"
    )

    assert recurring.should_be_inactive?
  end

  test "should_be_inactive? returns false when last occurrence is within 2 months" do
    recurring = @family.recurring_transactions.create!(
      account: @account,
      merchant: merchants(:amazon),
      amount: 25.99,
      currency: "USD",
      expected_day_of_month: 5,
      last_occurrence_date: 1.month.ago.to_date,
      next_expected_date: Date.current,
      status: "active"
    )

    assert_not recurring.should_be_inactive?
  end

  test "cleanup_stale_for marks inactive when no recent occurrences" do
    recurring = @family.recurring_transactions.create!(
      account: @account,
      merchant: merchants(:amazon),
      amount: 35.99,
      currency: "USD",
      expected_day_of_month: 5,
      last_occurrence_date: 3.months.ago.to_date,
      next_expected_date: 2.months.ago.to_date,
      status: "active"
    )

    RecurringTransaction.cleanup_stale_for(@family)

    assert_equal "inactive", recurring.reload.status
  end

  test "record_occurrence! updates recurring transaction with new occurrence" do
    recurring = @family.recurring_transactions.create!(
      account: @account,
      merchant: merchants(:amazon),
      amount: 45.99,
      currency: "USD",
      expected_day_of_month: 5,
      last_occurrence_date: 1.month.ago.to_date,
      next_expected_date: Date.current,
      status: "active",
      occurrence_count: 3
    )

    new_date = Date.current
    recurring.record_occurrence!(new_date)

    assert_equal new_date, recurring.last_occurrence_date
    assert_equal 4, recurring.occurrence_count
    assert_equal "active", recurring.status
    assert recurring.next_expected_date > new_date
  end

  test "identify_patterns_for preserves sign for income transactions" do
    # Create recurring income transactions (negative amounts)
    [ 0, 1, 2 ].each do |months_ago|
      transaction = Transaction.create!(
        merchant: @merchant,
        category: categories(:income)
      )
      @account.entries.create!(
        date: months_ago.months.ago.beginning_of_month + 15.days,
        amount: -1000.00,
        currency: "USD",
        name: "Monthly Salary",
        entryable: transaction
      )
    end

    assert_difference "@family.recurring_transactions.count", 1 do
      RecurringTransaction.identify_patterns_for!(@family)
    end

    recurring = @family.recurring_transactions.last
    assert_equal @merchant, recurring.merchant
    assert_equal @account, recurring.account
    assert_equal(-1000.00, recurring.amount)
    assert recurring.amount.negative?, "Income should have negative amount"
    assert_equal "USD", recurring.currency
    assert_equal "suggested", recurring.status
  end

  test "identify_patterns_for creates name-based recurring transactions for transactions without merchants" do
    # Create transactions without merchants (e.g., from CSV imports or standard accounts)
    [ 0, 1, 2 ].each do |months_ago|
      transaction = Transaction.create!(
        category: categories(:food_and_drink)
      )
      @account.entries.create!(
        date: months_ago.months.ago.beginning_of_month + 10.days,
        amount: 25.00,
        currency: "USD",
        name: "Local Coffee Shop",
        entryable: transaction
      )
    end

    assert_difference "@family.recurring_transactions.count", 1 do
      RecurringTransaction.identify_patterns_for!(@family)
    end

    recurring = @family.recurring_transactions.last
    assert_nil recurring.merchant
    assert_equal @account, recurring.account
    assert_equal "Local Coffee Shop", recurring.name
    assert_equal 25.00, recurring.amount
    assert_equal "USD", recurring.currency
    assert_equal "suggested", recurring.status
    assert_equal 3, recurring.occurrence_count
  end

  test "identify_patterns_for creates separate patterns for same merchant but different names" do
    # Create two different recurring transactions from the same merchant

    # First pattern: Netflix Standard
    [ 0, 1, 2 ].each do |months_ago|
      transaction = Transaction.create!(
        merchant: @merchant,
        category: categories(:food_and_drink)
      )
      @account.entries.create!(
        date: months_ago.months.ago.beginning_of_month + 5.days,
        amount: 15.99,
        currency: "USD",
        name: "Netflix Standard",
        entryable: transaction
      )
    end

    # Second pattern: Netflix Premium
    [ 0, 1, 2 ].each do |months_ago|
      transaction = Transaction.create!(
        merchant: @merchant,
        category: categories(:food_and_drink)
      )
      @account.entries.create!(
        date: months_ago.months.ago.beginning_of_month + 10.days,
        amount: 19.99,
        currency: "USD",
        name: "Netflix Premium",
        entryable: transaction
      )
    end

    # Should create 2 patterns - one for each amount
    assert_difference "@family.recurring_transactions.count", 2 do
      RecurringTransaction.identify_patterns_for!(@family)
    end
  end

  test "matching_transactions works with name-based recurring transactions" do
    # Skip when schema enforces NOT NULL merchant_id (branch-specific behavior)
    unless RecurringTransaction.columns_hash["merchant_id"].null
      skip "merchant_id is NOT NULL in this schema; name-based patterns disabled"
    end

    # Create transactions for pattern
    [ 0, 1, 2 ].each do |months_ago|
      transaction = Transaction.create!(
        category: categories(:food_and_drink)
      )
      @account.entries.create!(
        date: months_ago.months.ago.beginning_of_month + 15.days,
        amount: 50.00,
        currency: "USD",
        name: "Gym Membership",
        entryable: transaction
      )
    end

    RecurringTransaction.identify_patterns_for!(@family)
    recurring = @family.recurring_transactions.last

    # Verify matching transactions finds the correct entries
    matches = recurring.matching_transactions
    assert_equal 3, matches.size
    assert matches.all? { |entry| entry.name == "Gym Membership" }
  end

  test "matching_transactions rejects a same-day charge in an off-cycle month" do
    recurring = build_recurring(
      merchant: nil,
      name: "Quarterly water bill",
      amount: 90.00,
      anchor_date: Date.new(2026, 5, 15),
      last_occurrence_date: Date.new(2026, 5, 15),
      next_expected_date: Date.new(2026, 8, 15)
    )
    recurring.save!
    recurring.recurrence_rules.create!(frequency: "monthly", interval: 3, day_of_month: 15)

    entries = [ Date.new(2026, 8, 15), Date.new(2026, 7, 15) ].map do |date|
      @account.entries.create!(
        date: date,
        amount: 90.00,
        currency: "USD",
        name: "Quarterly water bill",
        entryable: Transaction.create!
      )
    end
    on_cycle, off_cycle = entries

    matches = recurring.matching_transactions.map(&:id)
    # Positive control: the on-cycle month's charge still matches.
    assert_includes matches, on_cycle.id
    # Same calendar day, off-cycle month: the day window alone would accept it.
    assert_not_includes matches, off_cycle.id
  end

  test "validation requires either merchant or name" do
    recurring = @family.recurring_transactions.build(
      account: @account,
      amount: 25.00,
      currency: "USD",
      expected_day_of_month: 5,
      last_occurrence_date: Date.current,
      next_expected_date: 1.month.from_now.to_date
    )

    assert_not recurring.valid?
    assert_includes recurring.errors[:base], "Either merchant or name must be present"
  end

  test "creating a bill with started_on enqueues the history backfill" do
    series = @family.recurring_transactions.create!(
      account: @account, name: "Backdated", amount: 80, currency: "USD",
      expected_day_of_month: Date.current.day, anchor_date: Date.current,
      last_occurrence_date: Date.current, next_expected_date: Date.current,
      status: "active", manual: true, started_on: 2.months.ago.to_date
    )

    assert_operator series.recurring_occurrences.count, :>, 0, "the create after_commit ran"
    assert_enqueued_with(job: BackfillRecurringHistoryJob, args: [ series.id, Date.current ])
  end

  test "started_on cannot be later than the next due date" do
    recurring = build_recurring(started_on: 2.months.from_now.to_date)

    assert_not recurring.valid?
    assert_includes recurring.errors[:started_on], "cannot be later than the next due date"
  end

  test "a persisted edit also cannot start after the next due date" do
    series = @family.recurring_transactions.create!(
      account: @account, name: "Dated", amount: 80, currency: "USD",
      expected_day_of_month: Date.current.day, anchor_date: Date.current,
      last_occurrence_date: Date.current, next_expected_date: Date.current + 5,
      status: "active", manual: true
    )

    series.started_on = Date.current + 10
    assert_not series.valid?
    assert_includes series.errors[:started_on], "cannot be later than the next due date"
  end

  test "started_on validates against the new schedule during a frequency edit" do
    travel_to Date.new(2026, 11, 10) do
      series = @family.recurring_transactions.create!(
        account: @account, name: "Dated", amount: 80, currency: "USD",
        expected_day_of_month: 5, anchor_date: Date.new(2026, 11, 5),
        last_occurrence_date: Date.new(2026, 10, 5), next_expected_date: Date.new(2026, 11, 5),
        status: "active", manual: true
      )
      series.expected_day_of_month = 25
      series.started_on = Date.new(2026, 11, 20)

      assert series.valid?, series.errors.full_messages.to_sentence
      series.save!

      # The old overdue November 5 row is kept by regeneration. A later rename
      # must not revalidate the unchanged start date against it.
      series.name = "Renamed"
      assert series.valid?, series.errors.full_messages.to_sentence
    end
  end

  test "a later status change does not revalidate an unchanged start date after a frequency edit" do
    travel_to Date.new(2026, 11, 10) do
      series = @family.recurring_transactions.create!(
        account: @account, name: "Dated", amount: 80, currency: "USD",
        expected_day_of_month: 5, anchor_date: Date.new(2026, 11, 5),
        last_occurrence_date: Date.new(2026, 10, 5), next_expected_date: Date.new(2026, 11, 5),
        status: "active", manual: true
      )
      series.expected_day_of_month = 25
      series.started_on = Date.new(2026, 11, 20)
      series.save!

      series.status = "paused"
      assert series.valid?, series.errors.full_messages.to_sentence
    end
  end

  test "a failed history enqueue does not abort the start-date update" do
    series = @family.recurring_transactions.create!(
      account: @account, name: "Queued", amount: 80, currency: "USD",
      expected_day_of_month: Date.current.day, anchor_date: Date.current,
      last_occurrence_date: Date.current, next_expected_date: Date.current,
      status: "active", manual: true
    )
    BackfillRecurringHistoryJob.stubs(:perform_later).raises(StandardError, "queue down")

    assert_nothing_raised { series.update!(started_on: 2.months.ago.to_date) }
  end

  test "an import activation does not reconstruct history before its rules land" do
    series = @family.recurring_transactions.create!(
      account: @account, name: "Imported paused", amount: 80, currency: "USD",
      expected_day_of_month: Date.current.day, anchor_date: Date.current,
      last_occurrence_date: Date.current, next_expected_date: Date.current,
      status: "paused", manual: true
    )
    series.update_column(:started_on, 2.months.ago.to_date)
    series.skip_started_on_backfill = true
    series.expects(:reconstruct_history!).never

    series.update!(status: "active")
  end

  test "resuming a paused bill with a start date queues its history reconstruction" do
    series = @family.recurring_transactions.create!(
      account: @account, name: "Resumed", amount: 80, currency: "USD",
      expected_day_of_month: Date.current.day, anchor_date: Date.current,
      last_occurrence_date: Date.current, next_expected_date: Date.current,
      status: "paused", manual: true
    )
    series.update_column(:started_on, 2.months.ago.to_date)

    assert_enqueued_with(job: BackfillRecurringHistoryJob, args: [ series.id, Date.current ]) do
      series.update!(status: "active")
    end
  end

  test "resuming a paused declared bill rebuilds its history when the queue is down" do
    past_payments("CITY WATER", 3)
    series = declare_bill("CITY WATER", run_history: false)
    series.update!(status: "paused")
    perform_enqueued_jobs(only: BackfillRecurringHistoryJob)
    assert_equal 0, confirmed_allocations_for(series), "a paused bill gets no history"

    BackfillRecurringHistoryJob.stubs(:perform_later).raises(StandardError, "queue down")
    assert_nothing_raised { series.update!(status: "active") }

    assert_equal 3, confirmed_allocations_for(series),
      "the inline fallback rebuilds the history the pause skipped"
  end

  test "clearing started_on on an active bill keeps non-historical arrears" do
    series = @family.recurring_transactions.create!(
      account: @account, name: "Active arrears", amount: 80, currency: "USD",
      expected_day_of_month: Date.current.day, anchor_date: Date.current,
      last_occurrence_date: Date.current, next_expected_date: Date.current,
      status: "active", manual: true, started_on: 2.months.ago.to_date
    )
    arrears = series.recurring_occurrences.create!(
      family: @family, original_due_on: 4.months.ago.to_date, due_on: 4.months.ago.to_date,
      currency: "USD", status: "scheduled", historical: false
    )
    generated_history = series.recurring_occurrences.create!(
      family: @family, original_due_on: 3.months.ago.to_date, due_on: 3.months.ago.to_date,
      currency: "USD", status: "scheduled", historical: true
    )

    assert_nothing_raised { series.update!(started_on: nil) }

    assert RecurringOccurrence.exists?(arrears.id), "genuine non-historical arrears must survive clearing started_on"
    assert_not RecurringOccurrence.exists?(generated_history.id), "generated historical rows should still be trimmed"
  end

  test "stale started_on job after clear does not invent past debt" do
    series = @family.recurring_transactions.create!(
      account: @account, name: "Stale clear job", amount: 80, currency: "USD",
      expected_day_of_month: 15, anchor_date: 6.months.ago.to_date,
      last_occurrence_date: Date.current, next_expected_date: Date.current.next_month,
      status: "active", manual: true, started_on: 2.months.ago.to_date
    )
    arrear = series.recurring_occurrences.create!(
      family: @family, original_due_on: 5.months.ago.to_date, due_on: 5.months.ago.to_date,
      currency: "USD", status: "scheduled", historical: false
    )

    series.update_column(:started_on, nil)
    BackfillRecurringHistoryJob.perform_now(series.id, Date.current, prune: false)

    assert RecurringOccurrence.exists?(arrear.id), "genuine arrear must survive stale replay"
    invented = series.recurring_occurrences.where("original_due_on < ?", series.current_cycle_start || Date.current)
                                           .where.not(id: arrear.id)
    assert_empty invented, "stale started_on job must not generate ordinary past debt after clear"
  end

  test "clearing the start date on a paused bill only trims history when the queue is down" do
    series = @family.recurring_transactions.create!(
      account: @account, name: "Paused rent", amount: 80, currency: "USD",
      expected_day_of_month: Date.current.day, anchor_date: Date.current,
      last_occurrence_date: Date.current, next_expected_date: Date.current,
      status: "paused", manual: true, started_on: 2.months.ago.to_date
    )
    unpaid = series.recurring_occurrences.create!(
      family: @family, original_due_on: 4.months.ago.to_date, due_on: 4.months.ago.to_date,
      currency: "USD", status: "scheduled", historical: false
    )
    old_history = series.recurring_occurrences.create!(
      family: @family, original_due_on: 3.months.ago.to_date, due_on: 3.months.ago.to_date,
      currency: "USD", status: "scheduled", historical: true
    )

    BackfillRecurringHistoryJob.stubs(:perform_later).raises(StandardError, "queue down")
    assert_nothing_raised { series.update!(started_on: nil) }

    assert RecurringOccurrence.exists?(unpaid.id),
      "a non-historical unpaid cycle is prior debt, not generated history"
    assert_not RecurringOccurrence.exists?(old_history.id),
      "unallocated open history is still trimmed"
  end

  test "moving started_on forward releases stale auto-matched historical links" do
    series = @family.recurring_transactions.create!(
      account: @account, name: "Trimmed water", amount: 80, currency: "USD",
      expected_day_of_month: Date.current.day, anchor_date: Date.current,
      last_occurrence_date: Date.current, next_expected_date: Date.current,
      status: "active", manual: true, started_on: 4.months.ago.to_date
    )
    occurrence = series.recurring_occurrences.create!(
      family: @family, original_due_on: 3.months.ago.to_date, due_on: 3.months.ago.to_date,
      currency: "USD", status: "scheduled", historical: true, expected_amount: 80
    )
    entry = @account.entries.create!(
      date: occurrence.due_on, amount: 80, currency: "USD", name: "Trimmed water",
      entryable: Transaction.new
    )
    occurrence.allocations.create!(
      entry: entry,
      allocated_amount: 80,
      source_amount: 80,
      source_currency: "USD",
      currency: "USD",
      paid_on: entry.date,
      state: "confirmed",
      source: "auto_matched",
      match_confidence: 1.0,
      match_signals: {}
    )

    perform_enqueued_jobs only: BackfillRecurringHistoryJob do
      series.update!(started_on: 2.months.ago.to_date)
    end

    assert_nil RecurringAllocation.find_by(recurring_occurrence_id: occurrence.id)
    assert_not RecurringOccurrence.exists?(occurrence.id)
  end

  test "resuming an inactive bill with a start date queues its history reconstruction" do
    series = @family.recurring_transactions.create!(
      account: @account, name: "Resumed inactive", amount: 80, currency: "USD",
      expected_day_of_month: Date.current.day, anchor_date: Date.current,
      last_occurrence_date: Date.current, next_expected_date: Date.current,
      status: "inactive", manual: true
    )
    series.update_column(:started_on, 2.months.ago.to_date)

    assert_enqueued_with(job: BackfillRecurringHistoryJob, args: [ series.id, Date.current ]) do
      series.update!(status: "active")
    end
  end

  test "clearing or negating end_after_count returns validation errors instead of raising" do
    travel_to Date.new(2026, 11, 10) do
      series = @family.recurring_transactions.create!(
        account: @account, name: "Installment", amount: 80, currency: "USD",
        bill_type: "installment", end_mode: "after_count", end_after_count: 6,
        anchor_date: Date.new(2026, 11, 15), expected_day_of_month: 15,
        last_occurrence_date: Date.new(2026, 10, 15), next_expected_date: Date.new(2026, 11, 15),
        status: "active", manual: true, started_on: Date.new(2026, 11, 15)
      )

      series.end_after_count = nil
      assert_nothing_raised { series.valid? }
      assert series.errors.key?(:end_after_count)

      series.end_after_count = -1
      assert_nothing_raised { series.valid? }
      assert series.errors.key?(:end_after_count)
    end
  end

  test "started_on validates against replacement rules only during a frequency edit" do
    travel_to Date.new(2026, 11, 10) do
      series = @family.recurring_transactions.create!(
        account: @account, name: "Weekly", amount: 80, currency: "USD",
        expected_day_of_month: 9, anchor_date: Date.new(2026, 11, 9),
        last_occurrence_date: Date.new(2026, 11, 9), next_expected_date: Date.new(2026, 11, 16),
        status: "active", manual: true
      )
      series.recurrence_rules.create!(frequency: "weekly", interval: 1, weekday: 1, position: 0)
      series.reload

      RecurringTransaction::FrequencyPreset.apply(series, preset: "monthly", day_of_month: 25)
      series.started_on = Date.new(2026, 11, 20)

      assert series.valid?, series.errors.full_messages.to_sentence
      series.save!
    end
  end

  test "a failed history enqueue reconciles the start date in the request" do
    past_payments("CITY WATER", 3)
    series = @family.recurring_transactions.create!(
      name: "CITY WATER", account: @account, amount: 80, currency: "USD",
      expected_day_of_month: 9, anchor_date: Date.current.next_month.change(day: 9),
      last_occurrence_date: Date.current, next_expected_date: Date.current.next_month.change(day: 9),
      status: "active", manual: true
    )
    BackfillRecurringHistoryJob.stubs(:perform_later).raises(StandardError, "queue down")

    assert_nothing_raised { series.update!(started_on: 4.months.ago.to_date) }

    assert_operator confirmed_allocations_for(series), :>, 0,
      "the history runs in the request when it cannot be queued"
  end

  test "a stale next expected date does not reject a persisted start date" do
    series = @family.recurring_transactions.create!(
      account: @account, name: "Dated", amount: 80, currency: "USD",
      expected_day_of_month: Date.current.day, anchor_date: Date.current,
      last_occurrence_date: Date.current, next_expected_date: Date.new(2020, 1, 1),
      status: "active", manual: true
    )
    series.recurring_occurrences.delete_all
    series.started_on = 3.months.ago.to_date

    assert series.valid?, series.errors.full_messages.to_sentence
  end

  test "reconstruct history reloads started_on after another edit" do
    series = @family.recurring_transactions.create!(
      account: @account, name: "Reloaded", amount: 80, currency: "USD",
      expected_day_of_month: Date.current.day, anchor_date: Date.current,
      last_occurrence_date: Date.current, next_expected_date: Date.current,
      status: "active", manual: true
    )
    stale = RecurringTransaction.find(series.id)
    series.update_column(:started_on, 2.years.ago.to_date)

    assert stale.reconstruct_history!
    assert series.recurring_occurrences.where(historical: true).exists?,
      "the job must use the latest start date, not the one loaded before the lock"
  end

  test "started_on cannot precede an installment plan's anchor" do
    recurring = build_recurring(
      bill_type: "installment",
      end_mode: "after_count",
      end_after_count: 6,
      anchor_date: 1.month.from_now.to_date,
      started_on: 1.year.ago.to_date
    )

    assert_not recurring.valid?
    assert_includes recurring.errors[:started_on], "cannot be earlier than the first occurrence of this plan"
  end

  test "current occurrence ignores historical cycles" do
    series = @family.recurring_transactions.create!(
      account: @account, name: "Rent", amount: 100, currency: "USD",
      expected_day_of_month: Date.current.day, anchor_date: Date.current,
      last_occurrence_date: Date.current, next_expected_date: Date.current,
      status: "active", manual: true
    )
    current = series.recurring_occurrences.order(:due_on).first
    series.recurring_occurrences.create!(
      family: @family, original_due_on: 2.months.ago.to_date, due_on: 2.months.ago.to_date,
      currency: "USD", status: "scheduled", historical: true
    )

    assert_equal current, series.current_occurrence
    assert_equal current, series.next_open_occurrence

    series.recurring_occurrences.load
    assert_equal current, series.next_open_occurrence
  end

  test "current occurrence does not fall back to an old historical cycle" do
    series = @family.recurring_transactions.create!(
      account: @account, name: "Rent", amount: 100, currency: "USD",
      expected_day_of_month: Date.current.day, anchor_date: Date.current,
      last_occurrence_date: Date.current, next_expected_date: Date.current,
      status: "active", manual: true
    )
    series.recurring_occurrences.delete_all
    series.recurring_occurrences.create!(
      family: @family, original_due_on: 2.months.ago.to_date, due_on: 2.months.ago.to_date,
      currency: "USD", status: "scheduled", historical: true
    )

    assert_nil series.current_occurrence
  end

  test "moving started_on later removes only unallocated history" do
    series = @family.recurring_transactions.create!(
      account: @account, name: "Rent", amount: 100, currency: "USD",
      expected_day_of_month: Date.current.day, anchor_date: Date.current,
      last_occurrence_date: Date.current, next_expected_date: Date.current,
      status: "active", manual: true
    )
    old = series.recurring_occurrences.create!(
      family: @family, original_due_on: 4.months.ago.to_date, due_on: 4.months.ago.to_date,
      currency: "USD", status: "scheduled", historical: true
    )
    paid = series.recurring_occurrences.create!(
      family: @family, original_due_on: 3.months.ago.to_date, due_on: 3.months.ago.to_date,
      currency: "USD", status: "scheduled", historical: true
    )
    paid.allocations.create!(allocated_amount: 100, currency: "USD", source: "user_created")

    series.update_column(:started_on, 2.months.ago.to_date)
    series.trim_unallocated_history_before_started_on!

    assert_not RecurringOccurrence.exists?(old.id)
    assert RecurringOccurrence.exists?(paid.id), "a recorded payment keeps its month"
  end

  test "clearing started_on removes open history but keeps recorded payments" do
    series = @family.recurring_transactions.create!(
      account: @account, name: "Rent", amount: 100, currency: "USD",
      expected_day_of_month: Date.current.day, anchor_date: Date.current,
      last_occurrence_date: Date.current, next_expected_date: Date.current,
      status: "active", manual: true
    )
    open = series.recurring_occurrences.create!(
      family: @family, original_due_on: 4.months.ago.to_date, due_on: 4.months.ago.to_date,
      currency: "USD", status: "scheduled", historical: true
    )
    paid = series.recurring_occurrences.create!(
      family: @family, original_due_on: 3.months.ago.to_date, due_on: 3.months.ago.to_date,
      currency: "USD", status: "scheduled", historical: true
    )
    paid.allocations.create!(allocated_amount: 100, currency: "USD", source: "user_created")

    series.update_column(:started_on, nil)
    series.trim_unallocated_history_before_started_on!

    assert_not RecurringOccurrence.exists?(open.id)
    assert RecurringOccurrence.exists?(paid.id), "a recorded payment keeps its month"
  end

  test "both merchant-based and name-based patterns can coexist" do
    # Skip when schema enforces NOT NULL merchant_id (branch-specific behavior)
    unless RecurringTransaction.columns_hash["merchant_id"].null
      skip "merchant_id is NOT NULL in this schema; name-based patterns disabled"
    end

    # Create merchant-based pattern
    [ 0, 1, 2 ].each do |months_ago|
      transaction = Transaction.create!(
        merchant: @merchant,
        category: categories(:food_and_drink)
      )
      @account.entries.create!(
        date: months_ago.months.ago.beginning_of_month + 5.days,
        amount: 15.99,
        currency: "USD",
        name: "Netflix Subscription",
        entryable: transaction
      )
    end

    # Create name-based pattern (no merchant)
    [ 0, 1, 2 ].each do |months_ago|
      transaction = Transaction.create!(
        category: categories(:one)
      )
      @account.entries.create!(
        date: months_ago.months.ago.beginning_of_month + 1.days,
        amount: 1200.00,
        currency: "USD",
        name: "Monthly Rent",
        entryable: transaction
      )
    end

    assert_difference "@family.recurring_transactions.count", 2 do
      RecurringTransaction.identify_patterns_for!(@family)
    end

    # Verify both types exist
    merchant_based = @family.recurring_transactions.where.not(merchant_id: nil).first
    name_based = @family.recurring_transactions.where(merchant_id: nil).first

    assert merchant_based.present?
    assert_equal @merchant, merchant_based.merchant

    assert name_based.present?
    assert_equal "Monthly Rent", name_based.name
  end

  # Manual recurring transaction tests
  test "create_from_transaction creates a manual recurring transaction" do
    transaction = Transaction.create!(
      merchant: @merchant,
      category: categories(:food_and_drink)
    )
    entry = @account.entries.create!(
      date: 2.months.ago,
      amount: 50.00,
      currency: "USD",
      name: "Test Transaction",
      entryable: transaction
    )

    recurring = nil
    assert_difference "@family.recurring_transactions.count", 1 do
      recurring = RecurringTransaction.create_from_transaction(transaction)
    end

    assert recurring.present?
    assert recurring.manual?
    assert_equal @merchant, recurring.merchant
    assert_equal @account, recurring.account
    assert_equal 50.00, recurring.amount
    assert_equal "USD", recurring.currency
    assert_equal 2.months.ago.day, recurring.expected_day_of_month
    assert_equal "active", recurring.status
    assert_equal 1, recurring.occurrence_count
    # Next expected date should be in the future (either this month or next month)
    assert recurring.next_expected_date >= Date.current
  end

  test "create_from_transaction takes the transaction's category" do
    transaction = Transaction.create!(merchant: @merchant, category: categories(:food_and_drink))
    @account.entries.create!(
      date: 2.months.ago, amount: 50.00, currency: "USD", name: "Test Transaction", entryable: transaction
    )

    recurring = RecurringTransaction.create_from_transaction(transaction)

    assert_equal categories(:food_and_drink), recurring.category
  end

  test "create_from_transaction leaves an inflow uncategorised" do
    transaction = Transaction.create!(merchant: @merchant, category: categories(:income))
    @account.entries.create!(
      date: 2.months.ago, amount: -1840.00, currency: "USD", name: "Payroll", entryable: transaction
    )

    recurring = RecurringTransaction.create_from_transaction(transaction)

    assert_equal "income", recurring.bill_type
    assert_nil recurring.category_id
  end

  test "create_from_transaction automatically calculates amount variance from history" do
    # Create multiple historical transactions with varying amounts on the same day of month
    amounts = [ 90.00, 100.00, 110.00, 120.00 ]
    amounts.each_with_index do |amount, i|
      transaction = Transaction.create!(
        merchant: @merchant,
        category: categories(:food_and_drink)
      )
      @account.entries.create!(
        date: (amounts.size - i).months.ago.beginning_of_month + 14.days, # Day 15
        amount: amount,
        currency: "USD",
        name: "Test Transaction",
        entryable: transaction
      )
    end

    # Mark the most recent one as recurring (find the 120.00 entry we created last)
    most_recent_entry = @account.entries.where(amount: 120.00, currency: "USD").order(date: :desc).first
    recurring = RecurringTransaction.create_from_transaction(most_recent_entry.transaction)

    assert recurring.manual?
    assert_equal @account, recurring.account
    assert_equal 90.00, recurring.expected_amount_min
    assert_equal 120.00, recurring.expected_amount_max
    assert_equal 105.00, recurring.expected_amount_avg # (90 + 100 + 110 + 120) / 4
    assert_equal 4, recurring.occurrence_count
    # Next expected date should be in the future
    assert recurring.next_expected_date >= Date.current
  end

  test "create_from_transaction with single transaction sets fixed amount" do
    transaction = Transaction.create!(
      merchant: @merchant,
      category: categories(:food_and_drink)
    )
    entry = @account.entries.create!(
      date: 1.month.ago,
      amount: 50.00,
      currency: "USD",
      name: "Test Transaction",
      entryable: transaction
    )

    recurring = RecurringTransaction.create_from_transaction(transaction)

    assert recurring.manual?
    assert_equal @account, recurring.account
    assert_equal 50.00, recurring.expected_amount_min
    assert_equal 50.00, recurring.expected_amount_max
    assert_equal 50.00, recurring.expected_amount_avg
    assert_equal 1, recurring.occurrence_count
    # Next expected date should be in the future
    assert recurring.next_expected_date >= Date.current
  end

  test "create_from_transaction does not blend a distinct same-day charge type into the variance band" do
    # Mirrors a real production case: two genuinely different charges from
    # the same merchant, same day (a small fee alongside a larger due),
    # ~6.5x apart -- not one fluctuating payment.
    fee_transaction = Transaction.create!(merchant: @merchant, category: categories(:food_and_drink))
    fee_entry = @account.entries.create!(
      date: 1.month.ago.beginning_of_month + 14.days,
      amount: 3.00,
      currency: "USD",
      name: "Test Transaction",
      entryable: fee_transaction
    )

    due_transaction = Transaction.create!(merchant: @merchant, category: categories(:food_and_drink))
    @account.entries.create!(
      date: 1.month.ago.beginning_of_month + 14.days,
      amount: 19.68,
      currency: "USD",
      name: "Test Transaction",
      entryable: due_transaction
    )

    recurring = RecurringTransaction.create_from_transaction(fee_entry.transaction)

    assert_equal 3.00, recurring.expected_amount_min
    assert_equal 3.00, recurring.expected_amount_max
    assert_equal 3.00, recurring.expected_amount_avg
    assert_equal 1, recurring.occurrence_count
  end

  test "create_from_transaction collides on an identical series and still forks a different price tier" do
    first_transaction = Transaction.create!(merchant: @merchant, category: categories(:food_and_drink))
    @account.entries.create!(
      date: 2.months.ago,
      amount: 50.00,
      currency: "USD",
      name: "Test Transaction",
      entryable: first_transaction
    )

    recurring = RecurringTransaction.create_from_transaction(first_transaction)
    assert_equal "50.0", recurring.dedup_scope, "the amount is stamped before the first insert"

    # An identical series (same identity, same amount) must hit the unique
    # index on the first insert, not slip past it as a stamped duplicate.
    duplicate_transaction = Transaction.create!(merchant: @merchant, category: categories(:food_and_drink))
    @account.entries.create!(
      date: 1.month.ago,
      amount: 50.00,
      currency: "USD",
      name: "Test Transaction",
      entryable: duplicate_transaction
    )

    assert_no_difference "@family.recurring_transactions.count" do
      assert_raises ActiveRecord::RecordNotUnique do
        RecurringTransaction.create_from_transaction(duplicate_transaction)
      end
    end

    # A different amount is a legitimate second tier from the same biller and
    # still forks a sibling series.
    tier_transaction = Transaction.create!(merchant: @merchant, category: categories(:food_and_drink))
    @account.entries.create!(
      date: 1.month.ago,
      amount: 80.00,
      currency: "USD",
      name: "Test Transaction",
      entryable: tier_transaction
    )

    assert_difference "@family.recurring_transactions.count", 1 do
      tier = RecurringTransaction.create_from_transaction(tier_transaction)
      assert_equal "80.0", tier.dedup_scope
    end
  end

  test "amount_within_variance_band? allows up to 2x and excludes beyond" do
    assert RecurringTransaction.amount_within_variance_band?(199, 100)
    assert_not RecurringTransaction.amount_within_variance_band?(201, 100)
    assert RecurringTransaction.amount_within_variance_band?(50, 100) # halved is still within band
    assert_not RecurringTransaction.amount_within_variance_band?(49, 100)
  end

  test "amount_within_variance_band? handles a zero anchor without dividing by zero" do
    assert RecurringTransaction.amount_within_variance_band?(0, 0)
    assert_not RecurringTransaction.amount_within_variance_band?(5, 0)
  end

  test "amount_within_variance_band? does not match across a sign mismatch" do
    assert_not RecurringTransaction.amount_within_variance_band?(50, -50)
    assert_not RecurringTransaction.amount_within_variance_band?(-10, 100)
  end

  # The check behind "Create bill" and "Mark as recurring" on a transaction:
  # is there already a bill this payment belongs to? It has to see detected
  # bills as well as hand-made ones. A declared bill is keyed by name and a
  # detected one by merchant, so no unique index collides between the two.
  test "covering finds a detected merchant-keyed bill" do
    setup_covering_family
    entry = create_transaction(account: @account, amount: 100, merchant: @merchant, name: "BETASHARES DIRECT DEBIT")
    detected = covering_series(merchant: @merchant, amount: 100, manual: false)

    assert_equal detected, @family.recurring_transactions.covering(entry)
  end

  test "covering finds a hand-made bill keyed by name" do
    setup_covering_family
    entry = create_transaction(account: @account, amount: 50, name: "Netflix")
    declared = covering_series(name: "Netflix", amount: 50)

    assert_equal declared, @family.recurring_transactions.covering(entry)
  end

  # "Create bill" names the bill after the merchant, not the bank's text, so a
  # declared bill made that way has to be found from the merchant's name.
  test "covering finds a declared bill named after the entry's merchant" do
    setup_covering_family
    entry = create_transaction(account: @account, amount: 100, merchant: @merchant, name: "BETASHARES DIRECT DEBIT 123")
    declared = covering_series(name: "  betashares ", amount: 100)

    assert_equal declared, @family.recurring_transactions.covering(entry)
  end

  test "covering finds a bill through a learned name alias" do
    setup_covering_family
    entry = create_transaction(account: @account, amount: 75, name: "FNB App Payment To Golf Cart")
    renamed = covering_series(name: "GOLF CART", amount: 75)
    renamed.update!(matcher_hints: { "name_aliases" => [ "FNB APP PAYMENT TO GOLF CART" ] })

    assert_equal renamed, @family.recurring_transactions.covering(entry)
  end

  # A rename keeps the bank text as the detected name, so the bill still
  # covers the transaction it was made from.
  test "covering finds a renamed bill through its detected name" do
    setup_covering_family
    entry = create_transaction(account: @account, amount: 40, name: "CITY WATER 0042")
    bill = covering_series(name: "CITY WATER 0042", amount: 40)
    bill.update!(name: "Water")
    assert_equal "CITY WATER 0042", bill.reload.matcher_hints["detected_name"], "precondition: the rename kept the detected name"

    assert_equal bill, @family.recurring_transactions.covering(entry)
  end

  test "covering finds an accountless bill from any account" do
    setup_covering_family
    entry = create_transaction(account: @account, amount: 100, merchant: @merchant)
    accountless = covering_series(merchant: @merchant, amount: 100, account: nil)

    assert_equal accountless, @family.recurring_transactions.covering(entry)
  end

  # The payment is already paying a bill whose identity it does not share
  # (a renamed bill, a payment linked by hand), so only the allocation says so.
  test "covering finds the bill an entry is already allocated to" do
    setup_covering_family
    entry = create_transaction(account: @account, amount: 1200, name: "TRANSFER 4471")
    rent = covering_series(name: "Rent", amount: 1200, manual: false)
    rent.recurring_occurrences.order(:due_on).first.allocations.create!(
      entry: entry, allocated_amount: 1200, currency: "USD", source: "user_created"
    )

    assert_equal rent, @family.recurring_transactions.covering(entry)
  end

  # Both edges of the shared variance band: inclusive at 2x and at half, so a
  # second price tier from one biller (outside it) stays creatable.
  test "covering treats the variance band as inclusive at both edges" do
    setup_covering_family
    covering_series(merchant: @merchant, amount: 100, manual: false)

    covered = [ 50, 150, 200 ].map { |amount| create_transaction(account: @account, amount: amount, merchant: @merchant) }
    uncovered = [ 49.99, 201 ].map { |amount| create_transaction(account: @account, amount: amount, merchant: @merchant) }

    covered.each { |entry| assert_not_nil @family.recurring_transactions.covering(entry), "#{entry.amount} is inside the band" }
    uncovered.each { |entry| assert_nil @family.recurring_transactions.covering(entry), "#{entry.amount} is a different price tier" }
  end

  test "covering ignores a bill on another account" do
    setup_covering_family
    other_account = @family.accounts.create! name: "Other", balance: 0, currency: "USD", accountable: Depository.new
    entry = create_transaction(account: @account, amount: 100, merchant: @merchant)
    covering_series(merchant: @merchant, amount: 100, account: other_account)

    assert_nil @family.recurring_transactions.covering(entry)
  end

  test "covering ignores a bill for another merchant" do
    setup_covering_family
    entry = create_transaction(account: @account, amount: 100, merchant: @merchant, name: "Betashares")
    covering_series(merchant: @family.merchants.create!(name: "Other Merchant"), amount: 100)

    assert_nil @family.recurring_transactions.covering(entry)
  end

  test "covering ignores a bill in another currency" do
    setup_covering_family
    entry = create_transaction(account: @account, amount: 100, merchant: @merchant)
    covering_series(merchant: @merchant, amount: 100, currency: "EUR")

    assert_nil @family.recurring_transactions.covering(entry)
  end

  test "covering ignores a series of the opposite sign" do
    setup_covering_family
    outflow = create_transaction(account: @account, amount: 100, merchant: @merchant)
    inflow = create_transaction(account: @account, amount: -100, merchant: @merchant)
    covering_series(merchant: @merchant, amount: -100, dedup_scope: "income")

    assert_nil @family.recurring_transactions.covering(outflow)
    assert_not_nil @family.recurring_transactions.covering(inflow)
  end

  test "covering ignores an ended bill" do
    setup_covering_family
    entry = create_transaction(account: @account, amount: 100, merchant: @merchant)
    covering_series(merchant: @merchant, amount: 100, status: "ended")

    assert_nil @family.recurring_transactions.covering(entry)
  end

  # "Not this one" on a suggested match records the pair so the matcher never
  # proposes it again. The same answer has to free the payment here, or it
  # could never become a bill of its own. The rejection names one payment, so
  # the bill still covers the next one.
  test "covering skips a bill the user rejected for this payment" do
    setup_covering_family
    entry = create_transaction(account: @account, amount: 100, merchant: @merchant)
    next_payment = create_transaction(account: @account, amount: 100, merchant: @merchant)
    rejected = covering_series(merchant: @merchant, amount: 100, manual: false, status: "suggested")
    assert_equal rejected, @family.recurring_transactions.covering(entry), "precondition: the bill covers the payment before the rejection"

    RecurringMatchRejection.create!(recurring_transaction: rejected, entry: entry)

    assert_nil @family.recurring_transactions.covering(entry)
    assert_equal rejected, @family.recurring_transactions.covering(next_payment)
  end

  # A merchant-keyed bill matches on the merchant, as the matcher does: a
  # merchant-less charge that only shares the text is not its payment.
  test "covering does not match a merchant-keyed bill on name alone" do
    setup_covering_family
    covering_series(merchant: @merchant, amount: 100)
    entry = create_transaction(account: @account, amount: 100, name: "Betashares")

    assert_nil @family.recurring_transactions.covering(entry)
  end

  # An accountless series passes the account filter from any family, so the
  # family pin is what keeps another family's bill out even when unscoped.
  test "covering never returns another family's bill" do
    setup_covering_family
    entry = create_transaction(account: @account, amount: 50, name: "Netflix")
    families(:dylan_family).recurring_transactions.create!(
      account: nil, name: "Netflix", amount: 50, currency: "USD",
      expected_day_of_month: Date.current.day, last_occurrence_date: 1.month.ago.to_date,
      next_expected_date: Date.current, status: "active", manual: true, occurrence_count: 1
    )

    assert_nil RecurringTransaction.covering(entry)
  end

  # The unique indexes ignore status, so a series create_from_transaction
  # would collide with is found whatever state it is in, even when covering
  # (which skips ended series) does not see it. Built from a real create, so
  # the lookup and the index cannot disagree on the key.
  test "identity_taken_by finds the row create_from_transaction would collide with" do
    setup_covering_family
    [
      create_transaction(account: @account, amount: 100, merchant: @merchant),
      create_transaction(account: @account, amount: 40, name: "CITY WATER 0042")
    ].each do |entry|
      transaction = entry.entryable
      assert_nil RecurringTransaction.identity_taken_by(transaction), "nothing holds the key yet"

      created = RecurringTransaction.create_from_transaction(transaction)
      created.update!(status: "ended")

      assert_nil @family.recurring_transactions.covering(entry), "precondition: covering skips the ended series"
      assert_equal created, RecurringTransaction.identity_taken_by(transaction)
      assert_raises(ActiveRecord::RecordNotUnique) do
        RecurringTransaction.transaction(requires_new: true) { RecurringTransaction.create_from_transaction(transaction) }
      end
    end
  end

  # dedup_scope carries the amount, so another price tier is a new key.
  test "identity_taken_by leaves another price tier free" do
    setup_covering_family
    RecurringTransaction.create_from_transaction(create_transaction(account: @account, amount: 100, merchant: @merchant).entryable)
    other_tier = create_transaction(account: @account, amount: 120, merchant: @merchant).entryable

    assert_nil RecurringTransaction.identity_taken_by(other_tier)
  end

  # The matcher never pays an ordinary bill with a transfer leg, so neither
  # does this check by name or merchant. A leg already allocated to a series
  # is still covered by it.
  test "covering does not match a transfer leg to a bill by identity" do
    setup_covering_family
    # The bill first: declaring it after the charge would link the charge,
    # and a linked charge is covered by its allocation, not by identity.
    bill = covering_series(name: "Netflix", amount: 50)
    entry = create_transaction(account: @account, amount: 50, name: "Netflix")
    assert_equal bill, @family.recurring_transactions.covering(entry), "precondition: the ordinary charge is covered"

    entry.entryable.update!(kind: "funds_movement")

    assert_nil @family.recurring_transactions.covering(entry.reload)

    bill.recurring_occurrences.order(:due_on).first.allocations.create!(
      entry: entry, allocated_amount: 50, currency: "USD", source: "user_created"
    )

    assert_equal bill, @family.recurring_transactions.covering(entry)
  end

  # A recurring transfer is identified by its account pair, never by name, as
  # in the matcher, so a same-named charge is not its payment.
  test "covering ignores a recurring transfer" do
    setup_covering_family
    savings = @family.accounts.create! name: "Savings", balance: 0, currency: "USD", accountable: Depository.new
    entry = create_transaction(account: @account, amount: 100, name: "Savings top-up")
    @family.recurring_transactions.create!(
      account: @account, destination_account: savings, name: "Savings top-up", amount: 100, currency: "USD",
      expected_day_of_month: Date.current.day, last_occurrence_date: 1.month.ago.to_date,
      next_expected_date: Date.current, status: "active", manual: true, occurrence_count: 1
    )

    assert_nil @family.recurring_transactions.covering(entry)
  end

  test "matching_transactions with amount variance matches within range" do
    # Create manual recurring with variance for day 15 of the month
    recurring = @family.recurring_transactions.create!(
      account: @account,
      merchant: @merchant,
      amount: 100.00,
      currency: "USD",
      expected_day_of_month: 15,
      last_occurrence_date: 1.month.ago,
      next_expected_date: Date.current.next_month.beginning_of_month + 14.days,
      status: "active",
      manual: true,
      expected_amount_min: 80.00,
      expected_amount_max: 120.00,
      expected_amount_avg: 100.00
    )

    # Create transactions with varying amounts on day 14 (within +/-2 days of day 15)
    transaction_within_range = Transaction.create!(merchant: @merchant, category: categories(:food_and_drink))
    entry_within = @account.entries.create!(
      date: Date.current.next_month.beginning_of_month + 13.days, # Day 14
      amount: 90.00,
      currency: "USD",
      name: "Test Transaction",
      entryable: transaction_within_range
    )

    transaction_outside_range = Transaction.create!(merchant: @merchant, category: categories(:food_and_drink))
    entry_outside = @account.entries.create!(
      date: Date.current.next_month.beginning_of_month + 14.days, # Day 15
      amount: 150.00,
      currency: "USD",
      name: "Test Transaction",
      entryable: transaction_outside_range
    )

    matches = recurring.matching_transactions
    assert_includes matches, entry_within
    assert_not_includes matches, entry_outside
  end

  test "should_be_inactive? has longer threshold for manual recurring" do
    # Manual recurring - 6 months threshold
    manual_recurring = @family.recurring_transactions.create!(
      account: @account,
      merchant: @merchant,
      amount: 50.00,
      currency: "USD",
      expected_day_of_month: 15,
      last_occurrence_date: 5.months.ago,
      next_expected_date: 15.days.from_now,
      status: "active",
      manual: true
    )

    # Auto recurring - 2 months threshold. A second series on the same
    # identity carries a dedup_scope discriminator now that amount is no
    # longer part of the unique indexes.
    auto_recurring = @family.recurring_transactions.create!(
      account: @account,
      merchant: @merchant,
      amount: 60.00,
      dedup_scope: "60.0",
      currency: "USD",
      expected_day_of_month: 15,
      last_occurrence_date: 3.months.ago,
      next_expected_date: 15.days.from_now,
      status: "active",
      manual: false
    )

    assert_not manual_recurring.should_be_inactive?
    assert auto_recurring.should_be_inactive?
  end

  test "update_amount_variance updates min/max/avg correctly" do
    recurring = @family.recurring_transactions.create!(
      account: @account,
      merchant: @merchant,
      amount: 100.00,
      currency: "USD",
      expected_day_of_month: 15,
      last_occurrence_date: Date.current,
      next_expected_date: 1.month.from_now,
      status: "active",
      manual: true,
      occurrence_count: 1
    )

    # Record first occurrence with amount variance
    recurring.record_occurrence!(Date.current, 100.00)
    assert_equal 100.00, recurring.expected_amount_min.to_f
    assert_equal 100.00, recurring.expected_amount_max.to_f
    assert_equal 100.00, recurring.expected_amount_avg.to_f

    # Record second occurrence with different amount
    recurring.record_occurrence!(1.month.from_now, 120.00)
    assert_equal 100.00, recurring.expected_amount_min.to_f
    assert_equal 120.00, recurring.expected_amount_max.to_f
    assert_in_delta 110.00, recurring.expected_amount_avg.to_f, 0.01

    # Record third occurrence with lower amount
    recurring.record_occurrence!(2.months.from_now, 90.00)
    assert_equal 90.00, recurring.expected_amount_min.to_f
    assert_equal 120.00, recurring.expected_amount_max.to_f
    assert_in_delta 103.33, recurring.expected_amount_avg.to_f, 0.01
  end

  test "identify_patterns_for updates variance for manual recurring transactions" do
    # Create a manual recurring transaction with initial variance
    manual_recurring = @family.recurring_transactions.create!(
      account: @account,
      merchant: @merchant,
      amount: 50.00,
      currency: "USD",
      expected_day_of_month: 15,
      last_occurrence_date: 3.months.ago,
      next_expected_date: 1.month.from_now,
      status: "active",
      manual: true,
      occurrence_count: 1,
      expected_amount_min: 50.00,
      expected_amount_max: 50.00,
      expected_amount_avg: 50.00
    )

    # Create new transactions with varying amounts that would match the pattern
    amounts = [ 45.00, 55.00, 60.00 ]
    amounts.each_with_index do |amount, i|
      transaction = Transaction.create!(
        merchant: @merchant,
        category: categories(:food_and_drink)
      )
      @account.entries.create!(
        date: (amounts.size - i).months.ago.beginning_of_month + 14.days,
        amount: amount,
        currency: "USD",
        name: "Test Transaction",
        entryable: transaction
      )
    end

    # Run pattern identification
    assert_no_difference "@family.recurring_transactions.count" do
      RecurringTransaction.identify_patterns_for!(@family)
    end

    # Manual recurring should be updated with new variance
    manual_recurring.reload
    assert manual_recurring.manual?
    assert_equal 45.00, manual_recurring.expected_amount_min
    assert_equal 60.00, manual_recurring.expected_amount_max
    assert_in_delta 53.33, manual_recurring.expected_amount_avg.to_f, 0.01 # (45 + 55 + 60) / 3
    assert manual_recurring.occurrence_count > 1
  end

  test "identify_patterns_for does not re-blend a distinct charge type into an existing manual recurring transaction" do
    # Mirrors the real production corruption: a manual recurring row seeded
    # at 3.00 must not have its variance widened by a same-day, same-merchant
    # 19.68 entry when the periodic identification job runs.
    manual_recurring = @family.recurring_transactions.create!(
      account: @account,
      merchant: @merchant,
      amount: 3.00,
      currency: "USD",
      expected_day_of_month: 15,
      last_occurrence_date: 3.months.ago,
      next_expected_date: 1.month.from_now,
      status: "active",
      manual: true,
      occurrence_count: 1,
      expected_amount_min: 3.00,
      expected_amount_max: 3.00,
      expected_amount_avg: 3.00
    )

    fee_transaction = Transaction.create!(merchant: @merchant, category: categories(:food_and_drink))
    @account.entries.create!(
      date: 1.month.ago.beginning_of_month + 14.days,
      amount: 3.00,
      currency: "USD",
      name: "Test Transaction",
      entryable: fee_transaction
    )

    due_transaction = Transaction.create!(merchant: @merchant, category: categories(:food_and_drink))
    @account.entries.create!(
      date: 1.month.ago.beginning_of_month + 14.days,
      amount: 19.68,
      currency: "USD",
      name: "Test Transaction",
      entryable: due_transaction
    )

    assert_no_difference "@family.recurring_transactions.count" do
      RecurringTransaction.identify_patterns_for!(@family)
    end

    manual_recurring.reload
    assert_equal 3.00, manual_recurring.expected_amount_min
    assert_equal 3.00, manual_recurring.expected_amount_max
    assert_equal 3.00, manual_recurring.expected_amount_avg
  end

  test "cleaner does not delete manual recurring transactions" do
    # Create inactive manual recurring
    manual_recurring = @family.recurring_transactions.create!(
      account: @account,
      merchant: @merchant,
      amount: 50.00,
      currency: "USD",
      expected_day_of_month: 15,
      last_occurrence_date: 1.year.ago,
      next_expected_date: 1.year.ago + 1.month,
      status: "inactive",
      manual: true,
      occurrence_count: 1
    )
    # Set updated_at to be old enough for cleanup
    manual_recurring.update_column(:updated_at, 1.year.ago)

    # Create inactive auto recurring with different merchant
    auto_recurring = @family.recurring_transactions.create!(
      account: @account,
      merchant: merchants(:amazon),
      amount: 30.00,
      currency: "USD",
      expected_day_of_month: 10,
      last_occurrence_date: 1.year.ago,
      next_expected_date: 1.year.ago + 1.month,
      status: "inactive",
      manual: false,
      occurrence_count: 1
    )
    # Set updated_at to be old enough for cleanup
    auto_recurring.update_column(:updated_at, 1.year.ago)

    cleaner = RecurringTransaction::Cleaner.new(@family)
    cleaner.remove_old_inactive_transactions

    assert RecurringTransaction.exists?(manual_recurring.id)
    assert_not RecurringTransaction.exists?(auto_recurring.id)
  end

  test "accessible_by hides a transfer whose destination the user cannot access" do
    member = users(:family_member)
    visible = create_transfer_series("To shared", accounts(:credit_card))
    hidden = create_transfer_series("To unshared", accounts(:investment))

    results = @family.recurring_transactions.accessible_by(member)

    assert_includes results, visible
    assert_not_includes results, hidden
  end

  test "accessible_by composes with an earlier destination_account_id filter instead of replacing it" do
    admin = users(:family_admin)
    to_depository = create_transfer_series("To savings", accounts(:connected))
    to_loan = create_transfer_series("Mortgage payment", accounts(:loan))
    expense = create_transfer_series("Rent", nil)

    debt_accounts = Account.where(family_id: @family.id, accountable_type: %w[CreditCard Loan]).select(:id)
    results = RecurringTransaction
                .where(destination_account_id: nil)
                .or(RecurringTransaction.where(destination_account_id: debt_accounts))
                .merge(RecurringTransaction.accessible_by(admin))

    assert_includes results, expense
    assert_includes results, to_loan
    assert_not_includes results, to_depository
  end

  test "accessible_by composes with an earlier id filter" do
    admin = users(:family_admin)
    kept = create_transfer_series("Rent", nil)
    other = create_transfer_series("Gym", nil)

    results = RecurringTransaction.where(id: kept.id).merge(RecurringTransaction.accessible_by(admin))

    assert_equal [ kept ], results.to_a
    assert_not_includes results, other
  end

  # Account access scoping tests
  test "accessible_by scope returns only recurring transactions from accessible accounts" do
    admin = users(:family_admin)
    member = users(:family_member)

    # depository is shared with family_member (full_control)
    # investment is NOT shared with family_member
    shared_account = accounts(:depository)
    unshared_account = accounts(:investment)

    shared_recurring = @family.recurring_transactions.create!(
      account: shared_account,
      merchant: @merchant,
      amount: 15.99,
      currency: "USD",
      expected_day_of_month: 5,
      last_occurrence_date: 1.month.ago.to_date,
      next_expected_date: 5.days.from_now.to_date,
      status: "active"
    )

    unshared_recurring = @family.recurring_transactions.create!(
      account: unshared_account,
      merchant: merchants(:amazon),
      amount: 9.99,
      currency: "USD",
      expected_day_of_month: 15,
      last_occurrence_date: 1.month.ago.to_date,
      next_expected_date: 5.days.from_now.to_date,
      status: "active"
    )

    # Admin (owner of all accounts) sees both
    admin_results = @family.recurring_transactions.accessible_by(admin)
    assert_includes admin_results, shared_recurring
    assert_includes admin_results, unshared_recurring

    # Family member only sees the one from the shared account
    member_results = @family.recurring_transactions.accessible_by(member)
    assert_includes member_results, shared_recurring
    assert_not_includes member_results, unshared_recurring
  end

  test "identifier creates per-account patterns for same merchant on different accounts" do
    account_a = accounts(:depository)
    account_b = accounts(:credit_card)

    # Create pattern on account A
    [ 0, 1, 2 ].each do |months_ago|
      transaction = Transaction.create!(
        merchant: @merchant,
        category: categories(:food_and_drink)
      )
      account_a.entries.create!(
        date: months_ago.months.ago.beginning_of_month + 5.days,
        amount: 15.99,
        currency: "USD",
        name: "Netflix Subscription",
        entryable: transaction
      )
    end

    # Create same pattern on account B
    [ 0, 1, 2 ].each do |months_ago|
      transaction = Transaction.create!(
        merchant: @merchant,
        category: categories(:food_and_drink)
      )
      account_b.entries.create!(
        date: months_ago.months.ago.beginning_of_month + 5.days,
        amount: 15.99,
        currency: "USD",
        name: "Netflix Subscription",
        entryable: transaction
      )
    end

    assert_difference "@family.recurring_transactions.count", 2 do
      RecurringTransaction.identify_patterns_for!(@family)
    end

    recurring_a = @family.recurring_transactions.find_by(account: account_a, merchant: @merchant, amount: 15.99)
    recurring_b = @family.recurring_transactions.find_by(account: account_b, merchant: @merchant, amount: 15.99)

    assert recurring_a.present?
    assert recurring_b.present?
    assert_not_equal recurring_a, recurring_b
  end

  # ----- Recurring transfers (issue #895 / discussion #1224) -----

  test "transfer? is false when destination_account is absent" do
    rt = @family.recurring_transactions.create!(
      account: @account,
      name: "Spotify",
      amount: 9.99,
      currency: "USD",
      expected_day_of_month: 5,
      last_occurrence_date: Date.current,
      next_expected_date: 5.days.from_now.to_date,
      manual: true
    )
    assert_not rt.transfer?
  end

  test "transfer? is true when destination_account is present" do
    destination = accounts(:credit_card)
    rt = @family.recurring_transactions.create!(
      account: @account,
      destination_account: destination,
      name: "Transfer to #{destination.name}",
      amount: 500,
      currency: "USD",
      expected_day_of_month: 1,
      last_occurrence_date: Date.current,
      next_expected_date: 1.month.from_now.to_date,
      manual: true
    )
    assert rt.transfer?
  end

  test "validation rejects same source and destination accounts" do
    rt = @family.recurring_transactions.build(
      account: @account,
      destination_account: @account,
      name: "Self-transfer",
      amount: 100,
      currency: "USD",
      expected_day_of_month: 1,
      last_occurrence_date: Date.current,
      next_expected_date: 1.month.from_now.to_date,
      manual: true
    )
    assert_not rt.valid?
    assert_includes rt.errors[:destination_account], "cannot be the same as the source account"
  end

  test "validation rejects dangling source account_id (account does not exist)" do
    rt = @family.recurring_transactions.build(
      account_id: SecureRandom.uuid, # references nothing
      destination_account: accounts(:credit_card),
      name: "Phantom source",
      amount: 100,
      currency: "USD",
      expected_day_of_month: 1,
      last_occurrence_date: Date.current,
      next_expected_date: 1.month.from_now.to_date,
      manual: true
    )
    assert_not rt.valid?
    assert_includes rt.errors[:account], "must exist"
  end

  test "validation rejects dangling destination_account_id (account does not exist)" do
    rt = @family.recurring_transactions.build(
      account: @account,
      destination_account_id: SecureRandom.uuid, # references nothing
      name: "Phantom transfer",
      amount: 100,
      currency: "USD",
      expected_day_of_month: 1,
      last_occurrence_date: Date.current,
      next_expected_date: 1.month.from_now.to_date,
      manual: true
    )
    assert_not rt.valid?
    assert_includes rt.errors[:destination_account], "must exist"
  end

  test "validation rejects destination on different family" do
    other_family = Family.create!(name: "Other", locale: "en", date_format: "%Y-%m-%d", currency: "USD")
    other_account = other_family.accounts.create!(name: "Other depository", balance: 0, currency: "USD", accountable: Depository.new)

    rt = @family.recurring_transactions.build(
      account: @account,
      destination_account: other_account,
      name: "Foreign transfer",
      amount: 100,
      currency: "USD",
      expected_day_of_month: 1,
      last_occurrence_date: Date.current,
      next_expected_date: 1.month.from_now.to_date,
      manual: true
    )
    assert_not rt.valid?
    assert_includes rt.errors[:destination_account], "must belong to the same family as the source account"
  end

  test "validation rejects a source account from a different family" do
    other_family = Family.create!(name: "Other", locale: "en", date_format: "%Y-%m-%d", currency: "USD")
    other_account = other_family.accounts.create!(name: "Other depository", balance: 0, currency: "USD", accountable: Depository.new)

    rt = build_recurring(account: other_account)

    assert_not rt.valid?
    assert_includes rt.errors[:account], "must belong to this family"
  end

  test "validation rejects a transfer whose endpoints both sit in another family" do
    # The endpoint pair is internally consistent here, so only the check
    # against the bill's own family can catch it.
    other_family = Family.create!(name: "Other", locale: "en", date_format: "%Y-%m-%d", currency: "USD")
    other_source = other_family.accounts.create!(name: "Other depository", balance: 0, currency: "USD", accountable: Depository.new)
    other_destination = other_family.accounts.create!(name: "Other card", balance: 0, currency: "USD", accountable: CreditCard.new)

    rt = @family.recurring_transactions.build(
      account: other_source,
      destination_account: other_destination,
      name: "Foreign transfer pair",
      amount: 100,
      currency: "USD",
      expected_day_of_month: 1,
      last_occurrence_date: Date.current,
      next_expected_date: 1.month.from_now.to_date,
      manual: true
    )

    assert_not rt.valid?
    assert_includes rt.errors[:account], "must belong to this family"
    assert_includes rt.errors[:destination_account], "must belong to this family"
  end

  test "create_from_transfer builds a recurring transfer with both endpoints" do
    source = @account
    destination = accounts(:credit_card)

    outflow_entry = source.entries.create!(
      date: 5.days.ago.to_date, amount: 250, currency: "USD",
      name: "Manual transfer",
      entryable: Transaction.new(kind: "standard")
    )
    inflow_entry = destination.entries.create!(
      date: 5.days.ago.to_date, amount: -250, currency: "USD",
      name: "Manual transfer",
      entryable: Transaction.new(kind: "standard")
    )
    transfer = Transfer.create!(
      outflow_transaction: outflow_entry.entryable,
      inflow_transaction: inflow_entry.entryable
    )

    rt = RecurringTransaction.create_from_transfer(transfer)

    assert rt.transfer?
    assert_equal source, rt.account
    assert_equal destination, rt.destination_account
    assert_equal 250, rt.amount
    assert_equal "USD", rt.currency
    assert_equal 5.days.ago.to_date.day, rt.expected_day_of_month
    assert rt.manual?
    assert_equal "active", rt.status
  end

  test "create_from_transfer keeps same-amount series between the same accounts apart by day" do
    source = @account
    destination = accounts(:credit_card)

    first = build_transfer_between(source, destination, Date.new(2026, 1, 1))
    second = build_transfer_between(source, destination, Date.new(2026, 1, 28))
    repeat = build_transfer_between(source, destination, Date.new(2026, 2, 28))

    RecurringTransaction.create_from_transfer(first)
    day28 = RecurringTransaction.create_from_transfer(second)

    assert_equal [ 1, 28 ], @family.recurring_transactions.where(destination_account: destination).order(:expected_day_of_month).pluck(:expected_day_of_month)
    assert_equal day28, RecurringTransaction.transfer_series_for(repeat)
    assert_raises(ActiveRecord::RecordNotUnique) { RecurringTransaction.create_from_transfer(repeat) }
  end

  test "transfer_series_for finds a series edited to a non-monthly cadence" do
    source = @account
    destination = accounts(:credit_card)
    series = RecurringTransaction.create_from_transfer(build_transfer_between(source, destination, Date.new(2026, 1, 5)))
    RecurringTransaction::FrequencyPreset.apply(series, preset: "weekly", weekday: Date.new(2026, 1, 5).wday)
    series.save!

    later_week = build_transfer_between(source, destination, Date.new(2026, 1, 19))

    assert_equal series, RecurringTransaction.transfer_series_for(later_week)
  end

  test "editing the day of a recurring transfer keeps its dedup_scope in step" do
    source = @account
    destination = accounts(:credit_card)
    series = RecurringTransaction.create_from_transfer(build_transfer_between(source, destination, Date.new(2026, 1, 1)))

    series.update!(expected_day_of_month: 28)

    assert_equal "day-28", series.reload.dedup_scope
    assert_nothing_raised do
      RecurringTransaction.create_from_transfer(build_transfer_between(source, destination, Date.new(2026, 2, 1)))
    end
  end

  test "editing a recurring transfer onto the day of another series is invalid" do
    source = @account
    destination = accounts(:credit_card)
    RecurringTransaction.create_from_transfer(build_transfer_between(source, destination, Date.new(2026, 1, 28)))
    series = RecurringTransaction.create_from_transfer(build_transfer_between(source, destination, Date.new(2026, 1, 1)))

    assert_not series.update(expected_day_of_month: 28)
    assert series.errors[:expected_day_of_month].present?
    assert_equal 1, series.reload.expected_day_of_month
    assert_equal "day-1", series.dedup_scope
  end

  test "transfer_series_for finds a day-31 series for the last day of a short month" do
    source = @account
    destination = accounts(:credit_card)
    series = RecurringTransaction.create_from_transfer(build_transfer_between(source, destination, Date.new(2026, 1, 31)))

    assert_equal series, RecurringTransaction.transfer_series_for(build_transfer_between(source, destination, Date.new(2026, 2, 28)))
    assert_nil RecurringTransaction.transfer_series_for(build_transfer_between(source, destination, Date.new(2026, 2, 25)))
  end

  test "transfer_series_for keeps a day-28 transfer apart from a day-31 series when a day-28 series exists" do
    source = @account
    destination = accounts(:credit_card)
    RecurringTransaction.create_from_transfer(build_transfer_between(source, destination, Date.new(2026, 1, 31)))
    day28 = RecurringTransaction.create_from_transfer(build_transfer_between(source, destination, Date.new(2026, 1, 28)))

    assert_equal day28, RecurringTransaction.transfer_series_for(build_transfer_between(source, destination, Date.new(2026, 2, 28)))
  end

  test "transfer_series_for finds a series for a transfer posted within the posting tolerance" do
    source = @account
    destination = accounts(:credit_card)
    series = RecurringTransaction.create_from_transfer(build_transfer_between(source, destination, Date.new(2026, 7, 1)))

    # August 1 is a Saturday, so the payment lands on Monday the 3rd.
    assert_equal series, RecurringTransaction.transfer_series_for(build_transfer_between(source, destination, Date.new(2026, 8, 3)))
    assert_nil RecurringTransaction.transfer_series_for(build_transfer_between(source, destination, Date.new(2026, 8, 4)))
  end

  test "transfer_series_for prefers the series whose day the transfer is on" do
    source = @account
    destination = accounts(:credit_card)
    RecurringTransaction.create_from_transfer(build_transfer_between(source, destination, Date.new(2026, 7, 1)))
    day3 = RecurringTransaction.create_from_transfer(build_transfer_between(source, destination, Date.new(2026, 7, 3)))

    assert_equal day3, RecurringTransaction.transfer_series_for(build_transfer_between(source, destination, Date.new(2026, 8, 3)))
  end

  test "Cleaner does not let a transfer allocated to another series keep a stale series alive" do
    travel_to Date.new(2026, 12, 1) do
      source = @account
      destination = accounts(:credit_card)
      stale = RecurringTransaction.create_from_transfer(build_transfer_between(source, destination, Date.new(2026, 1, 1)))
      live = RecurringTransaction.create_from_transfer(build_transfer_between(source, destination, Date.new(2026, 1, 2)))
      stale.update!(last_occurrence_date: 7.months.ago.to_date)
      live.update!(last_occurrence_date: Date.current)

      # The stopped series' tolerance window still covers the live series' day.
      recent = 1.month.ago.to_date.beginning_of_month + 1.day
      entry = build_transfer_between(source, destination, recent).outflow_transaction.entry
      # Creation generates the current cycle, which can already contain recent.
      # This scenario supplies its own occurrence and allocation.
      live.recurring_occurrences.destroy_all
      occurrence = live.recurring_occurrences.create!(
        family: @family, original_due_on: recent, due_on: recent, expected_amount: live.amount, currency: "USD", status: "scheduled"
      )
      occurrence.allocations.create!(
        entry: entry, allocated_amount: live.amount, currency: "USD", state: "confirmed", source: "auto_matched"
      )

      assert_includes stale.matching_transactions.map(&:id), entry.id

      RecurringTransaction.cleanup_stale_for(@family)

      assert_equal "inactive", stale.reload.status
      assert_equal "active", live.reload.status
    end
  end

  test "Cleaner keeps a series alive on a transfer nothing else has claimed" do
    source = @account
    destination = accounts(:credit_card)
    series = RecurringTransaction.create_from_transfer(build_transfer_between(source, destination, Date.new(2026, 1, 1)))
    series.update!(last_occurrence_date: 7.months.ago.to_date)
    build_transfer_between(source, destination, 1.month.ago.to_date.beginning_of_month)

    RecurringTransaction.cleanup_stale_for(@family)

    assert_equal "active", series.reload.status
  end

  test "transfer_series_for ignores a monthly series whose schedule skips the date" do
    source = @account
    destination = accounts(:credit_card)
    series = RecurringTransaction.create_from_transfer(build_transfer_between(source, destination, Date.new(2026, 1, 31)))
    series.update!(weekend_adjust: "skip")
    saturday = Date.new(2026, 2, 28)

    assert_not series.schedule.matches_day?(saturday)
    assert_nil RecurringTransaction.transfer_series_for(build_transfer_between(source, destination, saturday))
  end

  test "an exact day beats a clamped day when both are equally close" do
    source = @account
    destination = accounts(:credit_card)
    day31 = RecurringTransaction.create_from_transfer(build_transfer_between(source, destination, Date.new(2026, 1, 31)))
    day28 = RecurringTransaction.create_from_transfer(build_transfer_between(source, destination, Date.new(2026, 1, 28)))
    # Ids decide ties otherwise: give the day-28 series the losing one.
    [ day31, day28 ].each { |series| series.recurring_occurrences.delete_all }
    day31.update_column(:id, "00000000-0000-4000-8000-000000000031")
    day28.update_column(:id, "ffffffff-ffff-4fff-8fff-ffffffffff28")
    day28 = RecurringTransaction.find(day28.id)

    assert_equal day28, RecurringTransaction.transfer_series_for(build_transfer_between(source, destination, Date.new(2026, 2, 28)))
  end

  test "transfer_series_for measures the day across the month boundary" do
    source = @account
    destination = accounts(:credit_card)
    day31 = RecurringTransaction.create_from_transfer(build_transfer_between(source, destination, Date.new(2026, 1, 31)))
    RecurringTransaction.create_from_transfer(build_transfer_between(source, destination, Date.new(2026, 1, 3)))

    # May 1 is one day from the day-31 series' April 30 occurrence, two from day 3.
    assert_equal day31, RecurringTransaction.transfer_series_for(build_transfer_between(source, destination, Date.new(2026, 5, 1)))
  end

  test "projected_entry exposes source and destination on a recurring transfer" do
    destination = accounts(:credit_card)
    rt = @family.recurring_transactions.create!(
      account: @account,
      destination_account: destination,
      name: "Transfer to #{destination.name}",
      amount: 500,
      currency: "USD",
      expected_day_of_month: 15,
      last_occurrence_date: Date.current,
      next_expected_date: 15.days.from_now.to_date,
      manual: true
    )

    projected = rt.projected_entry
    assert projected.transfer
    assert_equal @account, projected.source_account
    assert_equal destination, projected.destination_account
    assert_equal 500, projected.amount
    assert_equal "USD", projected.currency
  end

  test "Identifier skips transfer-kind transactions" do
    # Three depository transactions tagged as funds_movement (e.g. they're
    # one half of a Transfer pair). Identifier shouldn't latch onto these
    # as a single-account "pattern" because the underlying flow is two-
    # account and is tracked on a different shape (destination_account_id).
    [ 0, 1, 2 ].each do |months_ago|
      transaction = Transaction.create!(merchant: @merchant, kind: "funds_movement")
      @account.entries.create!(
        date: months_ago.months.ago.beginning_of_month + 5.days,
        amount: 50.00,
        currency: "USD",
        name: "Recurring transfer half",
        entryable: transaction
      )
    end

    assert_no_difference "@family.recurring_transactions.count" do
      RecurringTransaction.identify_patterns_for!(@family)
    end
  end

  test "Identifier creates a pattern from expense halves while ignoring co-resident transfer halves" do
    # Same merchant, amount, day-of-month: 3 standard expenses + 3 transfer halves.
    # Without the TRANSFER_KINDS filter, the identifier would either double-count
    # (six occurrences) or surface a weird pattern. With the filter, only the
    # expense pattern is created.
    [ 0, 1, 2 ].each do |months_ago|
      base_date = months_ago.months.ago.beginning_of_month + 5.days

      @account.entries.create!(
        date: base_date, amount: 50.00, currency: "USD", name: "Coffee",
        entryable: Transaction.create!(merchant: @merchant, kind: "standard")
      )
      @account.entries.create!(
        date: base_date, amount: 50.00, currency: "USD", name: "Half of transfer",
        entryable: Transaction.create!(merchant: @merchant, kind: "funds_movement")
      )
    end

    assert_difference "@family.recurring_transactions.count", 1 do
      RecurringTransaction.identify_patterns_for!(@family)
    end
    assert_nil @family.recurring_transactions.last.destination_account_id
  end

  test "create_from_transfer name reflects Transfer#name (Payment vs Transfer based on destination)" do
    # Transfer#name returns "Payment to ..." for liability destinations
    # and "Transfer to ..." otherwise, mirroring Transfer::Creator's
    # name_prefix logic. The recurring row should pick that up rather
    # than hard-coding "Transfer to ...".
    source = @account
    cc_destination = accounts(:credit_card) # liability
    outflow = source.entries.create!(
      date: 5.days.ago.to_date, amount: 100, currency: "USD",
      name: "raw", entryable: Transaction.new(kind: "standard")
    )
    inflow = cc_destination.entries.create!(
      date: 5.days.ago.to_date, amount: -100, currency: "USD",
      name: "raw", entryable: Transaction.new(kind: "standard")
    )
    transfer = Transfer.create!(
      outflow_transaction: outflow.entryable, inflow_transaction: inflow.entryable
    )

    rt = RecurringTransaction.create_from_transfer(transfer)
    assert_equal "Payment to #{cc_destination.name}", rt.name
  end

  test "create_from_transfer stores source-side currency on multi-currency transfers" do
    source = @account # USD depository
    destination = @family.accounts.create!(
      name: "EUR cash", balance: 0, currency: "EUR", accountable: Depository.new
    )
    outflow_entry = source.entries.create!(
      date: 5.days.ago.to_date, amount: 100, currency: "USD",
      name: "FX transfer", entryable: Transaction.new(kind: "standard")
    )
    inflow_entry = destination.entries.create!(
      date: 5.days.ago.to_date, amount: -92, currency: "EUR",
      name: "FX transfer", entryable: Transaction.new(kind: "standard")
    )
    transfer = Transfer.create!(
      outflow_transaction: outflow_entry.entryable,
      inflow_transaction: inflow_entry.entryable
    )

    rt = RecurringTransaction.create_from_transfer(transfer)
    assert_equal "USD", rt.currency, "stores source-side currency"
    assert_equal 100, rt.amount,    "stores source-side amount"
  end

  test "destroying the destination account cascades to inbound recurring transfers" do
    source = @account
    destination = accounts(:credit_card)
    rt = @family.recurring_transactions.create!(
      account: source, destination_account: destination,
      name: "Transfer to CC", amount: 250, currency: "USD",
      expected_day_of_month: 1, last_occurrence_date: Date.current,
      next_expected_date: 1.month.from_now.to_date, manual: true
    )

    assert_difference -> { RecurringTransaction.count }, -1 do
      destination.destroy
    end
    assert_not RecurringTransaction.exists?(rt.id)
  end

  test "Cleaner keeps a recurring transfer active when its pair still occurs (issue #1590)" do
    # The seed name rarely matches future occurrences, so pair detection (not
    # name matching) is what keeps a live transfer active past the threshold.
    rt = @family.recurring_transactions.create!(
      account: @account, destination_account: accounts(:credit_card),
      name: "Transfer to CC", amount: 250, currency: "USD",
      expected_day_of_month: 5,
      last_occurrence_date: 7.months.ago.to_date,
      next_expected_date: 5.days.from_now.to_date,
      manual: true
    )
    assert rt.should_be_inactive?, "guard sanity: stale last_occurrence_date"

    # A fresh transfer pair this cycle, carrying a *different* free-text name.
    date = 1.month.ago.beginning_of_month + 4.days # day-of-month 5
    outflow = @account.entries.create!(
      date: date, amount: 250, currency: "USD", name: "rent transfer",
      entryable: Transaction.new(kind: "funds_movement")
    )
    inflow = accounts(:credit_card).entries.create!(
      date: date, amount: -250, currency: "USD", name: "rent transfer",
      entryable: Transaction.new(kind: "funds_movement")
    )
    Transfer.create!(outflow_transaction: outflow.entryable, inflow_transaction: inflow.entryable)

    RecurringTransaction.cleanup_stale_for(@family)
    assert_equal "active", rt.reload.status
  end

  test "Cleaner retires a recurring transfer whose pair has stopped" do
    # No matching Transfer pair → genuinely stale → should be retired. This is
    # the correctness the pair-detection (vs the old blanket skip) buys us.
    rt = @family.recurring_transactions.create!(
      account: @account, destination_account: accounts(:credit_card),
      name: "Transfer to CC", amount: 250, currency: "USD",
      expected_day_of_month: 5,
      last_occurrence_date: 7.months.ago.to_date,
      next_expected_date: 5.days.from_now.to_date,
      manual: true
    )

    RecurringTransaction.cleanup_stale_for(@family)
    assert_equal "inactive", rt.reload.status
  end

  test "Cleaner removes a suggestion once every transaction it matches is a confirmed transfer leg" do
    travel_to Date.new(2026, 8, 10) do
      suggestion = transfer_shaped_suggestion
      transfers = 3.times.map { |i| pending_transfer_leg_pair(Date.new(2026, 8, 5) << i) }

      cleaner = RecurringTransaction::Cleaner.new(@family)
      assert_equal 0, cleaner.retire_transfer_suggestions,
        "a pending auto-match leaves the legs as ordinary transactions"
      assert suggestion.reload.suggested?

      transfers.each(&:confirm!)

      assert_equal 1, cleaner.retire_transfer_suggestions
      assert_not RecurringTransaction.exists?(suggestion.id),
        "deleted, not tombstoned: no dismissal by the user stands behind it"
    end
  end

  test "Cleaner keeps a suggestion that turned manual between its scan and the row lock" do
    travel_to Date.new(2026, 8, 10) do
      suggestion = transfer_shaped_suggestion
      3.times.map { |i| pending_transfer_leg_pair(Date.new(2026, 8, 5) << i) }.each(&:confirm!)
      cleaner = RecurringTransaction::Cleaner.new(@family)
      # The scan loaded the row while it was still detected; an import replay
      # then marked it manual. Only the reload under the lock can see that.
      scanned = RecurringTransaction.find(suggestion.id)
      scan = stub
      scan.stubs(:find_each).yields(scanned)
      cleaner.stubs(:retirement_candidates).returns(scan)
      RecurringTransaction.where(id: suggestion.id).update_all(manual: true)
      assert_not scanned.manual?

      assert_equal 0, cleaner.retire_transfer_suggestions
      assert RecurringTransaction.exists?(suggestion.id)
    end
  end

  test "Cleaner's retirement leaves the bill detectable again once the transfers are unlinked" do
    travel_to Date.new(2026, 8, 10) do
      transfer_shaped_suggestion
      transfers = 3.times.map { |i| pending_transfer_leg_pair(Date.new(2026, 8, 5) << i) }
      transfers.each(&:confirm!)
      RecurringTransaction::Cleaner.new(@family).retire_transfer_suggestions

      transfers.each(&:reject!)
      # A fresh family, as the next detection job loads: this one has the
      # retired row cached in its association.
      RecurringTransaction.identify_patterns_for!(Family.find(@family.id))

      revived = RecurringTransaction.find_by(family: @family, name: "Move to savings")
      assert revived&.suggested?, "the legs are standard again, so detection offers the bill again"
    end
  end

  test "Cleaner keeps a suggestion detection attributes to this run's charges" do
    travel_to Date.new(2026, 8, 10) do
      suggestion = transfer_shaped_suggestion
      3.times { |i| pending_transfer_leg_pair(Date.new(2026, 8, 5) << i).confirm! }

      assert_equal 0, RecurringTransaction::Cleaner.new(@family).retire_transfer_suggestions(claimed_ids: [ suggestion.id ])
      assert suggestion.reload.suggested?
    end
  end

  test "Cleaner keeps a suggestion whose transfer was unlinked before it took the lock" do
    travel_to Date.new(2026, 8, 10) do
      suggestion = transfer_shaped_suggestion
      transfers = 3.times.map { |i| pending_transfer_leg_pair(Date.new(2026, 8, 5) << i) }
      transfers.each(&:confirm!)
      # The unlink commits after the unlocked check and before the row lock.
      RecurringTransaction.any_instance.stubs(:lock!).with do
        transfers.each { |transfer| transfer.reload.destroy! if Transfer.exists?(transfer.id) }
      end.returns(suggestion)

      assert_equal 0, RecurringTransaction::Cleaner.new(@family).retire_transfer_suggestions
      assert suggestion.reload.suggested?
    end
  end

  test "Cleaner keeps a suggestion while it still matches an ordinary transaction" do
    travel_to Date.new(2026, 8, 10) do
      suggestion = transfer_shaped_suggestion
      2.times { |i| pending_transfer_leg_pair(Date.new(2026, 8, 5) << i).confirm! }
      @account.entries.create!(date: Date.new(2026, 6, 5), amount: 500, currency: "USD",
                               name: "Move to savings", entryable: Transaction.new)

      assert_equal 0, RecurringTransaction::Cleaner.new(@family).retire_transfer_suggestions
      assert suggestion.reload.suggested?
    end
  end

  test "Cleaner leaves a suggestion the user confirmed while it was checking" do
    travel_to Date.new(2026, 8, 10) do
      suggestion = transfer_shaped_suggestion
      # The confirmation lands between loading the batch and ending the row.
      RecurringTransaction.any_instance.stubs(:matches_only_transfer_legs?).with do
        RecurringTransaction.where(id: suggestion.id).update_all(status: "active")
      end.returns(true)

      assert_equal 0, RecurringTransaction::Cleaner.new(@family).retire_transfer_suggestions
      assert suggestion.reload.active?
    end
  end

  test "Cleaner keeps a suggestion that matches nothing" do
    travel_to Date.new(2026, 8, 10) do
      suggestion = transfer_shaped_suggestion

      assert_equal 0, RecurringTransaction::Cleaner.new(@family).retire_transfer_suggestions
      assert suggestion.reload.suggested?
    end
  end

  test "Cleaner never retires confirmed, manual or transfer series whose matches are transfer legs" do
    travel_to Date.new(2026, 8, 10) do
      active = transfer_shaped_suggestion(status: "active")
      manual = transfer_shaped_suggestion(manual: true, dedup_scope: "manual")
      transfer_series = transfer_shaped_suggestion(destination_account: accounts(:connected))
      3.times { |i| pending_transfer_leg_pair(Date.new(2026, 8, 5) << i).confirm! }
      assert_not_empty transfer_series.matching_transactions, "guard sanity: the transfer series sees the pairs"

      assert_equal 0, RecurringTransaction::Cleaner.new(@family).retire_transfer_suggestions
      assert active.reload.active?
      assert manual.reload.suggested?
      assert transfer_series.reload.suggested?
    end
  end

  test "matching_transactions finds the transfer pair regardless of occurrence name" do
    rt = @family.recurring_transactions.create!(
      account: @account, destination_account: accounts(:credit_card),
      name: "Transfer to CC", amount: 250, currency: "USD",
      expected_day_of_month: 5, last_occurrence_date: Date.current,
      next_expected_date: 1.month.from_now.to_date, manual: true
    )
    date = Date.current.beginning_of_month + 4.days # day-of-month 5
    outflow = @account.entries.create!(
      date: date, amount: 250, currency: "USD", name: "an importer's wording",
      entryable: Transaction.new(kind: "funds_movement")
    )
    inflow = accounts(:credit_card).entries.create!(
      date: date, amount: -250, currency: "USD", name: "an importer's wording",
      entryable: Transaction.new(kind: "funds_movement")
    )
    Transfer.create!(outflow_transaction: outflow.entryable, inflow_transaction: inflow.entryable)

    assert_includes rt.matching_transactions.map(&:id), outflow.id
  end

  test "Identifier#update_manual_recurring_transactions skips recurring transfers" do
    # Same reasoning as the Cleaner skip. Without the guard, the helper
    # would call find_matching_transaction_entries (single-account, by
    # name) on a transfer row and silently overwrite its variance /
    # occurrence_count with []. The variance fields should stay nil.
    rt = @family.recurring_transactions.create!(
      account: @account, destination_account: accounts(:credit_card),
      name: "Transfer to CC", amount: 500, currency: "USD",
      expected_day_of_month: 1,
      last_occurrence_date: Date.current,
      next_expected_date: 1.month.from_now.to_date,
      manual: true,
      occurrence_count: 7
    )

    RecurringTransaction.identify_patterns_for!(@family)

    rt.reload
    assert_nil rt.expected_amount_min
    assert_nil rt.expected_amount_max
    assert_nil rt.expected_amount_avg
    assert_equal 7, rt.occurrence_count, "occurrence_count must not be overwritten by the manual-recurring update path"
  end

  test "unique partial index still de-duplicates non-transfer recurring rows after destination widening" do
    base_attrs = {
      account: @account,
      merchant: @merchant,
      amount: 15.99,
      currency: "USD",
      expected_day_of_month: 5,
      last_occurrence_date: Date.current,
      next_expected_date: 1.month.from_now.to_date,
      manual: false,
      occurrence_count: 3
    }
    @family.recurring_transactions.create!(base_attrs)

    assert_raises(ActiveRecord::RecordNotUnique) do
      @family.recurring_transactions.create!(base_attrs)
    end
  end

  # The scheme allowlist is the security boundary for payment_url: the value is
  # rendered as a link, so a "javascript:" or "data:" scheme surviving to the view
  # would be stored XSS. These cases are the contract, not incidental coverage.
  test "payment_url rejects any scheme other than http and https" do
    [
      "javascript:alert(1)",
      "JaVaScRiPt:alert(1)",
      "  javascript:alert(1)  ",
      "data:text/html,<script>alert(1)</script>",
      "mailto:billing@example.com",
      "ftp://example.com/pay",
      "https://"
    ].each do |hostile|
      recurring = build_recurring(payment_url: hostile)

      assert_not recurring.valid?, "expected #{hostile.inspect} to be rejected"
      assert_includes recurring.errors.attribute_names, :payment_url
    end
  end

  test "payment_url accepts http and https and promotes a bare host to https" do
    {
      "https://pay.example.com/bill" => "https://pay.example.com/bill",
      "http://pay.example.com" => "http://pay.example.com",
      "pay.example.com" => "https://pay.example.com",
      "  pay.example.com  " => "https://pay.example.com",
      # A colon followed by digits is a port, not a scheme. Self-hosters link to
      # LAN services this way.
      "192.168.1.5:3000/pay" => "https://192.168.1.5:3000/pay"
    }.each do |input, expected|
      recurring = build_recurring(payment_url: input)

      assert recurring.valid?, "expected #{input.inspect} to be accepted: #{recurring.errors.full_messages}"
      assert_equal expected, recurring.payment_url
    end
  end

  test "payment_url is optional and normalizes blank to nil" do
    [ nil, "", "   " ].each do |blank|
      recurring = build_recurring(payment_url: blank)

      assert recurring.valid?
      assert_nil recurring.payment_url
    end
  end

  # `calculate_next_expected_date` jumps to `last_occurrence_date.next_month`, so a
  # payment posting earlier in the month than the expected day skips the occurrence
  # still ahead this month: rent due on the 29th, last paid on the 6th, is stored as
  # due next month. Bills must not repeat that to the user.
  test "next_due_date corrects a stored date that skipped this month's occurrence" do
    travel_to Date.new(2026, 8, 13) do
      recurring = build_recurring(
        expected_day_of_month: 29,
        last_occurrence_date: Date.new(2026, 8, 6),
        next_expected_date: Date.new(2026, 9, 29)
      )

      assert_equal Date.new(2026, 8, 29), recurring.next_due_date
      assert_not recurring.overdue?
    end
  end

  test "next_due_date leaves a correct stored date alone" do
    travel_to Date.new(2026, 8, 13) do
      recurring = build_recurring(
        expected_day_of_month: 21,
        last_occurrence_date: Date.new(2026, 7, 21),
        next_expected_date: Date.new(2026, 8, 21)
      )

      assert_equal Date.new(2026, 8, 21), recurring.next_due_date
    end
  end

  test "next_due_date does not advance an overdue bill past its due date" do
    travel_to Date.new(2026, 8, 13) do
      recurring = build_recurring(
        expected_day_of_month: 5,
        last_occurrence_date: Date.new(2026, 7, 5),
        next_expected_date: Date.new(2026, 8, 5)
      )

      assert_equal Date.new(2026, 8, 5), recurring.next_due_date
      assert recurring.overdue?
    end
  end

  test "bills scope keeps expenses and drops income, transfers and paused rows" do
    expense = build_recurring(name: "Rent", merchant: nil, amount: 1200).tap(&:save!)
    build_recurring(name: "Paycheck", merchant: nil, amount: -2000).tap(&:save!)
    build_recurring(name: "Paused", merchant: nil, amount: 40, status: "inactive").tap(&:save!)
    build_recurring(name: "Card payment", merchant: nil, amount: 500,
                    destination_account: accounts(:credit_card)).tap(&:save!)

    assert_equal [ expense.id ], @family.recurring_transactions.bills.pluck(:id)
  end

  test "display_name prefers the merchant over the free-text name" do
    assert_equal @merchant.name, build_recurring(merchant: @merchant, name: nil).display_name
    assert_equal "Rent", build_recurring(merchant: nil, name: "Rent").display_name
  end


  # next_expected_date only advances when a bank entry matches during sync, so
  # a bill settled through mark_paid!, a manual payment or the assistant froze
  # it in the past forever. next_due_date returned it verbatim, which reported
  # a fully paid bill as long overdue and answered due_within_days for a date
  # 45 days gone.
  test "a settled bill looks ahead to its next open cycle, not at a stale hint" do
    series = stale_hint_series

    series.recurring_occurrences.where("due_on <= ?", Date.current).find_each do |occurrence|
      RecurringTransaction::Allocator.new(occurrence).mark_paid!
    end
    series.reload

    assert_operator series.next_due_date, :>, Date.current,
      "every owed cycle is paid, so nothing is due in the past"
    assert_not series.overdue?
    assert_equal 0, series.cycles_overdue
  end

  test "an unpaid past cycle is still overdue" do
    series = stale_hint_series

    assert series.overdue?, "the oldest unpaid cycle is what makes a bill late"
    assert_equal series.recurring_occurrences.open_status.minimum(:due_on), series.next_due_date
  end

  # "Whole cycles" is meant literally. The old formula added one, so a bill a
  # single day late already claimed a full cycle missed.
  test "cycles_overdue counts only whole cycles elapsed" do
    series = stale_hint_series
    due = Date.current - 1
    series.recurring_occurrences.destroy_all
    series.recurring_occurrences.create!(
      family: @family, original_due_on: due, due_on: due,
      currency: "USD", expected_amount: 60, status: "scheduled"
    )

    assert series.reload.overdue?
    assert_equal 0, series.cycles_overdue, "one day late is not one cycle missed"
  end

  test "identify_patterns_for does not re-suggest a renamed name-matched bill" do
    [ 0, 1, 2 ].each do |months_ago|
      @account.entries.create!(
        date: months_ago.months.ago.beginning_of_month + 5.days,
        amount: 9.99,
        currency: "USD",
        name: "STREAMCO *CHG",
        entryable: Transaction.create!(category: categories(:food_and_drink))
      )
    end

    assert_difference "@family.recurring_transactions.count", 1 do
      RecurringTransaction.identify_patterns_for!(@family)
    end

    bill = @family.recurring_transactions.last
    assert_equal "STREAMCO *CHG", bill.matcher_name

    bill.update!(name: "Streaming")

    assert_no_difference "@family.recurring_transactions.count" do
      RecurringTransaction.identify_patterns_for!(@family)
    end
    assert_equal "STREAMCO *CHG", bill.reload.matcher_name
  end

  test "renaming a legacy bill without a stored detected name keeps its original name for matching" do
    bill = @family.recurring_transactions.create!(
      account: @account,
      name: "LEGACY CO",
      amount: 5,
      currency: "USD",
      expected_day_of_month: 5,
      last_occurrence_date: Date.current,
      next_expected_date: 1.month.from_now.to_date,
      status: "active",
      occurrence_count: 3,
      bill_type: "bill",
      manual: false
    )

    bill.update!(name: "Renamed Legacy")

    assert_equal "LEGACY CO", bill.reload.matcher_name
  end

  # --- A bill declared by hand links what it already paid ---

  test "a bill declared active links past payments it matches exactly" do
    payments = past_payments("CITY WATER", 3)

    series = declare_bill("CITY WATER")

    assert_equal 3, confirmed_allocations_for(series),
      "declaring a bill must link the past payments it matches exactly"
    payments.each do |entry|
      assert RecurringAllocation.where(entry_id: entry.id, state: "confirmed").exists?
    end
  end

  test "a bill declared under the merchant's name links past payments whose bank text differs" do
    payments = past_payments("NETFLIX.COM 866-579-7172 CA", 3)
    payments.each { |entry| entry.transaction.update!(merchant: merchants(:netflix)) }

    series = declare_bill(merchants(:netflix).name)

    assert_equal 3, confirmed_allocations_for(series),
      "the add-bill dialog names a bill after the merchant, not the bank text"
  end

  test "a bill marked recurring from a transaction links its earlier payments" do
    entries = past_payments("CITY WATER", 3)
    latest = entries.max_by(&:date)

    series = perform_enqueued_jobs(only: BackfillRecurringHistoryJob) do
      RecurringTransaction.create_from_transaction(latest.transaction)
    end

    linked = RecurringAllocation.where(entry_id: entries.map(&:id), state: "confirmed").count
    assert_equal 3, linked, "the transaction's own earlier payments must be linked"
    assert_equal 3, confirmed_allocations_for(series)
  end

  test "a declared bill does not fabricate past debt" do
    series = declare_bill("CITY WATER")

    past = series.recurring_occurrences.where("due_on < ?", series.anchor_date)
    assert_equal 0, past.count, "a past cycle no payment anchors must not be kept"
    assert_equal 0, confirmed_allocations_for(series)
  end

  test "a declared bill does not link a charge with another name" do
    past_payments("CITY GAS", 3)

    series = declare_bill("CITY WATER")

    assert_equal 0, confirmed_allocations_for(series)
    assert_equal 0, series.recurring_occurrences.where("due_on < ?", series.anchor_date).count
  end

  test "a detected suggestion gets no history when it is created" do
    entries = past_payments("CITY WATER", 3)
    # The backfill's matcher pass is family-wide, so a suggestion must not
    # start one: it would close other bills' history on a detection run.
    RecurringTransaction::HistoryBackfiller.any_instance.expects(:run!).never

    @family.recurring_transactions.create!(
      name: "CITY WATER", account: @account, amount: 80, currency: "USD",
      expected_day_of_month: entries.first.date.day, last_occurrence_date: entries.max_by(&:date).date,
      next_expected_date: entries.max_by(&:date).date + 1.month, status: "suggested", manual: false
    )

    assert_equal 0, RecurringAllocation.where(entry_id: entries.map(&:id)).count,
      "a suggestion is not a bill yet; its history is linked when it is confirmed"
  end

  test "restoring a bill from an export does not reconstruct its history" do
    past_payments("CITY WATER", 3)
    RecurringTransaction::HistoryBackfiller.any_instance.expects(:run!).never

    series = @family.recurring_transactions.new(
      name: "CITY WATER", account: @account, amount: 80, currency: "USD",
      expected_day_of_month: 9, last_occurrence_date: Date.current,
      next_expected_date: Date.current + 1.month, status: "active", manual: true
    )
    series.restoring_from_export = true
    assert_no_enqueued_jobs(only: BackfillRecurringHistoryJob) { series.save! }

    assert_equal 0, confirmed_allocations_for(series)
    assert_nil series.reload.declared_on, "a restore keeps the declaration date its export carries, not today"
  end

  test "declaring a bill while a pipeline holds the family lock queues the history" do
    past_payments("CITY WATER", 3)
    series = nil

    with_family_lock_held_elsewhere(@family.id) do
      assert_enqueued_jobs 1, only: BackfillRecurringHistoryJob do
        series = declare_bill("CITY WATER", run_history: false)
      end
    end

    assert_enqueued_with(job: BackfillRecurringHistoryJob, args: [ series.id, Date.current ])
    assert_equal 0, confirmed_allocations_for(series), "nothing may run under another session's lock"

    # The refused pg_try_advisory_lock is a SELECT the test's query cache
    # would replay; a real job runs on its own execution, with a fresh cache.
    ActiveRecord::Base.connection.clear_query_cache
    perform_enqueued_jobs(only: BackfillRecurringHistoryJob)

    assert_equal 3, confirmed_allocations_for(series)
  end

  test "a deferred declaration backfill keeps the first obligation after declaration" do
    # Declared on 2026-11-19, first due 2026-11-20. The backfill waits on the
    # family lock and runs on 2026-12-25, a cycle later; it must keep what an
    # immediate run on the 19th keeps.
    series = nil
    travel_to Date.new(2026, 11, 19) do
      with_family_lock_held_elsewhere(@family.id) do
        series = @family.recurring_transactions.create!(
          name: "STORAGE UNIT", account: @account, amount: 80, currency: "USD",
          expected_day_of_month: 20, anchor_date: Date.new(2026, 11, 20),
          last_occurrence_date: Date.new(2026, 10, 20), next_expected_date: Date.new(2026, 11, 20),
          status: "active", manual: true
        )
      end
    end

    travel_to Date.new(2026, 12, 25) do
      ActiveRecord::Base.connection.clear_query_cache
      perform_enqueued_jobs(only: BackfillRecurringHistoryJob)

      assert series.recurring_occurrences.exists?(original_due_on: Date.new(2026, 11, 20)),
        "the first obligation after declaration must survive a deferred backfill"
    end
  end

  test "declaring a bill whose schedule has already ended leaves no past occurrences" do
    travel_to Date.new(2026, 11, 19) do
      series = perform_enqueued_jobs(only: BackfillRecurringHistoryJob) do
        @family.recurring_transactions.create!(
          name: "STORAGE UNIT", account: @account, amount: 80, currency: "USD",
          expected_day_of_month: 9, anchor_date: Date.new(2026, 8, 9),
          last_occurrence_date: Date.new(2026, 9, 9), next_expected_date: Date.new(2026, 9, 9),
          end_mode: "on_date", end_on: Date.new(2026, 9, 9),
          status: "active", manual: true
        )
      end

      assert_empty series.recurring_occurrences.open_status.where("due_on < ?", Date.current).pluck(:due_on),
        "an ended schedule owes nothing, so its unpaid past rows must be pruned"
    end
  end

  test "a family backfill does not bring back what a declaration pruned" do
    series = nil
    travel_to Date.new(2026, 11, 19) do
      series = perform_enqueued_jobs(only: BackfillRecurringHistoryJob) do
        @family.recurring_transactions.create!(
          name: "STORAGE UNIT", account: @account, amount: 80, currency: "USD",
          expected_day_of_month: 9, anchor_date: Date.new(2026, 8, 9),
          last_occurrence_date: Date.new(2026, 9, 9), next_expected_date: Date.new(2026, 9, 9),
          end_mode: "on_date", end_on: Date.new(2026, 9, 9),
          status: "active", manual: true
        )
      end
    end

    travel_to Date.new(2026, 12, 2) do
      RecurringTransaction::HistoryBackfiller.new(@family).run!

      assert_empty series.recurring_occurrences.open_status.where("original_due_on < ?", Date.new(2026, 11, 19)).pluck(:due_on),
        "rows the declaration found not owed must not come back in a later backfill"
    end
  end

  test "a family backfill keeps main's prune for a bill with no declaration date" do
    travel_to Date.new(2026, 11, 19) do
      series = @family.recurring_transactions.create!(
        name: "STORAGE UNIT", account: @account, amount: 80, currency: "USD",
        expected_day_of_month: 9, anchor_date: Date.new(2026, 8, 9),
        last_occurrence_date: Date.new(2026, 9, 9), next_expected_date: Date.new(2026, 9, 9),
        end_mode: "on_date", end_on: Date.new(2026, 9, 9),
        status: "active", manual: true
      )
      series.update_columns(declared_on: nil)

      RecurringTransaction::HistoryBackfiller.new(@family).run!

      assert_equal [ Date.new(2026, 6, 9), Date.new(2026, 7, 9), Date.new(2026, 8, 9), Date.new(2026, 9, 9) ],
        series.recurring_occurrences.open_status.where("due_on < ?", Date.current).order(:due_on).pluck(:due_on),
        "a series with no current cycle and no declaration date is skipped, as on main"
    end
  end

  test "a family backfill keeps current-cycle rows before a future anchor when nothing was declared" do
    travel_to Date.new(2026, 11, 20) do
      series = @family.recurring_transactions.create!(
        name: "GYM", account: @account, amount: 40, currency: "USD",
        expected_day_of_month: 15, anchor_date: Date.new(2026, 12, 15),
        last_occurrence_date: Date.new(2026, 10, 15), next_expected_date: Date.new(2026, 12, 15),
        status: "active", manual: true
      )
      series.update_columns(declared_on: nil)

      RecurringTransaction::HistoryBackfiller.new(@family).run!

      assert series.recurring_occurrences.exists?(original_due_on: Date.new(2026, 11, 15)),
        "with no declaration date the anchor does not bound the prune, as on main"
    end
  end

  test "declaring a bill records the day; a suggestion and its activation do not" do
    travel_to Date.new(2026, 11, 19) do
      declared = @family.recurring_transactions.create!(
        name: "CITY WATER", account: @account, amount: 80, currency: "USD",
        expected_day_of_month: 9, last_occurrence_date: Date.current,
        next_expected_date: Date.current + 1.month, status: "active", manual: true
      )
      suggestion = @family.recurring_transactions.create!(
        name: "CITY GAS", account: @account, amount: 40, currency: "USD",
        expected_day_of_month: 9, last_occurrence_date: Date.current,
        next_expected_date: Date.current + 1.month, status: "suggested", manual: false
      )
      suggestion.update!(status: "active")

      assert_equal Date.new(2026, 11, 19), declared.reload.declared_on
      assert_nil suggestion.reload.declared_on, "a confirmed detection was not declared"
    end
  end

  test "declaring a one-payment plan keeps the date the weekend moved before the declaration" do
    # The only payment is scheduled for Sunday 2026-11-22 and moved to Friday
    # the 20th. The plan has no cycle on the 21st, but it was owed after the
    # bill was declared.
    travel_to Date.new(2026, 11, 21) do
      series = perform_enqueued_jobs(only: BackfillRecurringHistoryJob) do
        @family.recurring_transactions.create!(
          name: "STORAGE UNIT", account: @account, amount: 80, currency: "USD",
          expected_day_of_month: 22, anchor_date: Date.new(2026, 11, 22),
          last_occurrence_date: Date.new(2026, 10, 22), next_expected_date: Date.new(2026, 11, 22),
          weekend_adjust: "before", end_mode: "after_count", end_after_count: 1,
          status: "active", manual: true
        )
      end

      assert series.recurring_occurrences.exists?(original_due_on: Date.new(2026, 11, 22)),
        "the plan's only payment was scheduled after the declaration and must be kept"
    end
  end

  test "a family backfill keeps an ended bill's overdue final payment" do
    series = nil
    travel_to Date.new(2026, 12, 1) do
      series = @family.recurring_transactions.create!(
        name: "STORAGE UNIT", account: @account, amount: 80, currency: "USD",
        expected_day_of_month: 9, anchor_date: Date.new(2026, 10, 9),
        last_occurrence_date: Date.new(2026, 11, 9), next_expected_date: Date.new(2026, 12, 9),
        end_mode: "after_count", end_after_count: 3, status: "active", manual: true
      )
    end

    travel_to Date.new(2026, 12, 15) do
      final = series.recurring_occurrences.find_or_create_by!(original_due_on: Date.new(2026, 12, 9)) do |occurrence|
        occurrence.due_on = Date.new(2026, 12, 9)
      end

      assert_no_difference -> { series.recurring_occurrences.where(id: final.id).count } do
        RecurringTransaction::HistoryBackfiller.new(@family).run!
      end
    end
  end

  test "a family backfill keeps current-cycle rows before an anchor taken from a past payment" do
    travel_to Date.new(2026, 11, 20) do
      # A bill marked recurring from a payment, later given an anchor from
      # that payment's date, as FrequencyPreset and the update form do.
      series = @family.recurring_transactions.create!(
        name: "GYM", account: @account, amount: 40, currency: "USD",
        expected_day_of_month: 1, last_occurrence_date: Date.new(2026, 10, 1),
        next_expected_date: Date.new(2026, 11, 1), status: "active", manual: true
      )
      series.update_columns(anchor_date: Date.new(2026, 11, 10))
      current = series.recurring_occurrences.find_or_create_by!(original_due_on: Date.new(2026, 11, 1)) do |occurrence|
        occurrence.due_on = Date.new(2026, 11, 1)
      end

      assert_no_difference -> { series.recurring_occurrences.where(id: current.id).count } do
        RecurringTransaction::HistoryBackfiller.new(@family).run!
      end
    end
  end

  test "restoring a suggestion as active does not reconstruct its history" do
    series = @family.recurring_transactions.create!(
      name: "CITY WATER", account: @account, amount: 80, currency: "USD",
      expected_day_of_month: 9, last_occurrence_date: Date.current,
      next_expected_date: Date.current + 1.month, status: "suggested", manual: false
    )
    RecurringTransaction::HistoryBackfiller.any_instance.expects(:run!).never
    BackfillRecurringHistoryJob.expects(:perform_later).never

    series.restoring_from_export = true
    series.update!(status: "active")
  end

  test "declaring a bill queues its history and generates its occurrences in the request" do
    calls = 0
    RecurringTransaction::OccurrenceGenerator.any_instance.stubs(:generate!).with { calls += 1 }.returns(nil)
    RecurringTransaction::HistoryBackfiller.any_instance.expects(:run!).never

    series = nil
    assert_enqueued_jobs 1, only: BackfillRecurringHistoryJob do
      series = @family.recurring_transactions.create!(
        name: "CITY WATER", account: @account, amount: 80, currency: "USD",
        expected_day_of_month: 9, anchor_date: Date.current.next_month.change(day: 9),
        last_occurrence_date: Date.current, next_expected_date: Date.current.next_month.change(day: 9),
        status: "active", manual: true
      )
    end

    assert_enqueued_with(job: BackfillRecurringHistoryJob, args: [ series.id, Date.current ])
    assert_equal 1, calls, "the bill's upcoming occurrences are still generated when it is created"
  end

  test "a declared bill keeps a first due date the weekend moved before its anchor" do
    # 2026-11-22 is a Sunday; "before" moves it to Friday 2026-11-20, which
    # is past and unpaid by the Saturday in between. It is the bill's first
    # real obligation, not a cycle before the bill existed.
    travel_to Date.new(2026, 11, 21) do
      series = perform_enqueued_jobs(only: BackfillRecurringHistoryJob) do
        @family.recurring_transactions.create!(
          name: "STORAGE UNIT", account: @account, amount: 80, currency: "USD",
          expected_day_of_month: 22, anchor_date: Date.new(2026, 11, 22),
          last_occurrence_date: Date.new(2026, 10, 22), next_expected_date: Date.new(2026, 11, 22),
          weekend_adjust: "before", status: "active", manual: true
        )
      end

      first = series.recurring_occurrences.find_by(original_due_on: Date.new(2026, 11, 22))
      assert first, "the first occurrence must survive the prune"
      assert_equal Date.new(2026, 11, 20), first.due_on
    end
  end

  test "declaring a bill still queues its history when generating its occurrences fails" do
    RecurringTransaction::OccurrenceGenerator.any_instance.stubs(:generate!).raises(StandardError, "boom")

    assert_enqueued_jobs 1, only: BackfillRecurringHistoryJob do
      error = assert_raises(StandardError) do
        @family.recurring_transactions.create!(
          name: "CITY WATER", account: @account, amount: 80, currency: "USD",
          expected_day_of_month: 9, anchor_date: Date.current.next_month.change(day: 9),
          last_occurrence_date: Date.current, next_expected_date: Date.current.next_month.change(day: 9),
          status: "active", manual: true
        )
      end
      assert_equal "boom", error.message
    end
  end

  test "a later family backfill keeps the declared anchor's bound after the anchor passes" do
    series = nil
    travel_to Date.new(2026, 11, 19) do
      series = perform_enqueued_jobs(only: BackfillRecurringHistoryJob) do
        @family.recurring_transactions.create!(
          name: "CITY WATER", account: @account, amount: 80, currency: "USD",
          expected_day_of_month: 9, anchor_date: Date.new(2026, 11, 20),
          last_occurrence_date: Date.new(2026, 10, 9), next_expected_date: Date.new(2026, 12, 9),
          status: "active", manual: true
        )
      end
      assert_not series.recurring_occurrences.open_status.exists?(original_due_on: Date.new(2026, 11, 9)),
        "the declaration prunes the date before the bill's first due date"
    end

    travel_to Date.new(2026, 11, 21) do
      RecurringTransaction::HistoryBackfiller.new(@family).run!

      assert_not series.recurring_occurrences.open_status.exists?(original_due_on: Date.new(2026, 11, 9)),
        "a backfill after the anchor has passed still owes nothing before it"
    end
  end

  test "resuming a declared bill paused before its history ran rebuilds that history" do
    past_payments("CITY WATER", 3)
    series = declare_bill("CITY WATER", run_history: false)
    series.update!(status: "paused")
    perform_enqueued_jobs(only: BackfillRecurringHistoryJob)
    assert_equal 0, confirmed_allocations_for(series), "a paused bill gets no history"

    perform_enqueued_jobs(only: BackfillRecurringHistoryJob) { series.update!(status: "active") }

    assert_equal 3, confirmed_allocations_for(series), "resuming queues the history the pause skipped"
  end

  test "resuming a bill that was never declared queues no history" do
    series = @family.recurring_transactions.create!(
      name: "CITY GAS", account: @account, amount: 40, currency: "USD",
      expected_day_of_month: 9, last_occurrence_date: Date.current,
      next_expected_date: Date.current + 1.month, status: "paused", manual: false
    )

    assert_no_enqueued_jobs(only: BackfillRecurringHistoryJob) { series.update!(status: "active") }
  end

  test "declaring a bill rebuilds its history and generates when the queue is down" do
    past_payments("CITY WATER", 3)
    BackfillRecurringHistoryJob.stubs(:perform_later).raises(StandardError, "queue down")

    series = nil
    assert_nothing_raised do
      series = declare_bill("CITY WATER", run_history: false)
    end

    assert_equal 3, confirmed_allocations_for(series), "the history runs in the request when it cannot be queued"
    assert series.recurring_occurrences.where("due_on >= ?", Date.current).exists?,
      "the upcoming occurrences are still generated"
  end


  test "amount_on reads the price in force on a date from the price history" do
    series = @family.recurring_transactions.create!(
      name: "Rent", account: @account, amount: 1_400, currency: "USD",
      expected_day_of_month: 1, last_occurrence_date: Date.current,
      next_expected_date: 1.month.from_now.to_date, status: "active", manual: true
    )
    series.recurring_price_changes.create!(effective_on: 6.months.ago.to_date, previous_amount: 1_100,
                                           new_amount: 1_200, currency: "USD", source: "user")
    series.recurring_price_changes.create!(effective_on: 2.months.ago.to_date, previous_amount: 1_200,
                                           new_amount: 1_400, currency: "USD", source: "user")

    assert_equal 1_100, series.amount_on(1.year.ago.to_date)
    assert_equal 1_200, series.amount_on(3.months.ago.to_date)
    assert_equal 1_400, series.amount_on(2.months.ago.to_date)
    assert_equal 1_400, series.amount_on(Date.current)
    assert_equal Money.new(1_200, "USD"), series.monthly_equivalent_amount(on: 3.months.ago.to_date)
  end

  test "editing the amount records the change from today, so the old price stays in history" do
    rent = create_rent(1_200)

    rent.update!(amount: 1_400)

    change = rent.recurring_price_changes.sole
    assert_equal [ Date.current, 1_200, 1_400, "USD" ], [ change.effective_on, change.previous_amount, change.new_amount, change.currency ]
    assert change.recorded_by_user?
    assert_equal 1_200, rent.amount_on(Date.yesterday)
    assert_equal 1_400, rent.amount_on(Date.current)
  end

  test "a second edit on the same day moves that day's change, and undoing it removes the change" do
    rent = create_rent(1_200)

    rent.update!(amount: 1_300)
    rent.update!(amount: 1_400)
    assert_equal [ 1_200, 1_400 ], [ rent.recurring_price_changes.sole.previous_amount, rent.recurring_price_changes.sole.new_amount ]

    rent.update!(amount: 1_200)
    assert_empty rent.recurring_price_changes.reload
  end

  test "an edit on the day of a detected change takes that change over" do
    rent = create_rent(1_200)
    rent.recurring_price_changes.create!(effective_on: Date.current, previous_amount: 1_200, new_amount: 1_300,
                                         currency: "USD", source: "detected")
    rent.update!(amount: 1_300)
    rent.update!(amount: 1_400)

    travel_to(Date.tomorrow) { rent.update!(amount: 1_300) }

    today = rent.recurring_price_changes.find_by!(effective_on: Date.current)
    assert_equal [ 1_200, 1_400 ], [ today.previous_amount, today.new_amount ]
    assert today.recorded_by_user?
    assert_equal 1_400, rent.reload.amount_on(Date.current)
    assert_equal 1_300, rent.amount_on(Date.tomorrow)
  end

  test "an amount the price history already reached records nothing more" do
    rent = create_rent(1_200)
    rent.recurring_price_changes.create!(effective_on: 1.week.ago.to_date, previous_amount: 1_200, new_amount: 1_400,
                                         currency: "USD", source: "detected")

    rent.update!(amount: 1_400)

    assert_equal 1, rent.recurring_price_changes.count
  end

  test "a change of currency, sign or a suggestion's amount is not a price change" do
    rent = create_rent(1_200)
    rent.update!(amount: 1_000, currency: "EUR")
    suggestion = create_rent(50, name: "Gym", status: "suggested")
    suggestion.update!(amount: 60)
    income = create_rent(-2_000, name: "Salary", bill_type: "income")
    income.update!(amount: -2_200)

    assert_empty RecurringPriceChange.where(recurring_transaction: [ rent, suggestion, income ])
  end

  test "obligations keeps expenses and payments into the given debt types, whatever the status" do
    expense = build_recurring(name: "Rent", status: "paused").tap(&:save!)
    into_loan = create_transfer_series("Mortgage", accounts(:loan))
    into_card = create_transfer_series("Card payment", accounts(:credit_card))

    results = @family.recurring_transactions.obligations(%w[Loan])

    assert_includes results, expense
    assert_includes results, into_loan
    assert_not_includes results, into_card
    assert_includes @family.recurring_transactions.obligations(%w[CreditCard Loan]), into_card
  end

  test "within_accounts keeps series whose every endpoint is in the given accounts" do
    shared = accounts(:depository)
    private_account = accounts(:connected)
    on_shared = @family.recurring_transactions.create!(
      name: "Shared bill", account: shared, amount: 10, currency: "USD", expected_day_of_month: 1,
      last_occurrence_date: Date.current, next_expected_date: 1.month.from_now.to_date, status: "active", manual: true
    )
    on_private = on_shared.dup.tap { |series| series.update!(name: "Private bill", account: private_account) }
    without_account = on_shared.dup.tap { |series| series.update!(name: "Legacy bill", account: nil) }

    results = @family.recurring_transactions.within_accounts(Account.where(id: shared.id))

    assert_includes results, on_shared
    assert_includes results, without_account
    assert_not_includes results, on_private
  end

  test "a bank reference needs an account and an expense bill" do
    series = @family.recurring_transactions.new(
      name: "Water", amount: 80, currency: "USD", expected_day_of_month: 5, last_occurrence_date: Date.current,
      next_expected_date: 1.month.from_now.to_date, status: "active", manual: true, bank_reference: "VN 4711"
    )
    assert_not series.valid?
    assert series.errors.added?(:bank_reference, :needs_account_and_expense)

    series.account = @account
    assert series.valid?

    series.bill_type = "income"
    series.amount = -80
    assert_not series.valid?
  end

  test "reference-only reads false where a reference cannot match" do
    series = @family.recurring_transactions.create!(
      name: "Water", account: @account, amount: 80, currency: "USD", expected_day_of_month: 5, last_occurrence_date: Date.current,
      next_expected_date: 1.month.from_now.to_date, status: "active", manual: true, bank_reference: "VN 4711", reference_only: true
    )
    assert series.reference_only?

    series.update_columns(account_id: nil)

    assert_not series.reload.reference_only?
  end

  test "covering ignores a reference-only bill's name and finds it by the reference in the note" do
    setup_covering_family
    declared = covering_series(name: "Netflix", amount: 50)
    declared.update!(bank_reference: "NFX 123", reference_only: true)
    bare = create_transaction(account: @account, amount: 50, name: "Netflix")
    referenced = create_transaction(account: @account, amount: 50, name: "something else")
    referenced.update!(notes: "NFX 123 monthly")

    assert_nil @family.recurring_transactions.covering(bare)
    assert_equal declared, @family.recurring_transactions.covering(referenced)
  end

  test "Identifier leaves a reference-only manual bill's variance to the matcher" do
    setup_covering_family
    declared = covering_series(name: "Netflix", amount: 50)
    declared.update!(bank_reference: "NFX 123", reference_only: true, occurrence_count: 9)
    create_transaction(account: @account, amount: 50, name: "Netflix", date: Date.current)

    RecurringTransaction.identify_patterns_for!(@family)

    assert_equal 9, declared.reload.occurrence_count
  end

  test "covering finds a reference-only bill by its note whatever the payment's amount" do
    setup_covering_family
    declared = covering_series(name: "Netflix", amount: 80)
    declared.update!(bank_reference: "NFX 123", reference_only: true)
    entry = create_transaction(account: @account, amount: 240, name: "something else")
    entry.update!(notes: "NFX 123 quarterly")

    assert_equal declared, @family.recurring_transactions.covering(entry)
  end

  test "covering never matches a refund of the opposite sign to a reference-only bill" do
    setup_covering_family
    declared = covering_series(name: "Netflix", amount: 80)
    declared.update!(bank_reference: "NFX 123", reference_only: true)
    refund = create_transaction(account: @account, amount: -240, name: "refund")
    refund.update!(notes: "NFX 123 refund")

    assert_nil @family.recurring_transactions.covering(refund)
  end

  test "covering finds a referenced bill by the note whatever the amount, unless another merchant is bound" do
    setup_covering_family
    declared = covering_series(name: "Netflix", amount: 80)
    declared.update!(bank_reference: "NFX 123")
    entry = create_transaction(account: @account, amount: 240, name: "something else")
    entry.update!(notes: "NFX 123 quarterly")

    assert_equal declared, @family.recurring_transactions.covering(entry)

    bound = covering_series(name: "Other", amount: 80, merchant: @merchant, dedup_scope: "bound")
    bound.update!(bank_reference: "BND 555")
    foreign = create_transaction(account: @account, amount: 240, name: "x", merchant: @family.merchants.create!(name: "Else"))
    foreign.update!(notes: "BND 555")

    assert_nil @family.recurring_transactions.covering(foreign)
  end

  private
    # Monthly charges on the 9th, the most recent one a month ago.
    def past_payments(name, count)
      base = Date.current.beginning_of_month + 8.days
      (1..count).map do |months_ago|
        @account.entries.create!(
          date: base - months_ago.months, amount: 80, currency: "USD", name: name,
          entryable: Transaction.new
        )
      end
    end

    # Declared through the add-bill path, first due next month on the 9th.
    # run_history: false leaves the queued history job for the test to run.
    def declare_bill(name, run_history: true)
      series = RecurringTransaction::DeclaredBill.new(
        family: @family,
        user: users(:family_admin),
        attrs: {
          name: name, amount: 80, account_id: @account.id,
          first_due_on: (Date.current.beginning_of_month + 8.days + 1.month).iso8601,
          frequency_preset: "monthly"
        }
      ).build
      save = -> { assert RecurringTransaction::DeclaredBill.save(series), series.errors.full_messages.to_sentence }
      run_history ? perform_enqueued_jobs(only: BackfillRecurringHistoryJob, &save) : save.call
      series
    end

    def confirmed_allocations_for(series)
      RecurringAllocation.joins(:recurring_occurrence)
                         .where(recurring_occurrences: { recurring_transaction_id: series.id }, state: "confirmed")
                         .count
    end

    # A detected bill on the outflow side of what later turns out to be a
    # monthly move between two of the family's own accounts.
    def transfer_shaped_suggestion(status: "suggested", manual: false, destination_account: nil, dedup_scope: "")
      @family.recurring_transactions.create!(
        account: @account, destination_account: destination_account, name: "Move to savings",
        amount: 500, currency: "USD", expected_day_of_month: 5, dedup_scope: dedup_scope,
        last_occurrence_date: Date.new(2026, 8, 5), next_expected_date: Date.new(2026, 9, 5),
        status: status, manual: manual, occurrence_count: 3
      )
    end

    # Two ordinary transactions linked by an auto-match the user has yet to
    # confirm, the state they are in when detection first sees them.
    def pending_transfer_leg_pair(date)
      outflow = @account.entries.create!(date: date, amount: 500, currency: "USD",
                                         name: "Move to savings", entryable: Transaction.new)
      inflow = accounts(:connected).entries.create!(date: date, amount: -500, currency: "USD",
                                                    name: "Move from checking", entryable: Transaction.new)
      Transfer.create!(outflow_transaction: outflow.entryable, inflow_transaction: inflow.entryable, status: "pending")
    end

    def create_rent(amount, name: "Rent", **attributes)
      @family.recurring_transactions.create!(
        name: name, account: @account, amount: amount, currency: "USD",
        expected_day_of_month: 1, last_occurrence_date: Date.current,
        next_expected_date: 1.month.from_now.to_date, status: "active", manual: true, **attributes
      )
    end

    def build_transfer_between(source, destination, date, amount: 2000)
      outflow = source.entries.create!(
        date: date, amount: amount, currency: "USD", name: "raw",
        entryable: Transaction.new(kind: "standard")
      )
      inflow = destination.entries.create!(
        date: date, amount: -amount, currency: "USD", name: "raw",
        entryable: Transaction.new(kind: "standard")
      )
      Transfer.create!(outflow_transaction: outflow.entryable, inflow_transaction: inflow.entryable)
    end

    def create_transfer_series(name, destination)
      @family.recurring_transactions.create!(
        name: name, account: @account, destination_account: destination, amount: 100, currency: "USD",
        expected_day_of_month: 5, last_occurrence_date: Date.current,
        next_expected_date: 5.days.from_now.to_date, status: "active", manual: true
      )
    end

    def stale_hint_series
      stale = 45.days.ago.to_date
      series = @family.recurring_transactions.create!(
        name: "Gym #{stale}", account: accounts(:depository), amount: 60,
        currency: "USD", status: "active", bill_type: "subscription", manual: true,
        dedup_scope: "gym-#{stale}", expected_day_of_month: stale.day,
        last_occurrence_date: stale << 1, next_expected_date: stale
      )
      series.reload
    end

    def build_recurring(**overrides)
      @family.recurring_transactions.build({
        account: @account,
        merchant: @merchant,
        amount: 29.99,
        currency: "USD",
        expected_day_of_month: 15,
        last_occurrence_date: Date.current,
        next_expected_date: 1.month.from_now.to_date,
        status: "active"
      }.merge(overrides))
    end

    def setup_covering_family
      @family = families(:empty)
      @account = @family.accounts.create! name: "Test", balance: 0, currency: "USD", accountable: Depository.new
      @merchant = @family.merchants.create! name: "Betashares"
    end

    def covering_series(amount:, merchant: nil, name: nil, account: @account, currency: "USD", status: "active", manual: true, dedup_scope: "")
      @family.recurring_transactions.create!(
        account: account, merchant: merchant, name: name, amount: amount, currency: currency,
        dedup_scope: dedup_scope, expected_day_of_month: Date.current.day,
        last_occurrence_date: 1.month.ago.to_date, next_expected_date: Date.current,
        status: status, manual: manual, occurrence_count: 1
      )
    end
end
