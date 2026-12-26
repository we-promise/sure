# frozen_string_literal: true

require "test_helper"

RakeTaskTestHelper.load_task("lunchflow:cleanup_stuck_pending", "cleanup_stuck_pending_lunchflow")

class CleanupStuckPendingLunchflowTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup { RakeTaskTestHelper.prepare("lunchflow:cleanup_stuck_pending") }

  test "deletes a pending duplicate but leaves a pending split alone" do
    duplicate = create_pending_with_posted_match("Cafe", 10)
    split = create_pending_with_posted_match("Restaurant", 100)
    split.split!([ { name: "A", amount: 60 }, { name: "B", amount: 40 } ])

    output, = capture_io { Rake::Task["lunchflow:cleanup_stuck_pending"].invoke }

    assert_includes output, "Deleted: 1 duplicate"
    assert_not Entry.exists?(duplicate.id)
    assert_equal 2, split.reload.child_entries.count
  end

  test "does not count an entry split while it runs as deleted" do
    entry = create_pending_with_posted_match("Cafe", 10)

    output, = capture_io do
      split_once_loaded(entry) { Rake::Task["lunchflow:cleanup_stuck_pending"].invoke }
    end

    assert_includes output, "Deleted: 0 duplicate"
    assert_includes output, "Skipped: 1 entries"
    assert_equal 2, entry.reload.child_entries.count
  end

  private
    def create_pending_with_posted_match(name, amount)
      create_transaction(name: name, amount: amount, source: "lunchflow", external_id: "lunchflow_#{name}")
      create_transaction(name: name, amount: amount, source: "lunchflow", external_id: "lunchflow_pending_#{name}").tap do |entry|
        entry.transaction.update!(extra: { "lunchflow" => { "pending" => true } })
      end
    end
end
