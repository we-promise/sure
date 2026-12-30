require "test_helper"

class MonthSummaryTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:dylan_family)
    @account = accounts(:depository)
    Entry.destroy_all
  end

  test "compares spending with the same number of days last month" do
    spend 100, on: "2026-03-05"
    spend 40, on: "2026-02-10"
    spend 500, on: "2026-02-20"

    summary = summary_on("2026-03-10")

    assert_equal 100, summary.spending.amount
    assert_equal 60, summary.spending_change.amount
  end

  test "compares a finished month with the whole of the one before" do
    spend 100, on: "2026-04-05"
    spend 30, on: "2026-03-31"

    assert_equal 70, summary_on("2026-04-30").spending_change.amount
  end

  test "saved is income less spending" do
    spend(-900, on: "2026-03-02")
    spend 100, on: "2026-03-03"

    summary = summary_on("2026-03-10")

    assert_equal 900, summary.income.amount
    assert_equal 800, summary.saved.amount
  end

  private
    def spend(amount, on:)
      create_transaction(account: @account, amount: amount, date: Date.parse(on))
    end

    def summary_on(date)
      MonthSummary.new(income_statement: @family.income_statement, balance_sheet: @family.balance_sheet, today: Date.parse(date))
    end
end
