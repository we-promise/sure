require "test_helper"

class SyncTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include EntriesTestHelper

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

  test "a failed sync reports its error to Sentry once, tagged with the sync" do
    syncable = accounts(:depository)
    sync = Sync.create!(syncable: syncable)
    error = StandardError.new("test sync error")
    syncable.expects(:perform_sync).with(sync).raises(error)
    scope = mock("scope")
    scope.expects(:set_tags).with(sync_id: sync.id).once
    Sentry.expects(:capture_exception).with(error).yields(scope).once

    sync.perform

    assert_equal "failed", sync.reload.status
  end

  test "can run nested syncs that alert the parent when complete" do
    family = families(:dylan_family)
    plaid_item = plaid_items(:one)
    account = accounts(:connected)

    family_sync = Sync.create!(syncable: family)
    plaid_item_sync = Sync.create!(syncable: plaid_item, parent: family_sync)
    account_sync = Sync.create!(syncable: account, parent: plaid_item_sync)

    assert_equal "pending", family_sync.status
    assert_equal "pending", plaid_item_sync.status
    assert_equal "pending", account_sync.status

    family.expects(:perform_sync).with(family_sync).once

    family_sync.perform

    assert_equal "syncing", family_sync.reload.status

    plaid_item.expects(:perform_sync).with(plaid_item_sync).once

    plaid_item_sync.perform

    assert_equal "syncing", family_sync.reload.status
    assert_equal "syncing", plaid_item_sync.reload.status

    account.expects(:perform_sync).with(account_sync).once

    # Since these are accessed through `parent`, they won't necessarily be the same
    # instance we configured above
    Account.any_instance.expects(:perform_post_sync).once
    Account.any_instance.expects(:broadcast_sync_complete).once
    PlaidItem.any_instance.expects(:perform_post_sync).once
    PlaidItem.any_instance.expects(:broadcast_sync_complete).once
    Family.any_instance.expects(:perform_post_sync).once
    Family.any_instance.expects(:broadcast_sync_complete).once

    account_sync.perform

    assert_equal "completed", plaid_item_sync.reload.status
    assert_equal "completed", account_sync.reload.status
    assert_equal "completed", family_sync.reload.status
  end

  test "a standalone provider sync hands the transactions it changed to the apply-immediately rules" do
    family = families(:dylan_family)
    family.rules.first.update!(active: true, apply_immediately: true)
    age_family_transactions(family)

    old_transaction = entries(:transaction)
    sync = Sync.create!(syncable: plaid_items(:one))
    Sync.create!(syncable: accounts(:depository), parent: sync, status: :completed)

    # What the provider import creates or changes while the sync runs
    imported, recategorized, other_account = travel_to(1.minute.from_now) do
      [
        create_transaction(account: accounts(:depository), name: "Imported"),
        entries(:transfer_out).tap { |entry| entry.entryable.update_columns(updated_at: Time.current) },
        create_transaction(account: accounts(:credit_card), name: "Not part of this sync")
      ]
    end

    expect_standalone_provider_sync(sync)

    jobs = capture_enqueued_jobs(ApplyImmediateRulesJob) { sync.perform }

    assert_equal 1, jobs.size
    transaction_ids = jobs.first[:args].last["transaction_ids"]
    assert_equal [ imported.entryable_id, recategorized.entryable_id ].sort, transaction_ids.sort
    assert_not_includes transaction_ids, old_transaction.entryable_id
    assert_not_includes transaction_ids, other_account.entryable_id
    assert_no_enqueued_jobs(only: ApplyRulesJob)
  end

  test "a standalone provider sync that changed no transactions runs no rules" do
    family = families(:dylan_family)
    family.rules.first.update!(active: true, apply_immediately: true)
    age_family_transactions(family)

    sync = Sync.create!(syncable: plaid_items(:one))
    Sync.create!(syncable: accounts(:depository), parent: sync, status: :completed)
    expect_standalone_provider_sync(sync)

    assert_no_enqueued_jobs(only: [ ApplyImmediateRulesJob, ApplyRulesJob ]) do
      sync.perform
    end
  end

  test "a standalone provider sync leaves rules without apply immediately to the nightly run" do
    family = families(:dylan_family)
    family.rules.update_all(active: true, apply_immediately: false)
    age_family_transactions(family)

    sync = Sync.create!(syncable: plaid_items(:one))
    Sync.create!(syncable: accounts(:depository), parent: sync, status: :completed)
    travel_to(1.minute.from_now) { create_transaction(account: accounts(:depository), name: "Imported") }
    expect_standalone_provider_sync(sync)

    assert_no_enqueued_jobs(only: [ ApplyImmediateRulesJob, ApplyRulesJob ]) do
      sync.perform
    end
  end

  test "a standalone provider sync looks for changed transactions only when the family has apply-immediately rules" do
    family = families(:dylan_family)
    family.rules.update_all(active: true, apply_immediately: false)

    sync = Sync.create!(syncable: plaid_items(:one))
    Sync.create!(syncable: accounts(:depository), parent: sync, status: :completed)
    expect_standalone_provider_sync(sync)

    queries = capture_sql_queries { sync.perform }

    assert sync.reload.completed?
    assert_empty queries.grep(/FROM "transactions"/)
  end

  test "a standalone provider sync still broadcasts completion when the rules fail to schedule" do
    families(:dylan_family).rules.first.update!(active: true, apply_immediately: true)
    sync = Sync.create!(syncable: plaid_items(:one))
    Sync.create!(syncable: accounts(:depository), parent: sync, status: :completed)
    sync.syncable.expects(:perform_sync).with(sync).once
    PlaidItem.any_instance.stubs(:perform_post_sync)
    PlaidItem.any_instance.expects(:broadcast_sync_complete).once
    Rule.expects(:apply_immediately_later).raises(StandardError.new("queue down"))

    sync.perform

    assert sync.reload.completed?
  end

  test "a provider sync inside a family sync leaves the rules to the family" do
    family = families(:dylan_family)
    family.rules.first.update!(active: true, apply_immediately: true)
    plaid_item = plaid_items(:one)
    family_sync = Sync.create!(syncable: family, status: :syncing)
    plaid_item_sync = Sync.create!(syncable: plaid_item, parent: family_sync)
    Sync.create!(syncable: accounts(:depository), parent: plaid_item_sync, status: :completed)
    travel_to(1.minute.from_now) { create_transaction(account: accounts(:depository), name: "Imported") }

    plaid_item.expects(:perform_sync).with(plaid_item_sync).once
    PlaidItem.any_instance.stubs(:perform_post_sync)
    Family.any_instance.stubs(:perform_post_sync)
    PlaidItem.any_instance.stubs(:broadcast_sync_complete)
    Family.any_instance.stubs(:broadcast_sync_complete)

    assert_no_enqueued_jobs(only: ApplyImmediateRulesJob) do
      plaid_item_sync.perform
    end
  end

  test "a standalone account sync does not apply the rules" do
    families(:dylan_family).rules.first.update!(active: true, apply_immediately: true)
    account = accounts(:depository)
    sync = Sync.create!(syncable: account)
    travel_to(1.minute.from_now) { create_transaction(account: account, name: "Edited") }

    account.expects(:perform_sync).with(sync).once
    Account.any_instance.stubs(:perform_post_sync)
    Account.any_instance.stubs(:broadcast_sync_complete)

    assert_no_enqueued_jobs(only: [ ApplyImmediateRulesJob, ApplyRulesJob ]) do
      sync.perform
    end
  end

  test "failures propagate up the chain" do
    family = families(:dylan_family)
    plaid_item = plaid_items(:one)
    account = accounts(:connected)

    family_sync = Sync.create!(syncable: family)
    plaid_item_sync = Sync.create!(syncable: plaid_item, parent: family_sync)
    account_sync = Sync.create!(syncable: account, parent: plaid_item_sync)

    assert_equal "pending", family_sync.status
    assert_equal "pending", plaid_item_sync.status
    assert_equal "pending", account_sync.status

    family.expects(:perform_sync).with(family_sync).once

    family_sync.perform

    assert_equal "syncing", family_sync.reload.status

    plaid_item.expects(:perform_sync).with(plaid_item_sync).once

    plaid_item_sync.perform

    assert_equal "syncing", family_sync.reload.status
    assert_equal "syncing", plaid_item_sync.reload.status

    # This error should "bubble up" to the PlaidItem and Family sync results
    account.expects(:perform_sync).with(account_sync).raises(StandardError.new("test account sync error"))

    # Since these are accessed through `parent`, they won't necessarily be the same
    # instance we configured above
    Account.any_instance.expects(:perform_post_sync).once
    PlaidItem.any_instance.expects(:perform_post_sync).once
    Family.any_instance.expects(:perform_post_sync).once

    Account.any_instance.expects(:broadcast_sync_complete).once
    PlaidItem.any_instance.expects(:broadcast_sync_complete).once
    Family.any_instance.expects(:broadcast_sync_complete).once

    account_sync.perform

    assert_equal "failed", plaid_item_sync.reload.status
    assert_equal "failed", account_sync.reload.status
    assert_equal "failed", family_sync.reload.status
  end

  test "parent failure should not change status if child succeeds" do
    family = families(:dylan_family)
    plaid_item = plaid_items(:one)
    account = accounts(:connected)

    family_sync = Sync.create!(syncable: family)
    plaid_item_sync = Sync.create!(syncable: plaid_item, parent: family_sync)
    account_sync = Sync.create!(syncable: account, parent: plaid_item_sync)

    assert_equal "pending", family_sync.status
    assert_equal "pending", plaid_item_sync.status
    assert_equal "pending", account_sync.status

    family.expects(:perform_sync).with(family_sync).raises(StandardError.new("test family sync error"))

    family_sync.perform

    assert_equal "failed", family_sync.reload.status

    plaid_item.expects(:perform_sync).with(plaid_item_sync).raises(StandardError.new("test plaid item sync error"))

    plaid_item_sync.perform

    assert_equal "failed", family_sync.reload.status
    assert_equal "failed", plaid_item_sync.reload.status

    # Leaf level sync succeeds, but shouldn't change the status of the already-failed parent syncs
    account.expects(:perform_sync).with(account_sync).once

    # Since these are accessed through `parent`, they won't necessarily be the same
    # instance we configured above
    Account.any_instance.expects(:perform_post_sync).once
    PlaidItem.any_instance.expects(:perform_post_sync).once
    Family.any_instance.expects(:perform_post_sync).once

    Account.any_instance.expects(:broadcast_sync_complete).once
    PlaidItem.any_instance.expects(:broadcast_sync_complete).once
    Family.any_instance.expects(:broadcast_sync_complete).once

    account_sync.perform

    assert_equal "failed", plaid_item_sync.reload.status
    assert_equal "failed", family_sync.reload.status
    assert_equal "completed", account_sync.reload.status
  end

  test "post-sync runs once when a child finalizes the parent before the parent's job ends" do
    plaid_item = plaid_items(:one)
    sync = Sync.create!(syncable: plaid_item)

    plaid_item.expects(:perform_sync).with do |running|
      child = Sync.create!(syncable: accounts(:connected), parent: running, status: :syncing)
      child.finalize_if_all_children_finalized
      true
    end

    PlaidItem.any_instance.expects(:perform_post_sync).once
    PlaidItem.any_instance.expects(:broadcast_sync_complete).once

    sync.perform

    assert_equal "completed", sync.reload.status
  end

  test "post-sync runs once when children that finished together both finalize the parent" do
    parent = Sync.create!(syncable: plaid_items(:one), status: :syncing)
    Sync.create!(syncable: accounts(:connected), parent: parent, status: :completed)
    Sync.create!(syncable: accounts(:depository), parent: parent, status: :failed)

    PlaidItem.any_instance.expects(:perform_post_sync).once
    PlaidItem.any_instance.expects(:broadcast_sync_complete).once

    2.times { Sync.find(parent.id).finalize_if_all_children_finalized }

    assert_equal "failed", parent.reload.status
  end

  test "post-sync runs again for children added after an early finalization" do
    parent = Sync.create!(syncable: plaid_items(:one), status: :syncing)
    Sync.create!(syncable: accounts(:connected), parent: parent, status: :completed)

    PlaidItem.any_instance.expects(:perform_post_sync).twice
    PlaidItem.any_instance.expects(:broadcast_sync_complete).twice

    Sync.find(parent.id).finalize_if_all_children_finalized
    late_child = Sync.create!(syncable: accounts(:depository), parent: parent, status: :syncing)
    late_child.finalize_if_all_children_finalized
  end

  test "an account sync added late to a finished provider sync runs the family's post-sync again" do
    family_sync = Sync.create!(syncable: families(:dylan_family), status: :syncing)
    item_sync = Sync.create!(syncable: plaid_items(:one), parent: family_sync, status: :syncing)

    Family.any_instance.expects(:perform_post_sync).twice
    Family.any_instance.expects(:broadcast_sync_complete).twice
    Account.any_instance.stubs(:broadcast_sync_complete)
    PlaidItem.any_instance.expects(:perform_post_sync).twice
    PlaidItem.any_instance.expects(:broadcast_sync_complete).twice

    item_sync.finalize_if_all_children_finalized
    assert_equal "completed", family_sync.reload.status

    late_sync = Sync.create!(syncable: accounts(:connected), parent: item_sync, status: :syncing)
    late_sync.finalize_if_all_children_finalized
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

  test "a family sync matches transfers once for all of its accounts" do
    family = families(:dylan_family)
    family_sync = Sync.create!(syncable: family, status: :syncing)
    syncs = [ accounts(:depository), accounts(:credit_card) ].map do |account|
      Sync.create!(syncable: account, parent: family_sync, status: :syncing)
    end

    Family.any_instance.expects(:auto_match_transfers!).with().once

    syncs.each(&:finalize_if_all_children_finalized)

    assert_equal "completed", family_sync.reload.status
  end

  test "a family sync cancelled after an account finished still matches transfers" do
    family = families(:dylan_family)
    family_sync = Sync.create!(syncable: family, status: :syncing)
    finished = Sync.create!(syncable: accounts(:depository), parent: family_sync, status: :syncing)
    Sync.create!(syncable: accounts(:credit_card), parent: family_sync, status: :pending)

    Family.any_instance.expects(:auto_match_transfers!).never
    finished.finalize_if_all_children_finalized

    assert_enqueued_with(job: AutoMatchTransfersJob, args: [ family ]) do
      assert family_sync.request_cancel!
    end
    assert_equal "stale", family_sync.reload.status
  end

  test "a family sync matches a transfer between two of its accounts when it finishes" do
    family = families(:dylan_family)
    outflow, inflow = [ [ accounts(:depository), 432.10 ], [ accounts(:credit_card), -432.10 ] ].map do |account, amount|
      account.entries.create!(name: "Card payment", amount: amount, currency: "USD", date: Date.current,
        entryable: Transaction.new)
    end
    family_sync = Sync.create!(syncable: family, status: :syncing)
    first, last = [ outflow, inflow ].map do |entry|
      Sync.create!(syncable: entry.account, parent: family_sync, status: :syncing)
    end
    transfer = Transfer.where(inflow_transaction_id: inflow.entryable_id, outflow_transaction_id: outflow.entryable_id)

    first.finalize_if_all_children_finalized
    assert_not transfer.exists?

    last.finalize_if_all_children_finalized
    assert transfer.exists?
  end

  test "clean queues one transfer match for a family sync stuck on a lost account sync" do
    family = families(:dylan_family)
    started_at = Sync::STALE_AFTER.ago - 1.hour
    family_sync = Sync.create!(syncable: family, status: :syncing, created_at: started_at)
    Sync.create!(syncable: accounts(:depository), parent: family_sync, status: :completed, created_at: started_at)
    lost = Sync.create!(syncable: accounts(:credit_card), parent: family_sync, status: :syncing, created_at: started_at)

    assert_enqueued_jobs(1, only: AutoMatchTransfersJob) { Sync.clean }

    assert_enqueued_with(job: AutoMatchTransfersJob, args: [ family ])
    assert_equal %w[stale stale], [ family_sync, lost ].map { |sync| sync.reload.status }
  end

  test "a stale family sync that synced nothing queues no transfer matching" do
    family_sync = Sync.create!(syncable: families(:dylan_family), status: :pending)

    assert_no_enqueued_jobs(only: AutoMatchTransfersJob) do
      assert family_sync.request_cancel!
    end
  end

  test "a late provider complete! cannot resurrect a cancelled sync" do
    item = SimplefinItem.create!(family: families(:dylan_family), name: "SF Conn", access_url: "https://example.com/access")
    sync = Sync.create!(syncable: item, status: :syncing)

    # Simulates the Sidekiq job's in-memory copy, loaded before cancellation
    in_job_copy = Sync.find(sync.id)

    assert sync.request_cancel!
    assert_equal "stale", sync.reload.status

    SimplefinItem::Syncer.new(item).send(:mark_completed, in_job_copy)

    assert_equal "stale", sync.reload.status
  end

  test "request_cancel! returns false for terminal syncs" do
    sync = Sync.create!(syncable: accounts(:depository), status: :completed)

    assert_not sync.request_cancel!
    assert_equal "completed", sync.reload.status
  end

  test "cancelling a running tree stales pending children and resolves the root to stale without post-sync" do
    family = families(:dylan_family)
    plaid_item = plaid_items(:one)
    account = accounts(:connected)

    family_sync = Sync.create!(syncable: family, status: :syncing)
    running_child = Sync.create!(syncable: plaid_item, parent: family_sync)
    pending_child = Sync.create!(syncable: account, parent: running_child, status: :pending)

    running_child.start!

    assert family_sync.request_cancel!

    # Pending descendants are resolved immediately; running ones are left alone
    assert_equal "stale", pending_child.reload.status
    assert_equal "syncing", running_child.reload.status
    assert_equal "syncing", family_sync.reload.status

    # The running child finishes honestly; the cancelled root resolves to
    # stale and must not re-run family transfer matching / rules / broadcasts
    PlaidItem.any_instance.expects(:perform_post_sync).once
    PlaidItem.any_instance.expects(:broadcast_sync_complete).once
    Family.any_instance.expects(:perform_post_sync).never
    Family.any_instance.expects(:broadcast_sync_complete).never

    # Simulate the in-flight job finishing after the cancel was requested
    running_child.finalize_if_all_children_finalized

    assert_equal "completed", running_child.reload.status
    assert_equal "stale", family_sync.reload.status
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

  test "for_family includes syncable provider item associations from family reflections" do
    family = families(:dylan_family)
    syncable_item_associations = Family.reflect_on_all_associations(:has_many).select do |association|
      association.name.to_s.end_with?("_items") &&
        association.klass.included_modules.include?(Syncable)
    rescue NameError
      false
    end

    syncs = syncable_item_associations.filter_map do |association|
      syncable = family.public_send(association.name).first
      next unless syncable

      Sync.create!(syncable: syncable, status: :completed)
    end

    assert syncs.any?, "Expected syncable provider item fixtures for this family"
    assert_equal syncs.map(&:id).sort, Sync.for_family(family).where(id: syncs.map(&:id)).pluck(:id).sort
  end

  test "any_incomplete_for? fires on a Sync against any Syncable provider item association" do
    family = families(:dylan_family)
    Sync.for_family(family).incomplete.find_each(&:destroy)
    assert_not Sync.any_incomplete_for?(family)

    mercury_item = mercury_items(:one)
    incomplete = Sync.create!(syncable: mercury_item, status: :pending)
    assert Sync.any_incomplete_for?(family),
           "any_incomplete_for? should report true for an in-flight Mercury sync"

    incomplete.update!(status: :completed)
    assert_not Sync.any_incomplete_for?(family)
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

  # The running sync already calculated from its own window, so a change
  # dated earlier would otherwise keep stale balances and miss transfer
  # matching until the next full sync.
  test "a request reaching before a running sync's window marks it for a full sync" do
    account = accounts(:depository)
    running = Sync.create!(syncable: account, status: "syncing", window_start_date: 3.days.ago.to_date)

    assert_no_difference -> { Sync.where(syncable: account).count } do
      assert_equal running, account.sync_later(window_start_date: 60.days.ago.to_date)
    end

    assert running.reload.full_resync_requested?
    assert_equal 3.days.ago.to_date, running.window_start_date
  end

  test "a request inside a running sync's window does not mark it" do
    account = accounts(:depository)
    running = Sync.create!(syncable: account, status: "syncing", window_start_date: 3.days.ago.to_date)

    account.sync_later(window_start_date: 1.day.ago.to_date)

    assert_not running.reload.full_resync_requested?
  end

  test "a full request marks a running windowed sync" do
    account = accounts(:depository)
    running = Sync.create!(syncable: account, status: "syncing", window_start_date: 3.days.ago.to_date)

    account.sync_later

    assert running.reload.full_resync_requested?
  end

  # A running sync past the visible window is neither joined nor marked: the
  # request gets its own sync with the window it asked for.
  test "a request beyond a long-running sync's window gets its own sync" do
    account = accounts(:depository)
    running = Sync.create!(syncable: account, status: "syncing", window_start_date: 3.days.ago.to_date,
                           created_at: Sync::VISIBLE_FOR.ago - 1.minute)

    sync = account.sync_later(window_start_date: 60.days.ago.to_date)

    assert_not_equal running, sync
    assert_equal 60.days.ago.to_date, sync.window_start_date
    assert_not running.reload.full_resync_requested?
  end

  test "does not run while another worker is syncing the same syncable" do
    syncable = accounts(:depository)
    running_sync = Sync.create!(syncable: syncable, status: :syncing, created_at: 10.minutes.ago)
    # A syncing sync past VISIBLE_FOR no longer dedupes, so a second sync is created
    duplicate_sync = syncable.sync_later
    refute_equal running_sync, duplicate_sync

    syncable.expects(:perform_sync).never

    with_advisory_lock_held_by_other_session(sync_lock_key(running_sync)) do
      assert_raises(Sync::ConcurrentSyncError) { duplicate_sync.perform }
    end

    assert_equal "pending", duplicate_sync.reload.status
  end

  test "sync_later piggybacks on a pending sync older than VISIBLE_FOR" do
    syncable = accounts(:depository)
    waiting_sync = Sync.create!(syncable: syncable, created_at: Sync::VISIBLE_FOR.ago - 10.minutes,
                                last_attempted_at: 30.seconds.ago,
                                window_start_date: 2.days.ago.to_date, window_end_date: 2.days.ago.to_date)

    assert_no_difference "Sync.count" do
      assert_no_enqueued_jobs(only: SyncJob) do
        assert_equal waiting_sync, syncable.sync_later(window_start_date: 5.days.ago.to_date, window_end_date: Date.current)
      end
    end

    assert_equal 5.days.ago.to_date, waiting_sync.reload.window_start_date
    assert_equal Date.current, waiting_sync.window_end_date
    refute_includes Sync.visible, waiting_sync, "the UI window is unchanged"
  end

  test "sync_later does not piggyback on an old pending sync whose job is no longer retrying" do
    syncable = accounts(:depository)
    [ nil, Sync::JOINABLE_ATTEMPT_WINDOW.ago - 1.minute ].each do |last_attempted_at|
      lost_sync = Sync.create!(syncable: syncable, created_at: Sync::VISIBLE_FOR.ago - 10.minutes,
                               last_attempted_at: last_attempted_at)

      assert_enqueued_with(job: SyncJob) do
        refute_equal lost_sync, syncable.sync_later
      end

      Sync.where(syncable: syncable).where.not(id: lost_sync.id).delete_all
    end
  end

  test "sync_later does not piggyback on a waiting sync the stale cleaner may sweep before it runs" do
    syncable = accounts(:depository)
    old_sync = Sync.create!(syncable: syncable, created_at: Sync::JOINABLE_MAX_AGE.ago - 1.minute,
                            last_attempted_at: 30.seconds.ago)

    assert_enqueued_with(job: SyncJob) do
      refute_equal old_sync, syncable.sync_later
    end
  end

  test "sync_later never folds a full request into a balances-only sync" do
    syncable = accounts(:depository)
    recent = Sync.create!(syncable: syncable, data: { "balances_only" => true })
    waiting = Sync.create!(syncable: syncable, data: { "balances_only" => true },
                           created_at: Sync::VISIBLE_FOR.ago - 10.minutes, last_attempted_at: 30.seconds.ago)

    assert_enqueued_with(job: SyncJob) do
      new_sync = syncable.sync_later
      refute_includes [ recent, waiting ], new_sync
    end
  end

  test "a standalone sync_later does not join a waiting child of another parent" do
    syncable = accounts(:depository)
    parent = Sync.create!(syncable: syncable.family, status: :syncing)
    standalone_waiter = Sync.create!(syncable: syncable, created_at: Sync::VISIBLE_FOR.ago - 20.minutes,
                                     last_attempted_at: 30.seconds.ago)
    Sync.create!(syncable: syncable, parent: parent, created_at: Sync::VISIBLE_FOR.ago - 10.minutes,
                 last_attempted_at: 30.seconds.ago)

    assert_no_enqueued_jobs(only: SyncJob) do
      assert_equal standalone_waiter, syncable.sync_later
    end
  end

  test "sync_later keeps a waiting child with its own parent and queues one for another parent" do
    syncable = accounts(:depository)
    first_parent = Sync.create!(syncable: syncable.family, status: :syncing)
    second_parent = Sync.create!(syncable: syncable.family)
    waiting_sync = Sync.create!(syncable: syncable, parent: first_parent,
                                created_at: Sync::VISIBLE_FOR.ago - 10.minutes, last_attempted_at: 30.seconds.ago)

    assert_equal waiting_sync, syncable.sync_later(parent_sync: first_parent)

    assert_enqueued_with(job: SyncJob) { syncable.sync_later(parent_sync: second_parent) }
    refute_equal waiting_sync, syncable.syncs.ordered.first
    assert_equal second_parent, syncable.syncs.ordered.first.parent
    assert_equal first_parent, waiting_sync.reload.parent
  end

  test "a parent does not adopt a standalone sync waiting past the visible window" do
    syncable = accounts(:depository)
    parent = Sync.create!(syncable: syncable.family, status: :syncing)
    standalone_waiter = Sync.create!(syncable: syncable, created_at: Sync::VISIBLE_FOR.ago - 10.minutes,
                                     last_attempted_at: 30.seconds.ago)

    child = nil
    assert_enqueued_with(job: SyncJob) { child = syncable.sync_later(parent_sync: parent) }
    refute_equal standalone_waiter, child
    assert_equal parent, child.parent
    assert_nil standalone_waiter.reload.parent

    # Cancelling the parent must not drop the standalone request
    parent.request_cancel!
    assert_equal "pending", standalone_waiter.reload.status
  end

  test "reports a sync that no longer held the lock when it finished" do
    syncable = accounts(:depository)
    sync = Sync.create!(syncable: syncable)
    key = sync_lock_key(sync)

    # Stands in for the session being ended or reconnected while the sync ran
    synced = []
    syncable.define_singleton_method(:perform_sync) do |running_sync|
      synced << running_sync
      Sync.connection.execute(Sync.sanitize_sql_array([ "SELECT pg_advisory_unlock(?)", key ]))
    end

    assert_difference -> { DebugLogEntry.where(category: "sync", level: "warn").count }, 1 do
      sync.perform
    end
    assert_equal [ sync ], synced
    assert_equal sync.id, DebugLogEntry.where(category: "sync").order(:created_at).last.metadata["sync_id"]
    assert_equal "completed", sync.reload.status
  end

  test "a standalone request prefers a standalone sync to a parent's visible child" do
    syncable = accounts(:depository)
    parent = Sync.create!(syncable: syncable.family, status: :syncing)
    standalone_waiter = Sync.create!(syncable: syncable, created_at: Sync::VISIBLE_FOR.ago - 10.minutes,
                                     last_attempted_at: 30.seconds.ago)
    Sync.create!(syncable: syncable, parent: parent)

    assert_no_enqueued_jobs(only: SyncJob) do
      assert_equal standalone_waiter, syncable.sync_later
    end
  end

  test "runs once the other worker has released the syncable" do
    syncable = accounts(:depository)
    sync = Sync.create!(syncable: syncable)
    key = sync_lock_key(sync)

    with_advisory_lock_held_by_other_session(key) do
      assert_raises(Sync::ConcurrentSyncError) { sync.perform }
    end

    syncable.expects(:perform_sync).with(sync).once
    assert_no_difference -> { DebugLogEntry.where(category: "sync").count } do
      sync.perform
    end

    assert_equal "completed", sync.reload.status
    assert advisory_lock_free?(key), "lock must be released after the sync"
  end

  test "releases the syncable lock when the sync fails" do
    syncable = accounts(:depository)
    sync = Sync.create!(syncable: syncable)

    syncable.expects(:perform_sync).raises(StandardError.new("boom"))
    sync.perform

    assert_equal "failed", sync.reload.status
    assert advisory_lock_free?(sync_lock_key(sync))
  end

  test "closes the session instead of pooling it when the lock cannot be released" do
    syncable = accounts(:depository)
    sync = Sync.create!(syncable: syncable)
    connection = Sync.connection
    syncable.expects(:perform_sync).with(sync).once

    unlock_error = ActiveRecord::StatementInvalid.new("unlock failed")
    connection.expects(:execute).with(regexp_matches(/pg_advisory_unlock/)).raises(unlock_error)
    # Test transactions pin this connection, so only check the call here
    connection.expects(:throw_away!).once

    begin
      assert_raises(ActiveRecord::StatementInvalid) { sync.perform }
    ensure
      connection.unstub(:execute)
      connection.execute(Sync.sanitize_sql_array([ "SELECT pg_advisory_unlock(?)", sync_lock_key(sync) ]))
    end
  end

  test "syncs of different syncables do not block each other" do
    sync = Sync.create!(syncable: accounts(:depository))
    other_sync = Sync.create!(syncable: accounts(:credit_card))

    accounts(:depository).expects(:perform_sync).with(sync).once

    with_advisory_lock_held_by_other_session(sync_lock_key(other_sync)) do
      sync.perform
    end

    assert_equal "completed", sync.reload.status
  end

  test "skips a sync that was finished elsewhere while it waited for the lock" do
    syncable = accounts(:depository)
    sync = Sync.create!(syncable: syncable)
    # Cancelled (or run by a duplicate job) after this job loaded the record
    Sync.where(id: sync.id).update_all(status: "stale")

    syncable.expects(:perform_sync).never
    assert_nothing_raised { sync.perform }

    assert_equal "stale", sync.reload.status
    assert advisory_lock_free?(sync_lock_key(sync))
  end

  test "runs with the window stored when it takes the lock, not the one it was loaded with" do
    syncable = accounts(:depository)
    sync = Sync.create!(syncable: syncable, window_start_date: 2.days.ago.to_date, window_end_date: Date.current)
    Sync.where(id: sync.id).update_all(window_start_date: 10.days.ago.to_date)

    syncable.expects(:perform_sync).with { |s| s.window_start_date == 10.days.ago.to_date }.once
    sync.perform

    assert_equal "completed", sync.reload.status
  end

  test "clean ends a hung session still holding the lock of a sync it marks stale" do
    syncable = accounts(:depository)
    hung_sync = Sync.create!(syncable: syncable, status: :syncing, created_at: Sync::STALE_AFTER.ago - 1.hour)
    waiting_sync = Sync.create!(syncable: syncable, created_at: 1.hour.ago)
    key = sync_lock_key(hung_sync)

    with_other_pg_session do |hung_conn|
      hung_conn.exec_params("SELECT pg_advisory_lock($1)", [ key ])
      assert_raises(Sync::ConcurrentSyncError) { waiting_sync.perform }

      # The hung session has not run a query since it took the lock
      travel Sync::HUNG_LOCK_IDLE_AFTER + 1.minute do
        assert_difference -> { DebugLogEntry.where(category: "sync", level: "warn").count }, 1 do
          Sync.clean
        end
      end

      assert_equal "stale", hung_sync.reload.status
      assert wait_until { advisory_lock_free?(key) }, "the hung session's lock must be released"
      assert_raises(PG::Error) { hung_conn.exec("SELECT 1") }
    end

    syncable.expects(:perform_sync).with(waiting_sync).once
    waiting_sync.perform
    assert_equal "completed", waiting_sync.reload.status
  end

  test "clean leaves a lock holder alone while it is still running queries" do
    syncable = accounts(:depository)
    old_sync = Sync.create!(syncable: syncable, status: :syncing, created_at: Sync::STALE_AFTER.ago - 1.hour)
    key = sync_lock_key(old_sync)

    with_advisory_lock_held_by_other_session(key) do
      assert_no_difference -> { DebugLogEntry.where(category: "sync").count } do
        Sync.clean
      end

      assert_equal "stale", old_sync.reload.status
      refute advisory_lock_free?(key), "a recently active holder keeps its lock"
    end
  end

  test "clean retries a hung lock holder that was not idle long enough when its sync went stale" do
    syncable = accounts(:depository)
    hung_sync = Sync.create!(syncable: syncable, status: :syncing, syncing_at: Sync::STALE_AFTER.ago - 1.hour,
                             created_at: Sync::STALE_AFTER.ago - 1.hour)
    key = sync_lock_key(hung_sync)

    with_other_pg_session do |hung_conn|
      hung_conn.exec_params("SELECT pg_advisory_lock($1)", [ key ])

      # First sweep: the holder has been idle for less than HUNG_LOCK_IDLE_AFTER
      Sync.clean
      assert_equal "stale", hung_sync.reload.status
      refute advisory_lock_free?(key)

      # A later sweep finds it idle long enough, although the sync is already stale
      travel Sync::HUNG_LOCK_IDLE_AFTER + 1.minute do
        Sync.clean
      end

      assert wait_until { advisory_lock_free?(key) }, "the hung session's lock must be released on a later sweep"
    end
  end

  test "clean does not retry the lock release while a newer sync of the syncable is running" do
    syncable = accounts(:depository)
    Sync.create!(syncable: syncable, status: :stale, syncing_at: Sync::STALE_AFTER.ago - 1.hour,
                 created_at: Sync::STALE_AFTER.ago - 1.hour)
    Sync.create!(syncable: syncable, status: :syncing, syncing_at: 2.hours.ago, created_at: 2.hours.ago)

    Sync.any_instance.expects(:release_hung_execution_lock).never
    Sync.clean
  end

  test "a sync cancelled after the lock check does not start" do
    syncable = accounts(:depository)
    sync = Sync.create!(syncable: syncable)
    # Cancelled between the post-lock check and the claim
    sync.stubs(:refresh_after_lock).with { Sync.where(id: sync.id).update_all(status: "stale"); true }

    syncable.expects(:perform_sync).never
    sync.perform

    assert_equal "stale", sync.reload.status
  end

  test "a request for a pending sync its job started in the meantime marks it for a full sync" do
    syncable = accounts(:depository)
    sync = Sync.create!(syncable: syncable, window_start_date: 2.days.ago.to_date, window_end_date: Date.current)
    # The job started it after sync_later loaded it as pending
    Sync.where(id: sync.id).update_all(status: "syncing")

    assert sync.take_request(10.days.ago.to_date, Date.current)
    assert sync.reload.full_resync_requested?
    assert_equal 2.days.ago.to_date, sync.window_start_date
  end

  test "a request taken by a pending sync widens its window" do
    syncable = accounts(:depository)
    sync = Sync.create!(syncable: syncable, window_start_date: 2.days.ago.to_date, window_end_date: Date.current)

    assert sync.take_request(10.days.ago.to_date, Date.current)
    assert_equal 10.days.ago.to_date, sync.reload.window_start_date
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

  private
    def expect_standalone_provider_sync(sync)
      sync.syncable.expects(:perform_sync).with(sync).once
      # Finalization reloads the sync (lock!), so post-sync runs on a fresh instance
      PlaidItem.any_instance.stubs(:perform_post_sync)
      PlaidItem.any_instance.stubs(:broadcast_sync_complete)
    end

    # Transactions the sync did not touch, such as a long-uncategorized manual one
    def age_family_transactions(family)
      entries = Entry.joins(:account).where(accounts: { family_id: family.id })
      entries.update_all(updated_at: 200.days.ago)
      Transaction.where(id: entries.where(entryable_type: "Transaction").select(:entryable_id)).update_all(updated_at: 200.days.ago)
    end

    def capture_enqueued_jobs(job_class)
      before = enqueued_jobs.size
      yield
      enqueued_jobs.drop(before).select { |job| job[:job] == job_class }
    end

    def wait_until(timeout: 5)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      until (result = yield)
        break if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        sleep 0.05
      end
      result
    end

    # Mirrors Sync#syncable_execution_lock_key so the test pins the key contract.
    def sync_lock_key(sync)
      Digest::MD5.hexdigest("sync:#{sync.syncable_type}:#{sync.syncable_id}").to_i(16) % (2**62)
    end

    # Test transactions pin a single connection for every thread, and advisory
    # locks are re-entrant per session, so a second worker has to be simulated
    # with a separate raw Postgres session.
    def with_other_pg_session
      config = ActiveRecord::Base.connection_db_config.configuration_hash
      conn = PG.connect(**{
        host: config[:host], port: config[:port], dbname: config[:database],
        user: config[:username], password: config[:password]
      }.compact)
      yield conn
    ensure
      conn&.close
    end

    def with_advisory_lock_held_by_other_session(key)
      with_other_pg_session do |conn|
        conn.exec_params("SELECT pg_advisory_lock($1)", [ key ])
        begin
          yield
        ensure
          # Explicit: closing the session releases its locks only asynchronously
          conn.exec_params("SELECT pg_advisory_unlock($1)", [ key ])
        end
      end
    end

    def advisory_lock_free?(key)
      with_other_pg_session do |conn|
        acquired = conn.exec_params("SELECT pg_try_advisory_lock($1)", [ key ]).getvalue(0, 0) == "t"
        conn.exec_params("SELECT pg_advisory_unlock($1)", [ key ]) if acquired
        acquired
      end
    end
end
