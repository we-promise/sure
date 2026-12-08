require "test_helper"

class SyncTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  test "does not run if not in a valid state" do
    syncable = accounts(:depository)
    sync = Sync.create!(syncable: syncable, status: :completed)

    syncable.expects(:perform_sync).never

    sync.perform

    assert_equal "completed", sync.status
  end

  test "runs successful sync" do
    syncable = accounts(:depository)
    sync = Sync.create!(syncable: syncable)

    syncable.expects(:perform_sync).with(sync).once

    assert_equal "pending", sync.status

    sync.perform

    assert sync.completed_at < Time.now
    assert_equal "completed", sync.status
  end

  test "runs the sync in the family's timezone instead of the app default" do
    account = accounts(:depository)
    account.family.update_column(:timezone, "Pacific/Auckland")
    sync = Sync.create!(syncable: account)

    observed_zone_name = nil
    account.define_singleton_method(:perform_sync) { |_sync| observed_zone_name = Time.zone.name }

    sync.perform

    assert_equal "Pacific/Auckland", observed_zone_name
  end

  test "Date.current inside perform reflects the family's local date, not UTC" do
    account = accounts(:depository)
    account.family.update_column(:timezone, "Pacific/Auckland")
    sync = Sync.create!(syncable: account)

    # 2026-01-14 23:00 UTC is already 2026-01-15 in Auckland (UTC+13 in
    # January, southern-hemisphere DST) -- the exact mismatch from the
    # review: a background job defaults to the app's zone (UTC), so a
    # scheduled entry dated the 15th would still read as "not arrived" there
    # even though it already has for the family.
    observed_date = nil
    account.define_singleton_method(:perform_sync) { |_sync| observed_date = Date.current }

    travel_to Time.utc(2026, 1, 14, 23, 0, 0) do
      sync.perform
    end

    assert_equal Date.new(2026, 1, 15), observed_date
  end

  test "falls back to the app's default timezone when the family's is missing" do
    account = accounts(:depository)
    account.family.update_column(:timezone, nil)
    sync = Sync.create!(syncable: account)

    observed_zone_name = nil
    account.define_singleton_method(:perform_sync) { |_sync| observed_zone_name = Time.zone.name }

    sync.perform

    assert_equal Time.zone.name, observed_zone_name
  end

  test "handles sync errors" do
    syncable = accounts(:depository)
    sync = Sync.create!(syncable: syncable)

    syncable.expects(:perform_sync).with(sync).raises(StandardError.new("test sync error"))

    assert_equal "pending", sync.status

    sync.perform

    assert sync.failed_at < Time.now
    assert_equal "failed", sync.status
    assert_equal "test sync error", sync.error
  end

  test "sync staled mid-run does not run post-sync when its job finishes" do
    syncable = accounts(:depository)
    sync = Sync.create!(syncable: syncable)

    # Simulate SyncCleanerJob marking the sync stale while the job is still running
    syncable.expects(:perform_sync).with { |s| Sync.find(s.id).mark_stale!; true }

    Account.any_instance.expects(:perform_post_sync).never
    Account.any_instance.expects(:broadcast_sync_complete).never

    sync.perform

    assert_equal "stale", sync.reload.status
  end

  test "sync staled mid-run does not raise when its job fails" do
    syncable = accounts(:depository)
    sync = Sync.create!(syncable: syncable)

    syncable.expects(:perform_sync).with { |s| Sync.find(s.id).mark_stale!; true }
      .raises(StandardError.new("provider blew up"))

    Account.any_instance.expects(:perform_post_sync).never
    Account.any_instance.expects(:broadcast_sync_complete).never

    assert_nothing_raised do
      sync.perform
    end

    assert_equal "stale", sync.reload.status
    assert_equal "provider blew up", sync.error
  end

  test "request_cancel! resolves a pending sync immediately" do
    sync = Sync.create!(syncable: accounts(:depository))

    assert sync.request_cancel!
    assert_equal "stale", sync.reload.status

    # The queued job later no-ops via the may_start? guard
    accounts(:depository).expects(:perform_sync).never
    sync.perform
    assert_equal "stale", sync.reload.status
  end

  test "cancelling a pending child finalizes its waiting parent" do
    family = families(:dylan_family)
    parent = Sync.create!(syncable: family, status: :syncing)
    child = Sync.create!(syncable: accounts(:depository), parent: parent, status: :pending)

    Family.any_instance.expects(:perform_post_sync).once
    Family.any_instance.expects(:broadcast_sync_complete).once

    assert child.request_cancel!

    # The child's queued job will no-op via may_start?, so nothing else ever
    # finalizes the parent — request_cancel! itself must cascade or the
    # parent hangs in syncing until the 24h sweep.
    assert_equal "stale", child.reload.status
    assert_equal "completed", parent.reload.status
  end

  test "request_cancel! returns false for terminal syncs" do
    sync = Sync.create!(syncable: accounts(:depository), status: :completed)

    assert_not sync.request_cancel!
    assert_equal "completed", sync.reload.status
  end

  test "cancel-requested syncs are not visible and do not swallow new sync requests" do
    account = accounts(:depository)
    Sync.where(syncable: account).destroy_all

    sync = Sync.create!(syncable: account, status: :syncing, cancel_requested_at: Time.current)

    assert_not account.syncing?

    new_sync = nil
    assert_difference "Sync.count", 1 do
      new_sync = account.sync_later
    end
    assert_not_equal sync.id, new_sync.id
  end

  test "family syncer stops scheduling children once cancel is requested" do
    family = families(:dylan_family)
    sync = Sync.create!(syncable: family, status: :syncing, cancel_requested_at: Time.current)

    assert_no_difference "Sync.count" do
      Family::Syncer.new(family).perform_sync(sync)
    end
  end

  test "clean marks stale incomplete rows" do
    stale_pending = Sync.create!(
      syncable: accounts(:depository),
      status: :pending,
      created_at: 25.hours.ago
    )

    stale_syncing = Sync.create!(
      syncable: accounts(:depository),
      status: :syncing,
      created_at: 25.hours.ago,
      pending_at: 24.hours.ago,
      syncing_at: 23.hours.ago
    )

    Sync.clean

    assert_equal "stale", stale_pending.reload.status
    assert_equal "stale", stale_syncing.reload.status
  end

  test "ordered uses id as deterministic tie breaker" do
    timestamp = Time.current.change(usec: 0)
    older_id = SecureRandom.uuid
    newer_id = SecureRandom.uuid
    older_id, newer_id = [ older_id, newer_id ].sort

    older_sync = Sync.create!(id: older_id, syncable: accounts(:depository), status: :completed, created_at: timestamp)
    newer_sync = Sync.create!(id: newer_id, syncable: accounts(:connected), status: :completed, created_at: timestamp)

    ordered_ids = Sync.where(id: [ older_sync.id, newer_sync.id ]).ordered.pluck(:id)

    assert_equal [ newer_sync.id, older_sync.id ], ordered_ids
  end

  test "any_incomplete_for? fires on a Sync against the family itself" do
    family = families(:dylan_family)
    Sync.for_family(family).incomplete.find_each(&:destroy)
    assert_not Sync.any_incomplete_for?(family)

    Sync.create!(syncable: family, status: :syncing)
    assert Sync.any_incomplete_for?(family)
  end

  test "visible? matches visible scope for in-progress syncs" do
    sync = Sync.create!(syncable: accounts(:depository), status: :syncing)

    assert sync.visible?
    assert_includes Sync.visible, sync
  end

  test "visible? excludes stale in-progress syncs outside VISIBLE_FOR window" do
    sync = Sync.create!(syncable: accounts(:depository), status: :syncing, created_at: Sync::VISIBLE_FOR.ago - 1.minute)

    refute sync.visible?
    refute_includes Sync.visible, sync
  end

  test "api error payload is present for failed syncs without raw error text" do
    sync = Sync.create!(syncable: accounts(:depository), status: :failed)

    assert_equal({ message: "Sync failed" }, sync.api_error_payload)
  end

  test "expand_window_if_needed widens start and end dates on a pending sync" do
    initial_start = 1.day.ago.to_date
    initial_end   = 1.day.ago.to_date

    sync = Sync.create!(
      syncable: accounts(:depository),
      window_start_date: initial_start,
      window_end_date: initial_end
    )

    new_start = 5.days.ago.to_date
    new_end   = Date.current

    sync.expand_window_if_needed(new_start, new_end)
    sync.reload

    assert_equal new_start, sync.window_start_date
    assert_equal new_end,   sync.window_end_date
  end

  test "a completed sync queues a full follow-up when requested" do
    account = accounts(:loan)
    sync = Sync.create!(syncable: account, full_resync_requested: true)

    account.expects(:perform_sync).with(sync).once
    # The sync reloads its syncable, so these run on a different instance.
    Account.any_instance.expects(:perform_post_sync).once
    Account.any_instance.expects(:broadcast_sync_complete).once

    assert_difference -> { Sync.where(syncable: account).count }, 1 do
      sync.perform
    end

    assert sync.reload.completed?
    assert_not sync.full_resync_requested?

    follow_up = Sync.where(syncable: account).order(:created_at).last
    assert_nil follow_up.window_start_date
    assert_nil follow_up.window_end_date
    assert_equal "pending", follow_up.status
    assert_enqueued_with(job: SyncJob)
  end

  test "a post-sync failure still queues the full follow-up" do
    account = accounts(:loan)
    sync = Sync.create!(syncable: account, full_resync_requested: true)

    account.expects(:perform_sync).with(sync).once
    Account.any_instance.expects(:perform_post_sync).raises(StandardError.new("post-sync failed"))
    Account.any_instance.expects(:broadcast_sync_complete).never

    assert_difference -> { Sync.where(syncable: account).count }, 1 do
      sync.perform
    end

    assert sync.reload.completed?
    assert_not sync.full_resync_requested?
    assert_enqueued_with(job: SyncJob)
  end

  test "a follow-up marks a running partial sync instead of reusing it" do
    account = accounts(:loan)
    sync = Sync.create!(syncable: account, full_resync_requested: true)
    running = Sync.create!(syncable: account, status: :syncing)

    account.expects(:perform_sync).with(sync).once
    Account.any_instance.expects(:perform_post_sync).once
    Account.any_instance.expects(:broadcast_sync_complete).once

    assert_no_difference -> { Sync.where(syncable: account).count } do
      sync.perform
    end

    assert sync.reload.completed?
    assert_not sync.full_resync_requested?
    assert running.reload.full_resync_requested?
    assert_equal "syncing", running.status
  end

  test "a stale sync still queues the full follow-up" do
    account = accounts(:loan)
    sync = Sync.create!(syncable: account, status: :syncing, full_resync_requested: true)

    assert_difference -> { Sync.where(syncable: account).count }, 1 do
      sync.mark_stale!
    end

    assert sync.reload.stale?
    assert_not sync.full_resync_requested?
    assert_enqueued_with(job: SyncJob)
  end

  test "a cancelled sync still queues the full follow-up" do
    account = accounts(:loan)
    sync = Sync.create!(syncable: account, status: :syncing, full_resync_requested: true)
    sync.update!(cancel_requested_at: Time.current)

    assert_difference -> { Sync.where(syncable: account).count }, 1 do
      sync.finalize_if_all_children_finalized
    end

    assert sync.reload.stale?
    assert_not sync.full_resync_requested?
    assert_enqueued_with(job: SyncJob)
  end

  test "a stale sync without a request queues nothing" do
    account = accounts(:loan)
    sync = Sync.create!(syncable: account, status: :syncing)

    assert_no_difference -> { Sync.where(syncable: account).count } do
      sync.mark_stale!
    end
  end
end
