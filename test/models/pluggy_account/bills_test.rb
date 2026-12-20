# frozen_string_literal: true

require "test_helper"

class PluggyAccount::BillsTest < ActiveSupport::TestCase
  def bill(id, due, closing = nil)
    { "id" => id, "dueDate" => "#{due}T00:00:00.000Z", "billClosingDate" => closing && "#{closing}T00:00:00.000Z" }
  end

  test "a bill's span runs from the previous closing to its own, with a few days' slack" do
    bills = PluggyAccount::Bills.new([
      bill("jul", "2026-07-10", "2026-07-03"),
      bill("jun", "2026-06-10", "2026-06-03"),
      bill("may", "2026-05-11")
    ])

    assert_equal({ "jul" => Date.new(2026, 5, 31)..Date.new(2026, 7, 6) }, bills.periods)
  end

  test "bills without closing dates, or with none read, give no spans" do
    assert_empty PluggyAccount::Bills.new([ bill("a", "2025-06-10"), bill("b", "2025-07-10") ]).periods
    assert_empty PluggyAccount::Bills.new(nil).periods
    assert_nil PluggyAccount::Bills.new(nil).latest
  end

  test "a snapshot from a date holds the bills whose span starts on or after it" do
    bills = PluggyAccount::Bills.new([ bill("jun", "2026-06-10", "2026-06-03"), bill("jul", "2026-07-10", "2026-07-03"), bill("aug", "2026-08-10", "2026-08-03") ])

    assert_equal %w[jul aug], bills.covered_since(Date.new(2026, 5, 31)).map { |b| b["id"] }
    assert_equal %w[aug], bills.covered_since(Date.new(2026, 6, 1)).map { |b| b["id"] }
  end

  test "the latest bill is the one due last" do
    bills = PluggyAccount::Bills.new([ bill("dec", "2026-12-10"), bill("nov", "2026-11-10"), { "dueDate" => "2027-01-10" } ])

    assert_equal "dec", bills.latest["id"]
  end
end
