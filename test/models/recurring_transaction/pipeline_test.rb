require "test_helper"

class RecurringTransaction::PipelineTest < ActiveSupport::TestCase
  include FamilyLockTestHelper
  Pipeline = RecurringTransaction::Pipeline

  def setup
    @family = families(:dylan_family)
    @account = accounts(:depository)
    @family.recurring_transactions.destroy_all
  end

  test "run! detects, materializes and matches in one pass" do
    travel_to Date.new(2026, 8, 10) do
      # Three consistent monthly charges: enough for the identifier.
      3.times do |i|
        create_entry(amount: 42.50, date: Date.new(2026, 8, 9) - i.months, name: "CITY POWER")
      end

      patterns_count = Pipeline.new(@family).run!

      assert_operator patterns_count, :>=, 1

      series = @family.recurring_transactions.find_by(name: "CITY POWER")
      assert series.present?, "detection must create the series"
      assert series.suggested?, "unclaimed detections land as suggestions"
      # Suggested series are not active, so nothing materializes until the
      # user confirms -- the pipeline must not conjure occurrences for them.
      assert_equal 0, series.recurring_occurrences.count
    end
  end

  test "run! posts a due auto-post occurrence that nothing matched" do
    travel_to Date.new(2026, 8, 25) do
      series = declare_auto_post_rent

      assert_difference -> { @account.entries.where(name: "Rent").count }, 1 do
        Pipeline.new(@family).run!
      end
      assert series.recurring_occurrences.find_by!(due_on: Date.current).paid?
    end
  end

  test "run! posts nothing while the family has recurring transactions turned off" do
    travel_to Date.new(2026, 8, 25) do
      series = declare_auto_post_rent
      @family.update!(recurring_transactions_disabled: true)

      assert_no_difference -> { @account.entries.where(name: "Rent").count } do
        Pipeline.new(@family).run!
      end
      assert_not series.recurring_occurrences.find_by!(due_on: Date.current).paid?
    end
  end

  test "run! posts against the date matching ran on, even if the pass crosses midnight" do
    travel_to Time.utc(2026, 8, 25, 23, 59, 59) do
      declare_auto_post_rent
      RecurringTransaction::Matcher.any_instance.stubs(:run!).with { travel(5.seconds) || true }

      RecurringTransaction::AutoPoster.any_instance.expects(:post_due!)
        .with(has_entries(as_of: Date.new(2026, 8, 25))).returns(0)
      Pipeline.new(@family).run!
    end
  end

  test "run! links a transaction already entered instead of posting a second one" do
    travel_to Date.new(2026, 8, 25) do
      series = declare_auto_post_rent
      entered = create_entry(amount: 1200, date: Date.current, name: "Rent")

      assert_no_difference -> { @account.entries.count } do
        Pipeline.new(@family).run!
      end

      allocation = series.recurring_occurrences.find_by!(due_on: Date.current).allocations.sole
      assert_equal entered, allocation.entry
      assert allocation.from_auto_matched?
    end
  end

  test "run! survives the run after a one-off bill was posted" do
    due = Date.current
    series = @family.recurring_transactions.new(
      name: "Security Deposit", account: @account, amount: 900, currency: "USD", bill_type: "bill",
      expected_day_of_month: due.day, anchor_date: due, last_occurrence_date: due, next_expected_date: due,
      status: "active", manual: true, auto_post: true
    )
    RecurringTransaction::FrequencyPreset.apply(series, preset: "once", once_on: due)
    series.save!

    assert_difference -> { @account.entries.where(name: "Security Deposit").count }, 1 do
      2.times { RecurringTransaction::Pipeline.new(@family).run! }
    end

    series.reload
    assert_equal due, series.next_expected_date
    assert_equal 1, series.occurrence_count
    assert series.recurring_occurrences.sole.paid?
  end

  test "run! removes suggestions detected from charges later confirmed as transfer legs" do
    travel_to Date.new(2026, 8, 10) do
      savings = accounts(:connected)
      transfers = 3.times.map do |i|
        date = Date.new(2026, 8, 5) << i
        outflow = create_entry(amount: 500, date: date, name: "Move to savings")
        inflow = savings.entries.create!(date: date, amount: -500, currency: "USD",
                                         name: "Move from checking", entryable: Transaction.new)
        Transfer.create!(outflow_transaction: outflow.entryable, inflow_transaction: inflow.entryable, status: "pending")
      end

      Pipeline.new(@family).run!
      detected = @family.recurring_transactions.where(name: [ "Move to savings", "Move from checking" ])
      assert_equal 2, detected.suggested.count, "both legs are detected while they are ordinary transactions"

      transfers.each(&:confirm!)
      Pipeline.new(@family).run!

      assert_empty detected.reload
    end
  end

  test "run! keeps a suggestion detection refreshed from ordinary charges at a new amount" do
    travel_to Date.new(2026, 8, 10) do
      suggestion = @family.recurring_transactions.create!(
        account: @account, name: "Move to savings", amount: 500, currency: "USD",
        expected_day_of_month: 5, last_occurrence_date: Date.new(2026, 5, 5),
        next_expected_date: Date.new(2026, 6, 5), status: "suggested", occurrence_count: 3
      )
      savings = accounts(:connected)
      # Older 500 charges were later confirmed as transfer legs...
      3.times do |i|
        date = Date.new(2026, 5, 5) << i
        outflow = create_entry(amount: 500, date: date, name: "Move to savings")
        inflow = savings.entries.create!(date: date, amount: -500, currency: "USD",
                                         name: "Move from checking", entryable: Transaction.new)
        Transfer.create!(outflow_transaction: outflow.entryable, inflow_transaction: inflow.entryable, status: "pending").confirm!
      end
      # ...while the bill itself kept charging, now at 520.
      3.times { |i| create_entry(amount: 520, date: Date.new(2026, 8, 5) << i, name: "Move to savings") }

      Pipeline.new(@family).run!

      assert suggestion.reload.suggested?, "detection claimed it from ordinary charges this run"
    end
  end

  test "run! with backfill reconstructs history and is idempotent" do
    travel_to Date.new(2026, 8, 10) do
      series = create_series(name: "CITY WATER", amount: 80, day_offset: -1)
      3.times do |i|
        create_entry(amount: 80, date: Date.new(2026, 8, 9) - (i + 1).months, name: "CITY WATER")
      end

      # The upgraded-instance shape: series exist, occurrences never
      # materialized (creation auto-generates, so wipe them).
      RecurringOccurrence.where(recurring_transaction: series).delete_all
      assert @family.recurring_occurrences.none?

      Pipeline.new(@family).run!(backfill: true)

      historical = series.recurring_occurrences.where("due_on < ?", Date.new(2026, 8, 1))
      assert_operator historical.paid.count, :>=, 1,
        "the backfill reconstructs paid history from real entries"

      # Backfilling again reconstructs nothing twice.
      before_ids = series.recurring_occurrences.order(:id).pluck(:id)
      Pipeline.new(@family).run!(backfill: true)
      assert_equal before_ids, series.recurring_occurrences.order(:id).pluck(:id)
    end
  end

  test "run! without backfill never reconstructs history" do
    travel_to Date.new(2026, 8, 10) do
      series = create_series(name: "CITY GAS", amount: 55, day_offset: -1)
      create_entry(amount: 55, date: Date.new(2026, 6, 9), name: "CITY GAS")

      # Even in the upgraded-instance shape (zero occurrences), a plain run
      # must not backfill: background syncs keep their old cost profile.
      RecurringOccurrence.where(recurring_transaction: series).delete_all
      assert @family.recurring_occurrences.none?

      Pipeline.new(@family).run!

      assert_equal 0,
        series.recurring_occurrences.where("due_on < ?", Date.new(2026, 7, 1)).count,
        "only an explicit backfill request reconstructs history"
    end
  end

  # The config key this test depends on, asserted against the FILE rather than
  # the resolved connection.
  #
  # `database.yml` used to say `user:` where Rails' key is `username:`. The
  # PostgreSQL adapter passes unrecognised keys through to libpq, which does
  # understand `user`, so Rails connected fine and nothing looked wrong -- but
  # `configuration_hash` carried no `:username`, the test below
  # `.compact`-dropped the nil, and libpq fell back to the OS user. In the dev
  # container that is `root`, which produced "password authentication failed
  # for user root" on every local run, on every branch, for months.
  #
  # Asserting the resolved `configuration_hash` would NOT catch a regression:
  # CI sets `DATABASE_URL` (ci.yml), and Rails then derives the connection from
  # the URL rather than from this file, so `:username` is present whatever the
  # file says. Reading the file is the only check that holds in both places.
  #
  # Deliberately NOT guarded with `config[:username] || config[:user]` in the
  # test below: that would make it pass again if the key regressed, which is
  # the failure mode that hid this in the first place.
  test "database.yml uses the username key Rails documents, not user" do
    default_block = File.read(Rails.root.join("config/database.yml"))[/^default: &default\n(?:[ \t]+.*\n|\n)*/]

    assert_match(/^\s+username:/, default_block,
                 "database.yml must use `username:` -- with `user:` libpq silently " \
                 "falls back to the OS user, and DATABASE_URL hides it in CI")
    refute_match(/^\s+user:/, default_block,
                 "`user:` is not a Rails config key; use `username:`")
  end

  # The resolved view, which is what the lock test actually consumes. Skipped
  # when DATABASE_URL is set, because Rails then builds the config from the URL
  # and this asserts nothing about the file.
  test "the resolved connection config exposes a username" do
    skip "DATABASE_URL overrides database.yml" if ENV["DATABASE_URL"].present?

    config = ActiveRecord::Base.connection_pool.db_config.configuration_hash

    assert config.key?(:username), "the resolved config carries no :username"
    refute config.key?(:user), "`user:` leaked into the resolved config"
  end

  test "run_with_lock! refuses to stack on a held family lock" do
    result = with_family_lock_held_elsewhere(@family.id) { Pipeline.new(@family).run_with_lock! }

    assert_nil result, "a held lock reports nil rather than running"
  end

  test "run! preloads recurrence rules for occurrence generation instead of querying per series" do
    travel_to Date.new(2026, 8, 10) do
      series = 3.times.map { |i| create_series(name: "PRELOAD SERIES #{i}", amount: 10 + i, day_offset: i + 1) }
      RecurringOccurrence.where(recurring_transaction: series).delete_all

      # Isolate the occurrence-generation stage: the other stages have their
      # own query profiles and are covered by their own tests.
      RecurringTransaction::Identifier.any_instance.stubs(:identify_recurring_patterns).returns(0)
      RecurringTransaction::Matcher.any_instance.stubs(:repair_orphans!)
      RecurringTransaction::Matcher.any_instance.stubs(:run!)
      RecurringTransaction::PriceChangeDetector.any_instance.stubs(:detect!)

      statements = capture_sql { Pipeline.new(@family).run! }

      rule_loads = statements.grep(/FROM "recurrence_rules"/)
      assert_equal 1, rule_loads.size,
        "occurrence generation must load recurrence_rules in one batch, not once per series:\n#{rule_loads.join("
")}"

      series.each do |s|
        assert s.recurring_occurrences.exists?, "generation still materializes occurrences for #{s.name}"
      end
    end
  end

  private
    def declare_auto_post_rent
      series = @family.recurring_transactions.new(
        name: "Rent", amount: 1200, currency: "USD", account: @account, status: "active", manual: true,
        occurrence_count: 0, auto_post: true, expected_day_of_month: 25, anchor_date: Date.current,
        last_occurrence_date: Date.current, next_expected_date: Date.current
      )
      RecurringTransaction::FrequencyPreset.apply(series, preset: "monthly", day_of_month: 25)
      series.save!
      series
    end


    def capture_sql
      statements = []
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*args|
        payload = args.last
        statements << payload[:sql] unless payload[:name].to_s =~ /SCHEMA|TRANSACTION/
      end
      yield
      statements
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end

    def create_series(amount:, day_offset:, name: nil, merchant: nil)
      due = Date.current + day_offset

      @family.recurring_transactions.create!(
        name: name,
        merchant: merchant,
        account: @account,
        amount: amount,
        currency: "USD",
        expected_day_of_month: due.day,
        anchor_date: due,
        last_occurrence_date: due,
        next_expected_date: due,
        status: "active",
        manual: true
      )
    end

    def create_entry(amount:, date:, name:)
      @account.entries.create!(
        date: date,
        amount: amount,
        currency: "USD",
        name: name,
        entryable: Transaction.new
      )
    end
end
