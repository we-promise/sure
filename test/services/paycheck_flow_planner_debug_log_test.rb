require "test_helper"

# AR-backed tests for the PaycheckFlowPlanner planning-failure debug logging —
# the seam-level DebugLogEntry wiring added on top of the pure solver. The
# solver math and the pure failure detector itself are covered by the
# pure-Ruby paycheck_flow_planner_test.rb / paycheck_flow_planner_graph_test.rb;
# this file only exercises the AR seam (for_family / plan_graph) that logs.
class PaycheckFlowPlannerDebugLogTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
  end

  test "capture_planning_failures logs a warn entry for a short plan" do
    report = {
      shortfalls: [
        { income_series_id: 7, gap_month: "70.00",
          message: "Required and fixed allocations exceed this income" }
      ],
      total_paychecks: 2
    }

    assert_difference -> { DebugLogEntry.where(category: "paycheck_planner").count }, 1 do
      PaycheckFlowPlanner.capture_planning_failures(
        family: @family, month: Date.new(2026, 11, 1), report: report, surface: "plan"
      )
    end

    entry = DebugLogEntry.where(category: "paycheck_planner").recent.first
    assert_equal "warn", entry.level
    assert_equal "PaycheckFlowPlanner", entry.source
    assert_equal @family.id, entry.family_id
    assert_includes entry.message, "2026-11"
    assert_includes entry.message, "short"
    assert_equal "2026-11", entry.metadata["month"]
    assert_equal "plan", entry.metadata["surface"]
    assert_equal 1, entry.metadata["failures"].size
    assert_equal "shortfall", entry.metadata["failures"].first["kind"]
    assert_equal 7, entry.metadata["failures"].first["income_series_id"]
  end

  test "capture_planning_failures logs an info entry when there is no income" do
    report = { total_paychecks: 0 }

    assert_difference -> { DebugLogEntry.where(category: "paycheck_planner").count }, 1 do
      PaycheckFlowPlanner.capture_planning_failures(
        family: @family, month: Date.new(2026, 11, 1), report: report, surface: "graph"
      )
    end

    entry = DebugLogEntry.where(category: "paycheck_planner").recent.first
    assert_equal "info", entry.level
    assert_equal "PaycheckFlowPlanner", entry.source
    assert_equal @family.id, entry.family_id
    assert_includes entry.message, "No declared income"
  end

  test "capture_planning_failures stays silent for a healthy plan" do
    report = { shortfalls: [], over_plans: [], total_paychecks: 2 }

    assert_no_difference -> { DebugLogEntry.where(category: "paycheck_planner").count } do
      PaycheckFlowPlanner.capture_planning_failures(
        family: @family, month: Date.new(2026, 11, 1), report: report, surface: "plan"
      )
    end
  end

  # End-to-end through the real seam: a family with no declared income has
  # nothing to plan for, so for_family must surface that as a debug-log entry.
  test "for_family logs through the seam when the family has no income to plan for" do
    @family.recurring_occurrences.destroy_all
    @family.recurring_transactions.destroy_all

    PaycheckFlowPlanner.for_family(family: @family, month: Date.new(2026, 11, 1), user: users(:family_admin))

    entry = DebugLogEntry.where(category: "paycheck_planner").recent.first
    assert_not_nil entry, "for_family should log a planning failure when there is no income"
    assert_equal "info", entry.level
    assert_equal "PaycheckFlowPlanner", entry.source
    assert_equal @family.id, entry.family_id
    assert_includes entry.message, "2026-11"
  end
end
