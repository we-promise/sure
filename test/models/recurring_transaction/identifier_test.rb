require "test_helper"

class RecurringTransaction::IdentifierTest < ActiveSupport::TestCase
  def setup
    @family = families(:dylan_family)
    @identifier = RecurringTransaction::Identifier.new(@family)
    @family.recurring_transactions.destroy_all
  end

  test "investment account activity is not offered as a bill or an income source" do
    # Brokerage and retirement feeds deliver dividends, reinvestments and
    # payroll contributions as plain Transaction rows, monthly and tightly
    # clustered -- the exact shape the detector looks for.
    investment = accounts(:investment)
    assert_equal "Investment", investment.accountable_type

    3.times do |i|
      # A monthly dividend reinvestment: looks exactly like a subscription.
      investment.entries.create!(
        date: (i + 1).months.ago.to_date,
        amount: 7.24,
        currency: "USD",
        name: "REINVESTMENT FIDELITY US BOND INDEX",
        entryable: Transaction.new
      )

      # A payroll 401k contribution: an inflow, so it reads as recurring income.
      investment.entries.create!(
        date: (i + 1).months.ago.to_date,
        amount: -437.50,
        currency: "USD",
        name: "LEGAL & GENERAL S&P DC CIT",
        entryable: Transaction.new
      )
    end

    # Crypto is excluded by the same constant. Without its own entries the test
    # would still pass if "Crypto" were dropped from NON_BILLABLE_ACCOUNTABLE_TYPES.
    crypto = accounts(:crypto)
    assert_equal "Crypto", crypto.accountable_type

    3.times do |i|
      crypto.entries.create!(
        date: (i + 1).months.ago.to_date, amount: 12.50, currency: "USD",
        name: "EXCHANGE TRADING FEE", entryable: Transaction.new
      )
      crypto.entries.create!(
        date: (i + 1).months.ago.to_date, amount: -60.00, currency: "USD",
        name: "STAKING REWARD", entryable: Transaction.new
      )
    end

    bill_names = @identifier.candidate_patterns(sign: :outflow, min_occurrences: 2).map { |p| p[:name] }
    assert_not_includes bill_names, "REINVESTMENT FIDELITY US BOND INDEX"
    assert_not_includes bill_names, "EXCHANGE TRADING FEE"

    income_names = @identifier.income_source_candidates(min_occurrences: 2).map { |c| c[:name] }
    assert_not_includes income_names, "LEGAL & GENERAL S&P DC CIT"
    assert_not_includes income_names, "STAKING REWARD"

    # And the automatic pipeline does not create series for them either.
    assert_no_difference "@family.recurring_transactions.count" do
      @identifier.identify_recurring_patterns
    end
  end

  test "candidate_patterns offers undeclared recurring shapes and skips claimed, junk, and wrong-sign ones" do
    account = @family.accounts.first

    # An undeclared recurring charge: two occurrences on the same day.
    2.times do |i|
      account.entries.create!(
        date: (i + 1).months.ago.to_date,
        amount: 45.00,
        currency: "USD",
        name: "City Water",
        entryable: Transaction.create!(category: categories(:food_and_drink))
      )
    end

    # A recurring deposit: inflow, so an income candidate only.
    2.times do |i|
      account.entries.create!(
        date: (i + 1).months.ago.to_date,
        amount: -1840.00,
        currency: "USD",
        name: "ACME PAYROLL",
        entryable: Transaction.create!(category: categories(:food_and_drink))
      )
    end

    # A penny sweep recurs but is never worth offering.
    2.times do |i|
      account.entries.create!(
        date: (i + 1).months.ago.to_date,
        amount: 0.01,
        currency: "USD",
        name: "To Car Vault",
        entryable: Transaction.create!(category: categories(:food_and_drink))
      )
    end

    # An already-declared charge must not be re-offered.
    2.times do |i|
      account.entries.create!(
        date: (i + 1).months.ago.to_date,
        amount: 90.00,
        currency: "USD",
        name: "Internet Co",
        entryable: Transaction.create!(category: categories(:food_and_drink))
      )
    end
    @family.recurring_transactions.create!(
      name: "Internet Co",
      account: account,
      amount: 90.00,
      currency: "USD",
      expected_day_of_month: 15,
      last_occurrence_date: 1.month.ago.to_date,
      next_expected_date: 1.month.from_now.to_date,
      status: "active",
      manual: true
    )

    bill_names = @identifier.candidate_patterns(sign: :outflow).map { |pattern| pattern[:name] }
    income_names = @identifier.candidate_patterns(sign: :inflow).map { |pattern| pattern[:name] }

    assert_includes bill_names, "City Water"
    assert_not_includes bill_names, "ACME PAYROLL", "inflows are not bill candidates"
    assert_not_includes bill_names, "To Car Vault", "sub-dollar patterns are junk"
    assert_not_includes bill_names, "Internet Co", "declared series are not re-offered"
    assert_equal [ "ACME PAYROLL" ], income_names
  end

  test "income_source_candidates surfaces a variable weekly paycheck the pattern gate cannot see" do
    account = @family.accounts.first

    # Weekly pay, hours-driven amounts: no amount cluster, no stable day of month.
    [ [ 63, 1199.0 ], [ 56, 1393.75 ], [ 49, 1996.81 ], [ 42, 434.95 ], [ 35, 1254.77 ] ].each do |days_ago, amount|
      account.entries.create!(
        date: days_ago.days.ago.to_date,
        amount: -amount,
        currency: "USD",
        name: "ACME PAYROLL",
        entryable: Transaction.create!(category: categories(:food_and_drink))
      )
    end

    # Interest pennies recur but are never a payday.
    2.times do |i|
      account.entries.create!(
        date: (i + 1).months.ago.end_of_month,
        amount: -0.31,
        currency: "USD",
        name: "Interest earned",
        entryable: Transaction.create!(category: categories(:food_and_drink))
      )
    end

    candidates = @identifier.income_source_candidates

    assert_equal [ "ACME PAYROLL" ], candidates.map { |candidate| candidate[:name] }
    assert_equal 5, candidates.first[:occurrence_count]
    assert @identifier.candidate_patterns(sign: :inflow).none? { |pattern| pattern[:occurrence_count] == 5 },
           "the amount-cluster path cannot see the whole variable-pay source; the source path must"
  end

  test "income_source_candidates skips sources already declared as income regardless of amount" do
    account = @family.accounts.first

    [ [ 40, 1500.0 ], [ 26, 900.0 ], [ 12, 2100.0 ] ].each do |days_ago, amount|
      account.entries.create!(
        date: days_ago.days.ago.to_date,
        amount: -amount,
        currency: "USD",
        name: "ACME PAYROLL",
        entryable: Transaction.create!(category: categories(:food_and_drink))
      )
    end

    @family.recurring_transactions.create!(
      name: "ACME PAYROLL",
      account: account,
      amount: -1800.00,
      currency: "USD",
      bill_type: "income",
      expected_day_of_month: 15,
      last_occurrence_date: 12.days.ago.to_date,
      next_expected_date: Date.current + 2,
      status: "active",
      manual: true
    )

    assert_empty @identifier.income_source_candidates
  end

  test "candidate_patterns needs only two consistent occurrences while identify still needs three" do
    account = @family.accounts.first

    2.times do |i|
      account.entries.create!(
        date: (i + 1).months.ago.to_date,
        amount: 45.00,
        currency: "USD",
        name: "City Water",
        entryable: Transaction.create!(category: categories(:food_and_drink))
      )
    end

    assert_equal 1, @identifier.candidate_patterns(sign: :outflow).size
    assert_equal 0, @identifier.identify_recurring_patterns
  end

  test "identifies recurring pattern with transactions on similar days mid-month" do
    account = @family.accounts.first
    merchant = merchants(:netflix)

    # Create 3 transactions on days 5, 6, 7 (clearly clustered)
    [ 5, 6, 7 ].each_with_index do |day, i|
      transaction = Transaction.create!(
        merchant: merchant,
        category: categories(:food_and_drink)
      )
      account.entries.create!(
        date: i.months.ago.beginning_of_month + (day - 1).days,
        amount: 15.99,
        currency: "USD",
        name: "Netflix Subscription",
        entryable: transaction
      )
    end

    patterns_count = @identifier.identify_recurring_patterns

    assert_equal 1, patterns_count
    assert_equal 1, @family.recurring_transactions.count

    recurring = @family.recurring_transactions.first
    assert_equal merchant, recurring.merchant
    assert_equal 15.99, recurring.amount
    assert_in_delta 6, recurring.expected_day_of_month, 1  # Should be around day 6
  end

  test "identifies recurring pattern with transactions wrapping month boundary" do
    account = @family.accounts.first
    merchant = merchants(:netflix)

    # Create 3 transactions on days 30, 31, 1 (wraps around month boundary)
    dates = [
      2.months.ago.end_of_month - 1.day,  # Day 30
      1.month.ago.end_of_month,           # Day 31
      Date.current.beginning_of_month     # Day 1
    ]

    dates.each do |date|
      transaction = Transaction.create!(
        merchant: merchant,
        category: categories(:food_and_drink)
      )
      account.entries.create!(
        date: date,
        amount: 15.99,
        currency: "USD",
        name: "Netflix Subscription",
        entryable: transaction
      )
    end

    patterns_count = @identifier.identify_recurring_patterns

    assert_equal 1, patterns_count, "Should identify pattern wrapping month boundary"
    assert_equal 1, @family.recurring_transactions.count

    recurring = @family.recurring_transactions.first
    assert_equal merchant, recurring.merchant
    assert_equal 15.99, recurring.amount
    # Add validation that expected_day is near 31 or 1, not mid-month
    assert_includes [ 30, 31, 1 ], recurring.expected_day_of_month,
      "Expected day should be near month boundary (30, 31, or 1), not mid-month. Got: #{recurring.expected_day_of_month}"
  end

  test "identifies recurring pattern with transactions spanning end and start of month" do
    account = @family.accounts.first
    merchant = merchants(:netflix)

    # Days 30, 31, 1 and 2: all within the 2-day tolerance of the expected
    # day ON THE CIRCLE, which is what makes a month-boundary biller one
    # pattern. (A wider wobble is deliberately no longer a pattern:
    # consistency is per-occurrence, not on average.)
    dates = [
      Date.new(2026, 5, 30),
      Date.new(2026, 5, 31),
      Date.new(2026, 7, 1),
      Date.new(2026, 8, 2)
    ]

    dates.each do |date|
      transaction = Transaction.create!(
        merchant: merchant,
        category: categories(:food_and_drink)
      )
      account.entries.create!(
        date: date,
        amount: 15.99,
        currency: "USD",
        name: "Netflix Subscription",
        entryable: transaction
      )
    end

    patterns_count = travel_to(Date.new(2026, 8, 13)) { @identifier.identify_recurring_patterns }

    assert_equal 1, patterns_count, "Should identify pattern with circular clustering at month boundary"
    assert_equal 1, @family.recurring_transactions.count

    recurring = @family.recurring_transactions.first
    assert_equal merchant, recurring.merchant
    assert_equal 15.99, recurring.amount
    # Validate expected_day falls within the cluster range (28-31 or 1-2), not an outlier like day 15
    assert_includes (28..31).to_a + [ 1, 2 ], recurring.expected_day_of_month,
      "Expected day should be within cluster range (28-31 or 1-2), not mid-month. Got: #{recurring.expected_day_of_month}"
  end

  test "does not identify pattern when days are not clustered" do
    account = @family.accounts.first
    merchant = merchants(:netflix)

    # Create 3 transactions on days 1, 15, 30 (widely spread, should not cluster)
    [ 1, 15, 30 ].each_with_index do |day, i|
      transaction = Transaction.create!(
        merchant: merchant,
        category: categories(:food_and_drink)
      )
      account.entries.create!(
        date: i.months.ago.beginning_of_month + (day - 1).days,
        amount: 15.99,
        currency: "USD",
        name: "Netflix Subscription",
        entryable: transaction
      )
    end

    patterns_count = @identifier.identify_recurring_patterns

    assert_equal 0, patterns_count
    assert_equal 0, @family.recurring_transactions.count
  end

  test "does not identify pattern with fewer than 3 occurrences" do
    account = @family.accounts.first
    merchant = merchants(:netflix)

    # Create only 2 transactions
    [ 5, 6 ].each_with_index do |day, i|
      transaction = Transaction.create!(
        merchant: merchant,
        category: categories(:food_and_drink)
      )
      account.entries.create!(
        date: i.months.ago.beginning_of_month + (day - 1).days,
        amount: 15.99,
        currency: "USD",
        name: "Netflix Subscription",
        entryable: transaction
      )
    end

    patterns_count = @identifier.identify_recurring_patterns

    assert_equal 0, patterns_count
    assert_equal 0, @family.recurring_transactions.count
  end

  test "updates existing recurring transaction when pattern is found again" do
    account = @family.accounts.first
    merchant = merchants(:amazon)  # Use different merchant to avoid fixture conflicts

    # Create initial recurring transaction
    existing = @family.recurring_transactions.create!(
      account: account,
      merchant: merchant,
      amount: 29.99,
      currency: "USD",
      expected_day_of_month: 15,
      last_occurrence_date: 2.months.ago.to_date,
      next_expected_date: 1.month.ago.to_date,
      occurrence_count: 2,
      status: "active"
    )

    # Create 3 new transactions on similar clustered days
    [ 0, 1, 2 ].each do |months_ago|
      transaction = Transaction.create!(
        merchant: merchant,
        category: categories(:food_and_drink)
      )
      account.entries.create!(
        date: months_ago.months.ago.beginning_of_month + 14.days,  # Day 15
        amount: 29.99,
        currency: "USD",
        name: "Amazon Purchase",
        entryable: transaction
      )
    end

    assert_no_difference "@family.recurring_transactions.count" do
      @identifier.identify_recurring_patterns
    end

    recurring = @family.recurring_transactions.first
    assert_equal existing.id, recurring.id, "Should update existing recurring transaction"
    assert_equal "active", recurring.status
    # Verify last_occurrence_date was updated
    assert recurring.last_occurrence_date >= 2.months.ago.to_date
  end

  test "identifies name patterns without per-pattern recurring transaction lookups" do
    account = @family.accounts.first
    names = Array.new(4) { |index| "Performance Subscription #{index}" }

    names.each_with_index do |name, index|
      create_name_pattern_entries(
        account: account,
        name: name,
        amount: 40 + index,
        day: 5
      )
    end

    queries = capture_sql_queries do
      assert_equal names.size, @identifier.identify_recurring_patterns
    end

    recurring_lookup_queries = queries.grep(
      /SELECT "recurring_transactions"\.\* FROM "recurring_transactions" WHERE .*"recurring_transactions"\."name" = .*LIMIT/
    )

    assert_empty recurring_lookup_queries
    assert_equal names.size, @family.recurring_transactions.where(name: names).count
  end

  test "claims the nearest existing series per amount cluster without per-pattern lookups" do
    account = @family.accounts.first
    name = "Tiered Performance Subscription"

    # Two tiers under one identity: the second carries a dedup_scope
    # discriminator, exactly as the detector stamps it.
    recurring_transactions = [ 40, 55 ].map do |amount|
      create_name_pattern_entries(
        account: account,
        name: name,
        amount: amount,
        day: 5
      )

      @family.recurring_transactions.create!(
        account: account,
        name: name,
        amount: amount,
        dedup_scope: amount == 40 ? "" : amount.to_s,
        currency: "USD",
        expected_day_of_month: 5,
        last_occurrence_date: 4.months.ago.to_date,
        next_expected_date: 1.month.from_now.to_date,
        occurrence_count: 1,
        status: "active"
      )
    end

    queries = nil
    assert_no_difference -> { @family.recurring_transactions.count } do
      queries = capture_sql_queries do
        @identifier.identify_recurring_patterns
      end
    end

    recurring_lookup_queries = queries.grep(
      /SELECT "recurring_transactions"\.\* FROM "recurring_transactions" WHERE .*"recurring_transactions"\."name" = .*LIMIT/
    )

    assert_empty recurring_lookup_queries
    recurring_transactions.each do |recurring|
      assert_equal 3, recurring.reload.occurrence_count
    end
  end

  test "refreshes claimed series without per-series recurrence rule or account lookups" do
    account = @family.accounts.first
    names = Array.new(3) { |index| "Claimed Performance Subscription #{index}" }

    names.each_with_index do |name, index|
      create_name_pattern_entries(account: account, name: name, amount: 40 + index, day: 5)

      @family.recurring_transactions.create!(
        account: account,
        name: name,
        amount: 40 + index,
        currency: "USD",
        expected_day_of_month: 5,
        last_occurrence_date: 4.months.ago.to_date,
        next_expected_date: 1.month.from_now.to_date,
        occurrence_count: 1,
        status: "active"
      )
    end

    queries = nil
    assert_no_difference -> { @family.recurring_transactions.count } do
      queries = capture_sql_queries do
        @identifier.identify_recurring_patterns
      end
    end

    # One batched preload is fine; a query per claimed series is the N+1.
    rule_queries = queries.grep(/\ASELECT .*FROM "recurrence_rules"/)
    account_queries = queries.grep(/\ASELECT "accounts"\.\* FROM "accounts" WHERE "accounts"\."id"/)

    assert_operator rule_queries.size, :<=, 1, rule_queries.join(" | ")
    assert_operator account_queries.size, :<=, 1, account_queries.join(" | ")
    @family.recurring_transactions.where(name: names).each do |recurring|
      assert_equal 3, recurring.occurrence_count
    end
  end

  test "updates manual recurring variance without per-recurring entry lookups" do
    account = @family.accounts.first
    names = Array.new(4) { |index| "Manual Performance Subscription #{index}" }

    recurring_transactions = names.each_with_index.map do |name, index|
      create_name_pattern_entries(
        account: account,
        name: name,
        amount: 50 + index,
        day: 6
      )

      @family.recurring_transactions.create!(
        account: account,
        name: name,
        amount: 50 + index,
        currency: "USD",
        expected_day_of_month: 6,
        last_occurrence_date: 4.months.ago.to_date,
        next_expected_date: 1.month.from_now.to_date,
        occurrence_count: 1,
        status: "active",
        manual: true
      )
    end

    queries = nil
    assert_no_difference -> { @family.recurring_transactions.count } do
      queries = capture_sql_queries do
        @identifier.identify_recurring_patterns
      end
    end

    entry_lookup_queries = queries.grep(
      /FROM "entries".*AND "entries"\."name" = .*ORDER BY "entries"\."date" DESC/
    )

    assert_empty entry_lookup_queries
    recurring_transactions.each do |recurring|
      assert_equal 3, recurring.reload.occurrence_count
    end
  end

  test "updates manual recurring variance across 1 to 31 month boundary" do
    travel_to Date.new(2026, 6, 7) do
      account = @family.accounts.first
      name = "Boundary Performance Subscription"
      recurring = @family.recurring_transactions.create!(
        account: account,
        name: name,
        amount: 72,
        currency: "USD",
        expected_day_of_month: 1,
        last_occurrence_date: 3.months.ago.to_date,
        next_expected_date: 1.month.from_now.to_date,
        occurrence_count: 0,
        status: "active",
        manual: true
      )

      transaction = Transaction.create!(
        category: categories(:food_and_drink)
      )
      account.entries.create!(
        date: Date.new(2026, 5, 31),
        amount: 72,
        currency: "USD",
        name: name,
        entryable: transaction
      )

      assert_no_difference -> { @family.recurring_transactions.count } do
        @identifier.identify_recurring_patterns
      end

      recurring.reload
      assert_equal 1, recurring.occurrence_count
      assert_equal 72, recurring.expected_amount_min
      assert_equal Date.new(2026, 5, 31), recurring.last_occurrence_date
    end
  end

  test "updates manual recurring variance for expected end of month in February" do
    account = @family.accounts.first

    travel_to Date.new(2026, 3, 7) do
      name = "Non Leap Boundary Subscription"
      recurring = @family.recurring_transactions.create!(
        account: account,
        name: name,
        amount: 82,
        currency: "USD",
        expected_day_of_month: 31,
        last_occurrence_date: 3.months.ago.to_date,
        next_expected_date: 1.month.from_now.to_date,
        occurrence_count: 0,
        status: "active",
        manual: true
      )

      transaction = Transaction.create!(
        category: categories(:food_and_drink)
      )
      account.entries.create!(
        date: Date.new(2026, 2, 28),
        amount: 82,
        currency: "USD",
        name: name,
        entryable: transaction
      )

      @identifier.identify_recurring_patterns

      recurring.reload
      assert_equal 1, recurring.occurrence_count
      assert_equal Date.new(2026, 2, 28), recurring.last_occurrence_date
    end

    travel_to Date.new(2024, 3, 7) do
      name = "Leap Boundary Subscription"
      recurring = @family.recurring_transactions.create!(
        account: account,
        name: name,
        amount: 92,
        currency: "USD",
        expected_day_of_month: 31,
        last_occurrence_date: 3.months.ago.to_date,
        next_expected_date: 1.month.from_now.to_date,
        occurrence_count: 0,
        status: "active",
        manual: true
      )

      transaction = Transaction.create!(
        category: categories(:food_and_drink)
      )
      account.entries.create!(
        date: Date.new(2024, 2, 29),
        amount: 92,
        currency: "USD",
        name: name,
        entryable: transaction
      )

      @identifier.identify_recurring_patterns

      recurring.reload
      assert_equal 1, recurring.occurrence_count
      assert_equal Date.new(2024, 2, 29), recurring.last_occurrence_date
    end
  end

  [ true, false ].each do |manual|
    test "refreshes a finished #{manual ? "manual" : "detected"} installment without clearing its next date" do
      travel_to Date.new(2026, 12, 4) do
        account = accounts(:depository)
        dates = [ Date.new(2026, 9, 15), Date.new(2026, 10, 15), Date.new(2026, 11, 15) ]
        recurring = @family.recurring_transactions.create!(
          account: account, name: "Finished installment", amount: 100, currency: "USD",
          bill_type: "installment", manual: manual, status: "active",
          expected_day_of_month: 15, anchor_date: dates.first,
          end_mode: "after_count", end_after_count: 3,
          last_occurrence_date: dates.first, next_expected_date: dates.last
        )
        entries = dates.map do |date|
          account.entries.create!(
            name: recurring.name, date: date, amount: 100, currency: "USD",
            entryable: Transaction.new
          )
        end
        RecurringTransaction::OccurrenceGenerator.new(recurring).backfill!(from: dates.first, through: dates.last)
        recurring.recurring_occurrences.order(:due_on).zip(entries).each do |occurrence, entry|
          RecurringTransaction::Allocator.new(occurrence).allocate!(entry: entry)
        end
        occurrence_ids = recurring.recurring_occurrences.order(:due_on).pluck(:id)
        assert_equal 3, occurrence_ids.size
        allocation_ids = RecurringAllocation.where(recurring_occurrence_id: occurrence_ids).order(:id).pluck(:id)

        2.times { @identifier.identify_recurring_patterns }

        recurring.reload
        assert_equal dates.last, recurring.next_expected_date
        assert_equal dates.last, recurring.last_occurrence_date
        assert_equal 3, recurring.occurrence_count
        assert_equal 100, recurring.expected_amount_avg
        assert_equal "active", recurring.status
        assert_nil recurring.schedule.next_occurrence_after(dates.last)
        assert_equal occurrence_ids, recurring.recurring_occurrences.order(:due_on).pluck(:id)
        assert_equal 3, recurring.recurring_occurrences.paid.count
        assert_equal allocation_ids, RecurringAllocation.where(recurring_occurrence_id: occurrence_ids).order(:id).pluck(:id)
      end
    end
  end

  [ "after_count", "on_date" ].each do |end_mode|
    test "refreshes a finite detected plan without counting charges after its #{end_mode} end" do
      travel_to Date.new(2026, 12, 15) do
        account = accounts(:depository)
        merchant = merchants(:netflix)
        final_date = Date.new(2026, 11, 15)
        recurring = @family.recurring_transactions.create!(
          account: account, merchant: merchant, amount: 100, currency: "USD",
          bill_type: "installment", manual: false, status: "active",
          expected_day_of_month: 15, anchor_date: Date.new(2026, 9, 15),
          end_mode: end_mode, end_after_count: end_mode == "after_count" ? 3 : nil,
          end_on: end_mode == "on_date" ? final_date : nil,
          last_occurrence_date: Date.new(2026, 9, 15), next_expected_date: final_date, occurrence_count: 1
        )
        [ 9, 10, 11, 12 ].each do |month|
          account.entries.create!(
            name: "Installment charge", date: Date.new(2026, month, 15), amount: 100, currency: "USD",
            entryable: Transaction.new(merchant: merchant)
          )
        end

        2.times { @identifier.identify_recurring_patterns }

        recurring.reload
        assert_equal 3, recurring.occurrence_count
        assert_equal final_date, recurring.last_occurrence_date
        assert_equal final_date, recurring.next_expected_date
        assert_equal 100, recurring.expected_amount_avg
        assert_equal "active", recurring.status

        [ 1, 2 ].each do |month|
          account.entries.create!(
            name: "Installment charge", date: Date.new(2027, month, 15), amount: 100, currency: "USD",
            entryable: Transaction.new(merchant: merchant)
          )
          travel_to Date.new(2027, month, 15)
          @identifier.identify_recurring_patterns

          recurring.reload
          assert_equal 3, recurring.occurrence_count
          assert_equal final_date, recurring.last_occurrence_date
        end
        travel_to Date.new(2027, 2, 16)
        @identifier.identify_recurring_patterns

        recurring.reload
        assert_equal 3, recurring.occurrence_count
        assert_equal final_date, recurring.last_occurrence_date
      end
    end
  end

  test "a completed finite plan keeps its day when matching payments drift" do
    travel_to Date.new(2026, 12, 16) do
      account = accounts(:depository)
      recurring = @family.recurring_transactions.create!(
        account: account, name: "Completed plan", amount: 100, currency: "USD",
        manual: false, status: "active", bill_type: "installment",
        expected_day_of_month: 15, anchor_date: Date.new(2026, 9, 15),
        end_mode: "after_count", end_after_count: 3,
        last_occurrence_date: Date.new(2026, 11, 16),
        next_expected_date: Date.new(2026, 11, 15), occurrence_count: 3
      )
      rule = recurring.recurrence_rules.create!(frequency: "monthly", day_of_month: 15)
      [ 9, 10, 11, 12 ].each do |month|
        account.entries.create!(
          name: recurring.name, date: Date.new(2026, month, 16), amount: 100,
          currency: "USD", entryable: Transaction.new
        )
      end

      @identifier.identify_recurring_patterns

      assert_equal 15, recurring.reload.expected_day_of_month
      assert_equal 15, rule.reload.day_of_month
      assert_equal 3, recurring.occurrence_count
      assert_equal Date.new(2026, 11, 16), recurring.last_occurrence_date
      assert_equal Date.new(2026, 11, 15), recurring.next_expected_date
    end
  end

  [ 2, 12 ].each do |day|
    test "an unpinned finite monthly plan learns a shifted charge day of #{day}" do
      travel_to Date.new(2026, 6, 20) do
        account = accounts(:depository)
        recurring = @family.recurring_transactions.create!(
          account: account, name: "Shifted finite plan", amount: 100, currency: "USD",
          manual: false, status: "active", bill_type: "installment",
          expected_day_of_month: 5, anchor_date: Date.new(2026, 4, 5),
          end_mode: "after_count", end_after_count: 6,
          last_occurrence_date: Date.new(2026, 5, 5),
          next_expected_date: Date.new(2026, 6, 5), occurrence_count: 2
        )
        rule = recurring.recurrence_rules.create!(frequency: "monthly", day_of_month: 5)
        [ 4, 5, 6 ].each_with_index do |month, index|
          account.entries.create!(
            name: recurring.name, date: Date.new(2026, month, day), amount: 99 + index,
            currency: "USD", entryable: Transaction.new
          )
        end

        2.times { @identifier.identify_recurring_patterns }

        recurring.reload
        assert_equal day, recurring.expected_day_of_month
        assert_equal day, rule.reload.day_of_month
        assert_equal Date.new(2026, 7, day), recurring.next_expected_date
        assert_equal Date.new(2026, 6, day), recurring.last_occurrence_date
        assert_equal 3, recurring.occurrence_count
        assert_equal 99, recurring.expected_amount_min
        assert_equal 101, recurring.expected_amount_max
        assert_equal 100, recurring.expected_amount_avg
        assert_equal Date.new(2026, 4, day), recurring.anchor_date
        assert_equal 6, recurring.schedule.occurrences_between(Date.new(2026, 4, 1), Date.new(2026, 10, 31)).size
      end
    end
  end

  test "discovering a finite plan's final payment preserves recorded history outside the lookback" do
    travel_to Date.new(2027, 1, 15) do
      account = accounts(:depository)
      recurring = @family.recurring_transactions.create!(
        account: account, name: "Long finite plan", amount: 100, currency: "USD",
        manual: false, status: "active", bill_type: "installment",
        expected_day_of_month: 15, anchor_date: Date.new(2026, 6, 15),
        end_mode: "after_count", end_after_count: 6,
        last_occurrence_date: Date.new(2026, 9, 15),
        next_expected_date: Date.new(2026, 10, 15), occurrence_count: 4
      )
      [ Date.new(2026, 10, 15), Date.new(2026, 11, 15), Date.new(2026, 12, 15), Date.new(2027, 1, 15) ].each do |date|
        account.entries.create!(
          name: recurring.name, date: date, amount: 100, currency: "USD", entryable: Transaction.new
        )
      end

      2.times { @identifier.identify_recurring_patterns }

      recurring.reload
      assert_equal 6, recurring.occurrence_count
      assert_equal Date.new(2026, 11, 15), recurring.last_occurrence_date
      assert_nil recurring.schedule.first_occurrence_after(recurring.last_occurrence_date)
    end
  end

  test "correcting an early payment across a month boundary does not count it twice" do
    travel_to Date.new(2026, 6, 15) do
      account = accounts(:depository)
      recurring = @family.recurring_transactions.create!(
        account: account, name: "Month boundary plan", amount: 100, currency: "USD",
        manual: false, status: "active", bill_type: "installment",
        expected_day_of_month: 1, anchor_date: Date.new(2026, 4, 1),
        end_mode: "after_count", end_after_count: 3,
        last_occurrence_date: Date.new(2026, 4, 30),
        next_expected_date: Date.new(2026, 6, 1), occurrence_count: 2
      )
      entries = [ Date.new(2026, 4, 1), Date.new(2026, 4, 30), Date.new(2026, 6, 1) ].map do |date|
        account.entries.create!(
          name: recurring.name, date: date, amount: 100, currency: "USD", entryable: Transaction.new
        )
      end
      entries.second.update!(date: Date.new(2026, 5, 1))

      2.times { @identifier.identify_recurring_patterns }

      recurring.reload
      assert_equal 3, recurring.occurrence_count
      assert_equal Date.new(2026, 6, 1), recurring.last_occurrence_date
      assert_equal Date.new(2026, 6, 1), recurring.next_expected_date
    end
  end

  [ Date.new(2026, 6, 16), Date.new(2026, 7, 16) ].each do |refresh_date|
    test "a six-payment manual plan retains its history when first refreshed on #{refresh_date}" do
      travel_to refresh_date do
        account = accounts(:depository)
        final_date = Date.new(2026, 6, 15)
        recurring = @family.recurring_transactions.create!(
          account: account, name: "Six-payment manual plan", amount: 100, currency: "USD",
          manual: true, status: "active", bill_type: "installment",
          expected_day_of_month: 15, anchor_date: Date.new(2026, 1, 15),
          end_mode: "after_count", end_after_count: 6,
          last_occurrence_date: Date.new(2026, 5, 15),
          next_expected_date: final_date, occurrence_count: 5
        )
        (1..6).each do |month|
          account.entries.create!(
            name: recurring.name, date: Date.new(2026, month, 15), amount: 100,
            currency: "USD", entryable: Transaction.new
          )
        end

        @identifier.identify_recurring_patterns
        assert_equal 6, recurring.reload.occurrence_count
        assert_equal final_date, recurring.last_occurrence_date

        travel 1.month
        2.times { @identifier.identify_recurring_patterns }

        recurring.reload
        assert_equal 6, recurring.occurrence_count
        assert_equal final_date, recurring.last_occurrence_date
        assert_equal final_date, recurring.next_expected_date
      end
    end
  end

  test "a manual single-payment plan records its first observed payment" do
    travel_to Date.new(2026, 6, 16) do
      account = accounts(:depository)
      due_date = Date.new(2026, 6, 15)
      recurring = @family.recurring_transactions.create!(
        account: account, name: "Single payment", amount: 100, currency: "USD",
        manual: true, status: "active", expected_day_of_month: 15, anchor_date: due_date,
        end_mode: "after_count", end_after_count: 1,
        last_occurrence_date: due_date, next_expected_date: due_date, occurrence_count: 0
      )
      account.entries.create!(
        name: recurring.name, date: due_date, amount: 100, currency: "USD", entryable: Transaction.new
      )

      2.times { @identifier.identify_recurring_patterns }

      assert_equal 1, recurring.reload.occurrence_count
      assert_equal due_date, recurring.last_occurrence_date
    end
  end

  [
    [ 5, Date.new(2026, 5, 1), 6, Date.new(2026, 5, 31) ],
    [ 6, Date.new(2026, 6, 1), 8, Date.new(2026, 6, 30) ]
  ].each do |recorded_count, recorded_date, payment_limit, shifted_watermark|
    test "shifted month-end payments retain the identity of #{recorded_count} recorded installments" do
      travel_to Date.new(2026, 6, 15) do
        account = accounts(:depository)
        recurring = @family.recurring_transactions.create!(
          account: account, name: "Month-end shift", amount: 100, currency: "USD",
          manual: false, status: "active", bill_type: "installment",
          expected_day_of_month: 1, anchor_date: Date.new(2026, 1, 1),
          end_mode: "after_count", end_after_count: payment_limit,
          last_occurrence_date: recorded_date, next_expected_date: recorded_date.next_month,
          occurrence_count: recorded_count
        )
        [ Date.new(2026, 3, 31), Date.new(2026, 4, 30), Date.new(2026, 5, 31) ].each do |date|
          account.entries.create!(
            name: recurring.name, date: date, amount: 100, currency: "USD", entryable: Transaction.new
          )
        end

        2.times { @identifier.identify_recurring_patterns }

        recurring.reload
        assert_equal recorded_count, recurring.occurrence_count
        assert_equal shifted_watermark, recurring.last_occurrence_date
        assert_equal 31, recurring.expected_day_of_month

        travel_to Date.new(2026, 6, 30)
        account.entries.create!(
          name: recurring.name, date: Date.current, amount: 100, currency: "USD", entryable: Transaction.new
        )
        2.times { @identifier.identify_recurring_patterns }

        assert_equal 6, recurring.reload.occurrence_count
        assert_equal Date.new(2026, 6, 30), recurring.last_occurrence_date
      end
    end
  end

  test "a shift from month end to day one moves the watermark with its installment" do
    travel_to Date.new(2026, 6, 1) do
      account = accounts(:depository)
      recurring = @family.recurring_transactions.create!(
        account: account, name: "Shift to day one", amount: 100, currency: "USD",
        manual: false, status: "active", bill_type: "installment",
        expected_day_of_month: 31, anchor_date: Date.new(2026, 1, 31),
        end_mode: "after_count", end_after_count: 6,
        last_occurrence_date: Date.new(2026, 5, 31),
        next_expected_date: Date.new(2026, 6, 30), occurrence_count: 5
      )
      [ 3, 4, 5 ].each do |month|
        account.entries.create!(
          name: recurring.name, date: Date.new(2026, month, 1), amount: 100,
          currency: "USD", entryable: Transaction.new
        )
      end

      2.times { @identifier.identify_recurring_patterns }

      assert_equal 5, recurring.reload.occurrence_count
      assert_equal Date.new(2026, 5, 1), recurring.last_occurrence_date
      assert_equal Date.new(2026, 6, 1), recurring.next_expected_date

      account.entries.create!(
        name: recurring.name, date: Date.new(2026, 6, 1), amount: 100,
        currency: "USD", entryable: Transaction.new
      )
      2.times { @identifier.identify_recurring_patterns }

      assert_equal 6, recurring.reload.occurrence_count
      assert_equal Date.new(2026, 6, 1), recurring.last_occurrence_date
    end
  end

  test "a manual finite plan keeps its watermark when the latest entry stops matching" do
    travel_to Date.new(2026, 7, 16) do
      account = accounts(:depository)
      final_date = Date.new(2026, 6, 15)
      recurring = @family.recurring_transactions.create!(
        account: account, name: "Temporarily unmatched payment", amount: 100, currency: "USD",
        manual: true, status: "active", bill_type: "installment",
        expected_day_of_month: 15, anchor_date: Date.new(2026, 1, 15),
        end_mode: "after_count", end_after_count: 6,
        last_occurrence_date: final_date, next_expected_date: final_date, occurrence_count: 6
      )
      entries = (1..6).map do |month|
        account.entries.create!(
          name: recurring.name, date: Date.new(2026, month, 15), amount: 100,
          currency: "USD", entryable: Transaction.new
        )
      end
      entries.last.update!(name: "Unmatched payment")

      @identifier.identify_recurring_patterns

      assert_equal final_date, recurring.reload.last_occurrence_date
      assert_equal final_date, recurring.next_expected_date
      assert_equal 6, recurring.occurrence_count

      entries.last.update!(name: recurring.name)
      2.times { @identifier.identify_recurring_patterns }

      assert_equal 6, recurring.reload.occurrence_count
      assert_equal final_date, recurring.last_occurrence_date
    end
  end

  test "a rebuilt shifted schedule excludes entries retained only by the first proposed day" do
    travel_to Date.new(2026, 7, 18) do
      account = accounts(:depository)
      recurring = @family.recurring_transactions.create!(
        account: account, name: "Rebuilt finite cadence", amount: 100, currency: "USD",
        manual: false, status: "active", bill_type: "installment",
        expected_day_of_month: 15, anchor_date: Date.new(2026, 4, 15),
        end_mode: "after_count", end_after_count: 3,
        last_occurrence_date: Date.new(2026, 4, 15),
        next_expected_date: Date.new(2026, 5, 15), occurrence_count: 1
      )
      [
        [ Date.new(2026, 4, 19), 105 ],
        [ Date.new(2026, 5, 15), 100 ],
        [ Date.new(2026, 6, 15), 100 ],
        [ Date.new(2026, 7, 17), 100 ],
        [ Date.new(2026, 7, 18), 100 ]
      ].each do |date, amount|
        account.entries.create!(
          name: recurring.name, date: date, amount: amount, currency: "USD", entryable: Transaction.new
        )
      end

      2.times { @identifier.identify_recurring_patterns }

      recurring.reload
      assert_equal 3, recurring.occurrence_count
      assert_equal Date.new(2026, 6, 15), recurring.last_occurrence_date
      assert_equal 15, recurring.expected_day_of_month
      assert_equal 100, recurring.expected_amount_min
      assert_equal 100, recurring.expected_amount_max
      assert_equal 100, recurring.expected_amount_avg
    end
  end

  test "a rebuilt shifted schedule with no matching entries leaves recorded history unchanged" do
    travel_to Date.new(2026, 7, 18) do
      account = accounts(:depository)
      recurring = @family.recurring_transactions.create!(
        account: account, name: "Empty rebuilt cadence", amount: 100, currency: "USD",
        manual: false, status: "active", bill_type: "installment",
        expected_day_of_month: 15, anchor_date: Date.new(2026, 4, 15),
        end_mode: "on_date", end_on: Date.new(2026, 6, 18),
        last_occurrence_date: Date.new(2026, 5, 15),
        next_expected_date: Date.new(2026, 6, 15), occurrence_count: 2
      )
      [ Date.new(2026, 6, 19), Date.new(2026, 7, 17), Date.new(2026, 7, 17) ].each do |date|
        account.entries.create!(
          name: recurring.name, date: date, amount: 100, currency: "USD", entryable: Transaction.new
        )
      end

      @identifier.identify_recurring_patterns

      recurring.reload
      assert_equal 2, recurring.occurrence_count
      assert_equal Date.new(2026, 5, 15), recurring.last_occurrence_date
      assert_equal Date.new(2026, 6, 15), recurring.next_expected_date
      assert_equal 15, recurring.expected_day_of_month
    end
  end

  # A weekly cadence lands on a weekday, not near one day of the month, so the
  # variance refresh must keep every weekly payment instead of only the ones
  # that happen to sit within two days of expected_day_of_month.
  test "updates manual weekly variance from every payment on the series' weekday" do
    travel_to Date.new(2026, 6, 20) do
      account = @family.accounts.first
      name = "Weekly Lawn Service"
      fridays = [ Date.new(2026, 5, 29), Date.new(2026, 6, 5), Date.new(2026, 6, 12), Date.new(2026, 6, 19) ]

      recurring = @family.recurring_transactions.create!(
        account: account,
        name: name,
        amount: 40,
        currency: "USD",
        expected_day_of_month: fridays.first.day,
        anchor_date: fridays.first,
        last_occurrence_date: fridays.first,
        next_expected_date: fridays.second,
        occurrence_count: 0,
        status: "active",
        manual: true
      )
      RecurringTransaction::FrequencyPreset.apply(recurring, preset: "weekly", weekday: 5)
      recurring.save!

      fridays.each do |date|
        account.entries.create!(
          date: date,
          amount: 40,
          currency: "USD",
          name: name,
          entryable: Transaction.create!(category: categories(:food_and_drink))
        )
      end

      assert_no_difference -> { @family.recurring_transactions.count } do
        @identifier.identify_recurring_patterns
      end

      recurring.reload
      assert_equal 4, recurring.occurrence_count,
        "every Friday payment counts, including the ones across the month boundary"
      assert_equal fridays.last, recurring.last_occurrence_date
    end
  end

  # The next-due bookkeeping and the regenerated occurrences must agree: when
  # detection observes a day shift, next_expected_date has to follow the new
  # day immediately, not one detection run later.
  test "a detected day shift moves next_expected_date onto the new day" do
    travel_to Date.new(2026, 6, 20) do
      account = @family.accounts.first
      name = "Shifted Gym Membership"
      recurring = @family.recurring_transactions.create!(
        account: account,
        name: name,
        amount: 55,
        currency: "USD",
        expected_day_of_month: 5,
        last_occurrence_date: Date.new(2026, 5, 5),
        next_expected_date: Date.new(2026, 7, 5),
        occurrence_count: 3,
        status: "active",
        manual: false
      )

      [ Date.new(2026, 4, 12), Date.new(2026, 5, 12), Date.new(2026, 6, 12) ].each do |date|
        account.entries.create!(
          date: date,
          amount: 55,
          currency: "USD",
          name: name,
          entryable: Transaction.create!(category: categories(:food_and_drink))
        )
      end

      @identifier.identify_recurring_patterns

      recurring.reload
      assert_equal 12, recurring.expected_day_of_month
      assert_equal 12, recurring.next_expected_date.day,
        "the persisted next due date must use the newly detected day"
    end
  end

  test "circular_distance calculates correct distance for days near month boundary" do
    # Test wrapping: day 31 to day 1 should be distance 1 (31 -> 1 is one day forward)
    distance = @identifier.send(:circular_distance, 31, 1)
    assert_equal 1, distance

    # Test wrapping: day 1 to day 31 should also be distance 1 (wraps backward)
    distance = @identifier.send(:circular_distance, 1, 31)
    assert_equal 1, distance

    # Test wrapping: day 30 to day 2 should be distance 3 (30->31->1->2 = 3 steps)
    distance = @identifier.send(:circular_distance, 30, 2)
    assert_equal 3, distance

    # Test non-wrapping: day 15 to day 10 should be distance 5
    distance = @identifier.send(:circular_distance, 15, 10)
    assert_equal 5, distance

    # Test same day: distance should be 0
    distance = @identifier.send(:circular_distance, 15, 15)
    assert_equal 0, distance
  end

  test "days_cluster_together returns true for days wrapping month boundary" do
    # Days 29, 30, 31, 1, 2 should cluster (circular distance)
    days = [ 29, 30, 31, 1, 2 ]
    assert @identifier.send(:days_cluster_together?, days), "Should cluster with circular distance"
  end

  test "days_cluster_together returns true for consecutive mid-month days" do
    days = [ 10, 11, 12, 13 ]
    assert @identifier.send(:days_cluster_together?, days)
  end

  test "days_cluster_together returns false for widely spread days" do
    days = [ 1, 15, 30 ]
    assert_not @identifier.send(:days_cluster_together?, days)
  end

  test "scattered days are not a recurring pattern, whatever their average" do
    # Charges on the 3rd, 10th and 16th averaged out under the old std-dev
    # gate; per-occurrence consistency rejects them.
    account = @family.accounts.first
    [ [ 0, 3 ], [ 1, 10 ], [ 2, 16 ] ].each do |months_ago, day|
      transaction = Transaction.create!(category: categories(:food_and_drink))
      account.entries.create!(
        date: months_ago.months.ago.beginning_of_month + (day - 1).days,
        amount: 30, currency: "USD", name: "SCATTERED CHARGES",
        entryable: transaction
      )
    end

    assert_no_difference -> { @family.recurring_transactions.count } do
      @identifier.identify_recurring_patterns
    end
  end

  test "short-month clamping still reads as the same day" do
    account = @family.accounts.first
    # A day-30 bill: Feb lands on the 28th, two away on the circle -- in.
    [ Date.new(2026, 1, 30), Date.new(2026, 2, 28), Date.new(2026, 3, 30) ].each do |date|
      transaction = Transaction.create!(category: categories(:food_and_drink))
      account.entries.create!(
        date: date, amount: 55, currency: "USD", name: "MONTH END BILL",
        entryable: transaction
      )
    end

    travel_to Date.new(2026, 4, 10) do
      assert_difference -> { @family.recurring_transactions.count }, 1 do
        @identifier.identify_recurring_patterns
      end
    end
  end

  test "a price change within tolerance stays one series" do
    account = @family.accounts.first
    recurring = @family.recurring_transactions.create!(
      account: account,
      name: "Fiber Internet",
      amount: 79.99,
      currency: "USD",
      expected_day_of_month: 5,
      last_occurrence_date: 4.months.ago.to_date,
      next_expected_date: 1.month.from_now.to_date,
      occurrence_count: 3,
      status: "active"
    )

    # Price crept to 81.99 (2.5%): same obligation, must not fork a new row.
    create_name_pattern_entries(account: account, name: "Fiber Internet", amount: 81.99, day: 5)

    assert_no_difference -> { @family.recurring_transactions.count } do
      @identifier.identify_recurring_patterns
    end

    recurring.reload
    assert_equal 79.99, recurring.amount, "amount updates are the price-change detector's call, not detection's"
    assert_equal 81.99, recurring.expected_amount_min
    assert_equal 81.99, recurring.expected_amount_max
  end

  test "new detections land as suggested and stamp dedup_scope when the identity is taken" do
    account = @family.accounts.first
    @family.recurring_transactions.create!(
      account: account,
      name: "STREAMCO",
      amount: 5.99,
      currency: "USD",
      expected_day_of_month: 8,
      last_occurrence_date: 4.months.ago.to_date,
      next_expected_date: 1.month.from_now.to_date,
      occurrence_count: 3,
      status: "active"
    )

    # A second, genuinely different tier: far outside tolerance of 5.99.
    create_name_pattern_entries(account: account, name: "STREAMCO", amount: 24.99, day: 21)

    assert_difference -> { @family.recurring_transactions.count }, 1 do
      @identifier.identify_recurring_patterns
    end

    created = @family.recurring_transactions.order(:created_at).last
    assert_equal "suggested", created.status
    assert_equal "24.99", created.dedup_scope
    assert_not created.manual?
  end

  test "detection never recreates a manual bill or a dismissed one" do
    account = @family.accounts.first

    manual = @family.recurring_transactions.create!(
      account: account,
      name: "Declared Rent",
      amount: 2150,
      currency: "USD",
      expected_day_of_month: 5,
      last_occurrence_date: 2.months.ago.to_date,
      next_expected_date: 1.month.from_now.to_date,
      occurrence_count: 1,
      status: "active",
      manual: true
    )
    create_name_pattern_entries(account: account, name: "Declared Rent", amount: 2150, day: 5)

    dismissed = @family.recurring_transactions.create!(
      account: account,
      name: "Not A Bill",
      amount: 12.50,
      currency: "USD",
      expected_day_of_month: 5,
      last_occurrence_date: 2.months.ago.to_date,
      next_expected_date: 1.month.from_now.to_date,
      occurrence_count: 3,
      status: "ended"
    )
    create_name_pattern_entries(account: account, name: "Not A Bill", amount: 12.50, day: 5)

    assert_no_difference -> { @family.recurring_transactions.count } do
      @identifier.identify_recurring_patterns
    end

    assert_equal "ended", dismissed.reload.status
    assert manual.reload.manual?
  end

  # The category is classified once when detection creates a series. Entries
  # categorised after that must still reach a bill that has none, without
  # overriding one that is already set.
  test "a detected series with no category takes its entries' category on a later run" do
    account = @family.accounts.first
    blank = create_detected_series(account: account, name: "Pet Cover", amount: 54.73, day: 5)
    create_name_pattern_entries(account: account, name: "Pet Cover", amount: 54.73, day: 5)

    assert_nil blank.category_id
    @identifier.identify_recurring_patterns

    assert_equal categories(:food_and_drink), blank.reload.category
  end

  test "a detected series keeps the category it already has" do
    account = @family.accounts.first
    chosen = create_detected_series(account: account, name: "Pet Cover", amount: 54.73, day: 5, category: categories(:one))
    create_name_pattern_entries(account: account, name: "Pet Cover", amount: 54.73, day: 5)

    @identifier.identify_recurring_patterns

    assert_equal 3, chosen.reload.occurrence_count, "detection must have claimed the series"
    assert_equal categories(:one), chosen.category
  end

  # The minority category sits at the newest entry of one series and the
  # oldest of the other, so taking either end instead of the most common
  # category fails one of them.
  test "mixed entry categories fill a blank detected series with the most common one" do
    account = @family.accounts.first
    newest_minority = create_detected_series(account: account, name: "Pet Cover", amount: 54.73, day: 5)
    oldest_minority = create_detected_series(account: account, name: "Pet Cover Plus", amount: 54.73, day: 5)
    create_name_pattern_entries(
      account: account, name: "Pet Cover", amount: 54.73, day: 5,
      entry_categories: [ categories(:food_and_drink), categories(:one), categories(:one) ]
    )
    create_name_pattern_entries(
      account: account, name: "Pet Cover Plus", amount: 54.73, day: 5,
      entry_categories: [ categories(:one), categories(:one), categories(:food_and_drink) ]
    )

    @identifier.identify_recurring_patterns

    assert_equal categories(:one), newest_minority.reload.category
    assert_equal categories(:one), oldest_minority.reload.category
  end

  # Manual rows are skipped by the claim loop and refreshed by the manual
  # variance pass instead, so the fill has to happen there too.
  test "a manual series with no category takes its matched entries' category" do
    account = @family.accounts.first
    blank = create_detected_series(account: account, name: "Declared Cover", amount: 54.73, day: 5, manual: true)
    create_name_pattern_entries(account: account, name: "Declared Cover", amount: 54.73, day: 5)

    @identifier.identify_recurring_patterns

    assert_equal categories(:food_and_drink), blank.reload.category
  end

  # The minority category sits at the newest entry of one series and the
  # oldest of the other, so taking either end instead of the most common
  # category fails one of them.
  test "mixed entry categories fill a blank manual series with the most common one" do
    account = @family.accounts.first
    newest_minority = create_detected_series(account: account, name: "Declared Cover", amount: 54.73, day: 5, manual: true)
    oldest_minority = create_detected_series(account: account, name: "Declared Cover Plus", amount: 54.73, day: 5, manual: true)
    create_name_pattern_entries(
      account: account, name: "Declared Cover", amount: 54.73, day: 5,
      entry_categories: [ categories(:food_and_drink), categories(:one), categories(:one) ]
    )
    create_name_pattern_entries(
      account: account, name: "Declared Cover Plus", amount: 54.73, day: 5,
      entry_categories: [ categories(:one), categories(:one), categories(:food_and_drink) ]
    )

    @identifier.identify_recurring_patterns

    assert_equal categories(:one), newest_minority.reload.category
    assert_equal categories(:one), oldest_minority.reload.category
  end

  test "a detected series restricted to its reference is not refreshed from name groups" do
    account = @family.accounts.first
    detected = create_detected_series(account: account, name: "Pet Cover", amount: 54.73, day: 5)
    detected.update!(bank_reference: "PET 123", reference_only: true)
    create_name_pattern_entries(account: account, name: "Pet Cover", amount: 54.73, day: 5)

    @identifier.identify_recurring_patterns

    assert_not_equal 3, detected.reload.occurrence_count, "the reference-only series must not be refreshed by name"
  end

  # No categorised entry means no category to take: the series stays blank and
  # the run still completes (an empty tally gives max_by nothing, not an error).
  test "uncategorised entries leave a blank series blank" do
    account = @family.accounts.first
    detected = create_detected_series(account: account, name: "Pet Cover", amount: 54.73, day: 5)
    manual = create_detected_series(account: account, name: "Declared Cover", amount: 54.73, day: 5, manual: true)
    create_name_pattern_entries(account: account, name: "Pet Cover", amount: 54.73, day: 5, entry_categories: [ nil ] * 3)
    create_name_pattern_entries(account: account, name: "Declared Cover", amount: 54.73, day: 5, entry_categories: [ nil ] * 3)

    @identifier.identify_recurring_patterns

    assert_equal 3, detected.reload.occurrence_count, "detection must have claimed the series"
    assert_equal 3, manual.reload.occurrence_count, "the manual pass must have matched the entries"
    assert_nil detected.category_id
    assert_nil manual.category_id
  end

  test "a manual series keeps the category it already has" do
    account = @family.accounts.first
    chosen = create_detected_series(account: account, name: "Declared Cover", amount: 54.73, day: 5, manual: true, category: categories(:one))
    create_name_pattern_entries(account: account, name: "Declared Cover", amount: 54.73, day: 5)

    @identifier.identify_recurring_patterns

    assert_equal 3, chosen.reload.occurrence_count, "the manual pass must have matched the entries"
    assert_equal categories(:one), chosen.category
  end

  # The identifier loads every series up front and writes much later. A
  # category the user saves in between must survive: the blank check is made
  # against the row at write time, not against the copy loaded at the start.
  test "a category chosen while detection runs is not overwritten" do
    account = @family.accounts.first
    detected = create_detected_series(account: account, name: "Pet Cover", amount: 54.73, day: 5)
    create_name_pattern_entries(account: account, name: "Pet Cover", amount: 54.73, day: 5)
    save_category_after_load(:preload_series_to_refresh, detected, categories(:one))

    @identifier.identify_recurring_patterns

    assert_equal 3, detected.reload.occurrence_count, "detection must have claimed the series"
    assert_equal categories(:one), detected.category
  end

  test "a category chosen while the manual pass runs is not overwritten" do
    account = @family.accounts.first
    manual = create_detected_series(account: account, name: "Declared Cover", amount: 54.73, day: 5, manual: true)
    create_name_pattern_entries(account: account, name: "Declared Cover", amount: 54.73, day: 5)
    save_category_after_load(:matching_entries_by_manual_recurring_id, manual, categories(:one))

    @identifier.identify_recurring_patterns

    assert_equal 3, manual.reload.occurrence_count, "the manual pass must have matched the entries"
    assert_equal categories(:one), manual.category
  end

  # A transaction's category_id carries no ownership check (the API passes it
  # through), and the fill writes with update_all, which skips the series'
  # category_belongs_to_family validation. Another family's category must not
  # reach a series through either pass.
  test "another family's category on the entries is not written to a blank series" do
    account = @family.accounts.first
    foreign = families(:empty).categories.create!(name: "Not Ours")
    detected = create_detected_series(account: account, name: "Pet Cover", amount: 54.73, day: 5)
    manual = create_detected_series(account: account, name: "Declared Cover", amount: 54.73, day: 5, manual: true)
    create_name_pattern_entries(account: account, name: "Pet Cover", amount: 54.73, day: 5, entry_categories: [ foreign ] * 3)
    create_name_pattern_entries(account: account, name: "Declared Cover", amount: 54.73, day: 5, entry_categories: [ foreign ] * 3)

    @identifier.identify_recurring_patterns

    assert_equal 3, detected.reload.occurrence_count, "detection must have claimed the series"
    assert_equal 3, manual.reload.occurrence_count, "the manual pass must have matched the entries"
    assert_nil detected.category_id
    assert_nil manual.category_id
  end

  test "a manual income series is never given a category" do
    account = @family.accounts.first
    paycheck = create_detected_series(account: account, name: "Acme Payroll", amount: -1840, day: 5, manual: true, bill_type: "income")
    create_name_pattern_entries(account: account, name: "Acme Payroll", amount: -1840, day: 5)

    @identifier.identify_recurring_patterns

    assert_equal 3, paycheck.reload.occurrence_count, "the manual pass must have matched the entries"
    assert_nil paycheck.category_id
  end

  private
    # Simulates a bill edit landing between the identifier's load of the
    # series and its write: once the named step (which runs after the load)
    # is reached, the row gets a category behind the loaded copy's back.
    def save_category_after_load(step, recurring, category)
      identifier = @identifier
      original = identifier.method(step)
      identifier.define_singleton_method(step) do |*args, **kwargs|
        RecurringTransaction.where(id: recurring.id).update_all(category_id: category.id)
        original.call(*args, **kwargs)
      end
    end

    def create_name_pattern_entries(account:, name:, amount:, day:, entry_categories: [ categories(:food_and_drink) ] * 3)
      [ 0, 1, 2 ].each do |months_ago|
        transaction = Transaction.create!(
          category: entry_categories[months_ago]
        )
        account.entries.create!(
          date: months_ago.months.ago.beginning_of_month + (day - 1).days,
          amount: amount,
          currency: "USD",
          name: name,
          entryable: transaction
        )
      end
    end

    def create_detected_series(account:, name:, amount:, day:, manual: false, category: nil, bill_type: "bill")
      @family.recurring_transactions.create!(
        account: account,
        name: name,
        amount: amount,
        currency: "USD",
        expected_day_of_month: day,
        last_occurrence_date: 2.months.ago.to_date,
        next_expected_date: 1.month.from_now.to_date,
        occurrence_count: 1,
        status: "active",
        bill_type: bill_type,
        category: category,
        manual: manual
      )
    end

    def capture_sql_queries
      queries = []
      callback = lambda do |_name, _started, _finished, _unique_id, payload|
        next if payload[:name].in?([ "SCHEMA", "TRANSACTION" ])

        queries << payload[:sql].squish
      end

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        yield
      end

      queries
    end

    # `manual` is set at creation and no edit flips it, so a detected bill whose
    # due day the user corrected by hand was reverted by the next sync, which
    # also regenerated its future occurrences on the rejected day.
    test "detection leaves a hand-pinned schedule alone" do
      series = detected_monthly_series

      RecurringTransaction::FrequencyPreset.apply(series, preset: "monthly", day_of_month: 20)
      series.pin_schedule
      series.save!

      RecurringTransaction::Identifier.new(Family.find(@family.id)).identify_recurring_patterns
      series = RecurringTransaction.find(series.id)

      assert_equal 20, series.recurrence_rules.first.day_of_month,
        "the day the user set survives the next sync"
      assert_equal 20, series.expected_day_of_month,
        "and the series reports the day the user set, not the observed one"
    end

    # Negative control: without the pin, detection still corrects the due day to
    # the day the charges actually land on. Without this the guard above could
    # pass by simply switching the feature off.
    test "detection still tracks the observed day when nothing is pinned" do
      series = detected_monthly_series
      observed_day = series.expected_day_of_month

      RecurringTransaction::FrequencyPreset.apply(series, preset: "monthly", day_of_month: 20)
      series.save!
      assert_equal 20, RecurringTransaction.find(series.id).expected_day_of_month

      RecurringTransaction::Identifier.new(Family.find(@family.id)).identify_recurring_patterns
      series = RecurringTransaction.find(series.id)

      assert_not series.schedule_pinned?
      assert_equal observed_day, series.expected_day_of_month,
        "an unpinned series is still corrected to the day its charges land on"
    end

  private
    # Three same-day charges inside the detection window: the smallest thing
    # the Identifier will turn into a monthly series.
    def detected_monthly_series
      account = @family.accounts.first
      anchor = Date.current.beginning_of_month + 8

      3.times do |i|
        account.entries.create!(
          date: anchor - i.months,
          amount: 45.00, currency: "USD", name: "City Water",
          entryable: Transaction.create!(category: categories(:food_and_drink))
        )
      end

      RecurringTransaction::Identifier.new(@family).identify_recurring_patterns
      @family.recurring_transactions.find_by(name: "City Water").tap do |series|
        raise "fixture did not produce a detected series" if series.nil?
        raise "fixture produced a manual series" if series.manual?
      end
    end
end
