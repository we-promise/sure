require "test_helper"

class GenerateRecurringOccurrencesJobTest < ActiveJob::TestCase
  setup do
    @family = families(:dylan_family)
  end

  test "without args enqueues one job per non-disabled family" do
    assert_enqueued_jobs Family.count, only: GenerateRecurringOccurrencesJob do
      GenerateRecurringOccurrencesJob.perform_now
    end
  end

  test "does nothing for an unknown family" do
    assert_nothing_raised do
      GenerateRecurringOccurrencesJob.perform_now(SecureRandom.uuid)
    end
  end

  test "generates occurrences for active recurring transactions" do
    series = recurring_transactions(:netflix_subscription)
    series.recurring_occurrences.delete_all

    travel_to Date.new(2026, 8, 13) do
      before = RecurringOccurrence.count
      GenerateRecurringOccurrencesJob.perform_now(@family.id)
      assert_operator RecurringOccurrence.count, :>, before, "expected at least one occurrence to be generated"
    end
  end

  test "posts the transaction of an auto-post series that fell due" do
    series = recurring_transactions(:netflix_subscription)
    series.recurring_occurrences.delete_all

    travel_to Date.new(2026, 8, 3) do
      series.update!(auto_post: true)
    end

    travel_to Date.new(2026, 8, 5) do
      assert_difference -> { series.account.entries.where(date: Date.new(2026, 8, 5), amount: 15.99).count }, 1 do
        GenerateRecurringOccurrencesJob.perform_now(@family.id)
      end
    end

    assert series.recurring_occurrences.find_by!(due_on: Date.new(2026, 8, 5)).paid?
  end

  test "links a payment already entered instead of posting a second one" do
    series = recurring_transactions(:netflix_subscription)
    series.recurring_occurrences.delete_all
    travel_to(Date.new(2026, 8, 3)) { series.update!(auto_post: true) }
    entered = series.account.entries.create!(
      date: Date.new(2026, 8, 5), amount: 15.99, currency: "USD", name: "Netflix",
      entryable: Transaction.new(merchant: series.merchant)
    )

    travel_to Date.new(2026, 8, 5) do
      assert_no_difference -> { series.account.entries.count } do
        GenerateRecurringOccurrencesJob.perform_now(@family.id)
      end
    end

    occurrence = series.recurring_occurrences.find_by!(due_on: Date.new(2026, 8, 5))
    assert_equal entered, occurrence.allocations.sole.entry
  end

  test "does not run matching when no auto-post occurrence is due" do
    series = recurring_transactions(:netflix_subscription)
    series.recurring_occurrences.delete_all
    travel_to(Date.new(2026, 8, 3)) { series.update!(auto_post: true) }

    RecurringTransaction::Matcher.any_instance.expects(:run!).never
    travel_to(Date.new(2026, 8, 4)) { GenerateRecurringOccurrencesJob.perform_now(@family.id) }
  end

  test "matches a payment dated the family's today when that is ahead of UTC" do
    @family.update!(timezone: "Asia/Tokyo")
    series = recurring_transactions(:netflix_subscription)
    series.recurring_occurrences.delete_all
    travel_to(Date.new(2026, 8, 3)) { series.update!(auto_post: true) }
    entered = series.account.entries.create!(
      date: Date.new(2026, 8, 5), amount: 15.99, currency: "USD", name: "Netflix",
      entryable: Transaction.new(merchant: series.merchant)
    )

    # 20:00 UTC on the 4th is the morning of the 5th in Tokyo.
    travel_to Time.utc(2026, 8, 4, 20) do
      assert_no_difference -> { series.account.entries.count } do
        GenerateRecurringOccurrencesJob.perform_now(@family.id)
      end
    end

    occurrence = series.recurring_occurrences.find_by!(due_on: Date.new(2026, 8, 5))
    assert_equal entered, occurrence.allocations.sole.entry
  end

  test "posts against the date matching ran on" do
    @family.update!(timezone: "Asia/Tokyo")
    series = recurring_transactions(:netflix_subscription)
    series.recurring_occurrences.delete_all
    travel_to(Date.new(2026, 8, 3)) { series.update!(auto_post: true) }

    RecurringTransaction::AutoPoster.any_instance.expects(:post_due!).with(has_entry(as_of: Date.new(2026, 8, 5))).returns(0)
    # 20:00 UTC on the 4th is already the 5th in Tokyo.
    travel_to(Time.utc(2026, 8, 4, 20)) { GenerateRecurringOccurrencesJob.perform_now(@family.id) }
  end

  test "does not issue one recurrence_rules query per active series (no N+1)" do
    # Ensure we have at least two active series so an N+1 would be observable.
    series1 = recurring_transactions(:netflix_subscription)
    series2 = @family.recurring_transactions.create!(
      account: series1.account,
      merchant: series1.merchant,
      amount: 9.99,
      currency: "USD",
      status: "active",
      expected_day_of_month: 10,
      last_occurrence_date: 1.month.ago.to_date,
      next_expected_date: 5.days.from_now.to_date,
      occurrence_count: 1
    )
    RecurringTransaction::FrequencyPreset.apply(series2, preset: "monthly", day_of_month: "10")
    series2.save!

    active_count = @family.recurring_transactions.active.count
    assert_operator active_count, :>=, 2, "need at least 2 active series to detect an N+1"

    queries = capture_sql_queries do
      travel_to Date.new(2026, 8, 13) do
        GenerateRecurringOccurrencesJob.perform_now(@family.id)
      end
    end

    recurrence_rule_queries = queries.select { |q| q.include?("recurrence_rules") }

    # With preloading there should be exactly one IN-query covering all series,
    # not one per-series = query for each of the active_count series.
    assert_operator recurrence_rule_queries.size, :<, active_count,
      "Expected recurrence_rules to be batch-loaded (got #{recurrence_rule_queries.size} queries for #{active_count} series)"
  end
end
