require "test_helper"
require Rails.root.join("test/support/recurring_benchmark").to_s

# How well detection tells bills from other payments. baseline.yaml holds the scores of the
# current code, so a change to detection shows what it gains and what it costs:
#
#   RECURRING_BENCHMARK=report bin/rails test test/models/recurring_transaction/detection_benchmark_test.rb
#   RECURRING_BENCHMARK=update bin/rails test test/models/recurring_transaction/detection_benchmark_test.rb
#
# `report` prints a table for the practice histories, the ones to look at while changing
# detection. The baseline uses different histories, so rules fitted to the practice ones don't
# look better than they are.
class RecurringTransaction::DetectionBenchmarkTest < ActiveSupport::TestCase
  BASELINE = RecurringBenchmark::FILES.join("baseline.yaml")
  BASELINE_NOTE = "# Written by RECURRING_BENCHMARK=update, see detection_benchmark_test.rb.\n"

  setup { @recipes = RecurringBenchmark.recipes }

  test "detection scores as recorded in the baseline" do
    if ENV["RECURRING_BENCHMARK"] == "report"
      puts "\n#{report(scores("practice"))}"
      skip "Printed the report for the practice histories"
    end

    actual = scores("baseline").transform_values { |score| score.to_h.stringify_keys }
    BASELINE.write(BASELINE_NOTE + actual.to_yaml) if ENV["RECURRING_BENCHMARK"] == "update"
    expected = YAML.safe_load_file(BASELINE)

    changed = (expected.keys | actual.keys).reject { |name| expected[name] == actual[name] }
    assert_empty changed, <<~MESSAGE
      Detection scores changed:
      #{changed.map { |name| "  #{name}: #{expected[name]} -> #{actual[name]}" }.join("\n")}
      If that is intended, record them with RECURRING_BENCHMARK=update and explain the change in the PR.
    MESSAGE
  end

  test "a case always gives the same histories, whatever other cases there are" do
    only_rent = @recipes.merge("cases" => @recipes["cases"].slice("rent"))
    rent = histories("baseline", only_rent)

    assert_equal rent, histories("baseline").select { |history| history.case_name == "rent" }
    assert_not_equal rent, histories("practice", only_rent)
  end

  test "after a price increase only the new price is right" do
    increase = histories("baseline").select { |history| history.case_name == "subscription_price_increase" }
    varying = histories("baseline").select { |history| history.case_name == "electricity_varying" }

    increase.each { |history| assert_equal [ history.payments.last.amount ], history.expected.first.prices }
    varying.each { |history| assert_equal history.payments.map(&:amount), history.expected.first.prices }
  end

  test "every expected bill has enough payments, and nothing is paid in the future" do
    histories("baseline").each do |history|
      label = "#{history.case_name} #{history.number}"

      assert history.payments.all? { |payment| payment.date <= @recipes["as_of"] && payment.amount.positive? }, label
      assert history.expected.all? { |series| series.amounts.size >= 2 }, label
    end
  end

  private
    def histories(set, recipes = @recipes)
      RecurringBenchmark::Generator.new(recipes, set: set).histories
    end

    def scores(set)
      travel_to(@recipes["as_of"].noon) { RecurringBenchmark.new(families(:empty), histories(set)).run }
    end

    def report(scores)
      row = "%-34s %9s %8s %7s %7s %7s"
      [ format(row, "case", "histories", "correct", "found", "missed", "wrong"),
        *scores.map { |name, score| format(row, name, *score.to_h.values) } ].join("\n")
    end
end
