# frozen_string_literal: true

require "test_helper"

RakeTaskTestHelper.load_task("simplefin:pending_restore", "simplefin_pending_cleanup")

# simplefin:pending_restore un-excludes SimpleFIN/Plaid pending entries that have
# no posted match. "Pending" -- for the excluded entry and for its would-be
# match -- is decided as Transaction#pending? decides it, for those two providers.
class SimplefinPendingRestoreTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    RakeTaskTestHelper.prepare("simplefin:pending_restore")

    @account = families(:empty).accounts.create!(name: "SF Checking", balance: 0, currency: "USD", accountable: Depository.new)
  end

  test "restores an excluded entry whose flag a boolean cast cannot parse" do
    entry = excluded_entry("simplefin" => { "pending" => "maybe" })

    restore

    assert_not entry.reload.excluded
  end

  test "restores an excluded entry flagged \"no\", which pending? calls pending" do
    entry = excluded_entry("plaid" => { "pending" => "no" })

    restore

    assert_not entry.reload.excluded
  end

  test "a companion flagged \"no\" is still pending, so it is not a posted match" do
    entry = excluded_entry("simplefin" => { "pending" => true })
    companion(entry, "plaid" => { "pending" => "no" })

    restore

    assert_not entry.reload.excluded
  end

  test "restoring forgets why the sync excluded the entry" do
    entry = excluded_entry("simplefin" => { "pending" => true })
    Entry.record_auto_exclusions([ [ entry.id, "simplefin" ] ], reason: "stale_pending", days: 8)

    restore

    assert_not entry.reload.excluded
    assert_empty entry.data_enrichments.sync_exclusion
    entry.update!(excluded: true)
    assert_nil entry.auto_exclusion, "a later manual exclusion is not credited to the sync"
  end

  test "keeps an excluded entry that has a posted match" do
    entry = excluded_entry("simplefin" => { "pending" => true })
    companion(entry, {})

    restore

    assert entry.reload.excluded
  end

  test "keeps an entry whose posted match arrives after the scan" do
    entry = excluded_entry("simplefin" => { "pending" => true })
    Entry.record_auto_exclusions([ [ entry.id, "simplefin" ] ], reason: "stale_pending", days: 8)
    post_match = -> { companion(entry, {}) }
    # The restore transaction opens after the scan; the sync posts the match just before it.
    Entry.define_singleton_method(:transaction) do |*args, **options, &block|
      singleton_class.remove_method(:transaction)
      post_match.call
      super(*args, **options, &block)
    end

    restore

    assert entry.reload.excluded
    assert_equal "stale_pending", entry.auto_exclusion.metadata["reason"]
  ensure
    Entry.singleton_class.remove_method(:transaction) if Entry.singleton_class.method_defined?(:transaction, false)
  end

  test "leaves entries flagged pending by other providers alone" do
    entry = excluded_entry("lunchflow" => { "pending" => true })

    restore

    assert entry.reload.excluded
  end

  # update_all bypasses the updated_at bump that Family#entries_cache_version
  # keys on, so without it cached totals keep serving the pre-restore sums
  # until the key rolls over (Date.current) the next day.
  test "a live restore moves the family's entries cache version" do
    @family = families(:empty)
    entry = excluded_entry("simplefin" => { "pending" => "maybe" })

    before = @family.reload.entries_cache_version
    travel 1.minute do
      restore
    end

    assert_not entry.reload.excluded
    assert_not_equal before, @family.reload.entries_cache_version
  end

  private

    def excluded_entry(extra)
      create_transaction(account: @account, amount: 25, date: 20.days.ago.to_date, excluded: true).tap do |entry|
        entry.entryable.update!(extra: extra)
      end
    end

    def companion(entry, extra)
      create_transaction(account: @account, amount: entry.amount, currency: entry.currency, date: entry.date + 2.days).tap do |companion_entry|
        companion_entry.entryable.update!(extra: extra)
      end
    end

    def restore
      previous = ENV["DRY_RUN"]
      ENV["DRY_RUN"] = "false"
      capture_io { Rake::Task["simplefin:pending_restore"].invoke }
    ensure
      ENV["DRY_RUN"] = previous
    end
end
