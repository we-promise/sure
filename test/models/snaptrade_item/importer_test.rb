require "test_helper"

class SnaptradeItem::ImporterTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  VALID_ACCOUNT_ID = "7c9e6679-7425-40de-944b-e07fc1f90ae7".freeze

  setup do
    @snaptrade_account = snaptrade_accounts(:fidelity_401k)
    @provider = mock("snaptrade_provider")
    @provider.stubs(:get_account_activities).returns([])
    @provider.stubs(:get_activities).returns([])
    @importer = SnaptradeItem::Importer.new(snaptrade_items(:configured_item), snaptrade_provider: @provider)
  end

  test "a rate-limited Personal key fails the import instead of being swallowed" do
    @provider.stubs(:list_accounts).returns([])
    @provider.stubs(:get_positions).returns([])
    @provider.stubs(:rate_limit_error).returns(Provider::Snaptrade::RateLimitError.new("Rate limit exceeded"))

    assert_raises(Provider::Snaptrade::RateLimitError) { @importer.import }
  end

  test "malformed account rows are recorded and the next account is still imported" do
    @provider.stubs(:list_accounts).returns([ [], 42, { "id" => VALID_ACCOUNT_ID, "name" => "Individual" } ])
    @provider.stubs(:get_balances).returns([])

    @importer.send(:import_accounts)

    assert snaptrade_items(:configured_item).snaptrade_accounts.exists?(snaptrade_account_id: VALID_ACCOUNT_ID)
    assert_equal 2, @importer.send(:stats)["accounts_skipped"]
    assert_equal 2, @importer.send(:stats)["total_errors"]
  end

  test "an unlinked account is kept when another row could not be identified" do
    @provider.stubs(:list_accounts).returns([ [], { "id" => VALID_ACCOUNT_ID, "name" => "Individual" } ])
    @provider.stubs(:get_balances).returns([])

    @importer.send(:import_accounts)

    assert SnaptradeAccount.exists?(@snaptrade_account.id)
  end

  test "an unlinked account is kept when another row has a blank ID" do
    @provider.stubs(:list_accounts).returns([ { "id" => " ", "name" => "Unknown" }, { "id" => VALID_ACCOUNT_ID, "name" => "Individual" } ])
    @provider.stubs(:get_balances).returns([])

    @importer.send(:import_accounts)

    assert SnaptradeAccount.exists?(@snaptrade_account.id)
  end

  test "an unlinked account is kept when another row has a non-string ID" do
    @provider.stubs(:list_accounts).returns([ { "id" => [], "name" => "Unknown" }, { "id" => VALID_ACCOUNT_ID, "name" => "Individual" } ])
    @provider.stubs(:get_balances).returns([])

    @importer.send(:import_accounts)

    assert SnaptradeAccount.exists?(@snaptrade_account.id)
    assert_not SnaptradeAccount.exists?(snaptrade_account_id: "[]")
  end

  test "an unlinked account is kept when another row has an ID that is not a UUID" do
    @provider.stubs(:list_accounts).returns([ { "id" => "unknown", "name" => "Unknown" }, { "id" => VALID_ACCOUNT_ID, "name" => "Individual" } ])
    @provider.stubs(:get_balances).returns([])

    @importer.send(:import_accounts)

    assert SnaptradeAccount.exists?(@snaptrade_account.id)
    assert_not SnaptradeAccount.exists?(snaptrade_account_id: "unknown")
  end

  test "rows with an invalid account ID are recorded as skipped errors" do
    rows = [ nil, " ", [], "unknown" ].map { |id| { "id" => id, "name" => "Unknown" } }
    @provider.stubs(:list_accounts).returns(rows)

    @importer.send(:import_accounts)

    stats = @importer.send(:stats)
    assert_equal rows.size, stats["accounts_skipped"]
    assert_equal rows.size, stats["total_errors"]
    assert_nil stats["accounts_imported"]
    assert SnaptradeAccount.exists?(@snaptrade_account.id)
  end

  test "skipped rows are still reported once the sync finishes" do
    item = snaptrade_items(:configured_item)
    sync = item.syncs.create!
    @provider.stubs(:list_accounts).returns(Array.new(11) { { "id" => "unknown", "name" => "Unknown" } })
    @provider.stubs(:rate_limit_error).returns(nil)
    item.stubs(:snaptrade_provider).returns(@provider)

    SnaptradeItem::Syncer.new(item).perform_sync(sync)

    stats = sync.reload.sync_stats
    assert_equal 11, stats["total_errors"], "the error list is capped at 10, the count is not"
    assert_match "no valid account ID", stats["errors"].first["message"]
  end

  test "skipped rows are still reported when the sync fails afterward" do
    item = snaptrade_items(:configured_item)
    invalid = { "id" => "unknown", "name" => "Unknown" }
    rate_limit = Provider::Snaptrade::RateLimitError.new("Rate limit exceeded")
    @provider.stubs(:get_balances).raises(rate_limit)
    @provider.stubs(:rate_limit_error).returns(rate_limit)
    item.stubs(:snaptrade_provider).returns(@provider)

    [ 2, 11 ].each do |skipped|
      sync = item.syncs.create!
      @provider.stubs(:list_accounts).returns([ invalid ] * skipped + [ { "id" => VALID_ACCOUNT_ID, "name" => "Individual" } ])

      assert_raises(Provider::Snaptrade::RateLimitError) { SnaptradeItem::Syncer.new(item).perform_sync(sync) }

      stats = sync.reload.sync_stats
      messages = stats["errors"].pluck("message")
      assert_equal skipped + 1, stats["total_errors"], "the skipped rows and the failure all count"
      assert_equal [ skipped, 10 ].min, messages.grep(/no valid account ID/).size
      assert_equal "Rate limit exceeded", messages.last
    end
  end

  test "a sync that fails before any row is skipped reports only that failure" do
    item = snaptrade_items(:configured_item)
    sync = item.syncs.create!
    @provider.stubs(:list_accounts).raises(Provider::Snaptrade::AuthenticationError.new("Access revoked"))
    item.stubs(:snaptrade_provider).returns(@provider)

    assert_raises(Provider::Snaptrade::AuthenticationError) { SnaptradeItem::Syncer.new(item).perform_sync(sync) }

    stats = sync.reload.sync_stats
    assert_equal 1, stats["total_errors"]
    assert_equal [ { "message" => "Access revoked", "category" => "auth_error" } ], stats["errors"]
  end

  test "a linked cash-only deposit takes its omitted total from this sync's cash" do
    import_linked_account(cash: 125, positions: [])

    assert_equal 125, @snaptrade_account.reload.current_balance
  end

  test "a linked deposit keeps its total when this sync finds holdings" do
    import_linked_account(cash: 25, positions: [ { "units" => 1, "price" => 75, "currency" => "CAD" } ])

    assert_equal 100, @snaptrade_account.reload.current_balance
  end

  test "a linked deposit takes its total from cash again once its last position has closed" do
    record_position(securities(:aapl), 2.days.ago.to_date => 5, 1.day.ago.to_date => 0)

    import_linked_account(cash: 125, positions: [])

    assert_equal 125, @snaptrade_account.reload.current_balance
  end

  test "a linked deposit keeps its total on an empty list while a position is still open" do
    record_position(securities(:aapl), 2.days.ago.to_date => 5, 1.day.ago.to_date => 0)
    record_position(securities(:msft), 2.days.ago.to_date => 5, 1.day.ago.to_date => 5)

    import_linked_account(cash: 125, positions: [])

    assert_equal 100, @snaptrade_account.reload.current_balance
  end

  test "a linked deposit keeps its total when balances or holdings could not be fetched" do
    failure = Provider::Snaptrade::ApiError.new("unavailable")

    import_linked_account(cash: 125, positions: failure)
    assert_equal 100, @snaptrade_account.reload.current_balance

    import_linked_account(cash: failure, positions: [])
    assert_equal 100, @snaptrade_account.reload.current_balance
  end

  test "an unlinked deposit is offered for setup with its cash as the omitted total" do
    listing = { "id" => VALID_ACCOUNT_ID, "name" => "Savings", "account_category" => "DEPOSIT", "balance" => {} }
    @provider.stubs(:list_accounts).returns([ listing ])
    @provider.stubs(:get_balances).returns([ { "currency" => { "code" => "USD" }, "cash" => 125 } ])

    @importer.send(:import_accounts)

    deposit = snaptrade_items(:configured_item).snaptrade_accounts.find_by!(snaptrade_account_id: VALID_ACCOUNT_ID)
    assert_equal 125, deposit.current_balance
  end

  test "a linked account without holdings takes its omitted total from this sync's cash" do
    { "INVESTMENT" => 125, nil => 125, "LOC" => -300 }.each do |category, cash|
      import_linked_account(cash: cash, positions: [], category: category)

      assert_equal cash, @snaptrade_account.reload.current_balance, "category #{category.inspect}"
    end
  end

  test "a linked investment takes its total from cash once its last position has closed" do
    record_position(securities(:aapl), 2.days.ago.to_date => 5, 1.day.ago.to_date => 0)

    import_linked_account(cash: 125, positions: [], category: "INVESTMENT")

    assert_equal 125, @snaptrade_account.reload.current_balance
  end

  test "zero cash does not replace the omitted total of an account that is not a deposit" do
    [ "INVESTMENT", nil, "LOC" ].each do |category|
      import_linked_account(cash: 0, positions: [], category: category)

      assert_equal 100, @snaptrade_account.reload.current_balance, "category #{category.inspect}"
    end
  end

  test "cash does not replace the omitted total of a mortgage or an annuity" do
    %w[MORTGAGE ANNUITY].each do |category|
      import_linked_account(cash: 125, positions: [], category: category)

      assert_equal 100, @snaptrade_account.reload.current_balance, "category #{category}"
    end
  end

  test "an unlinked investment is not offered for setup with its cash as the omitted total" do
    listing = { "id" => VALID_ACCOUNT_ID, "name" => "Brokerage", "account_category" => "INVESTMENT", "balance" => {} }
    @provider.stubs(:list_accounts).returns([ listing ])
    @provider.stubs(:get_balances).returns([ { "currency" => { "code" => "USD" }, "cash" => 125 } ])

    @importer.send(:import_accounts)

    brokerage = snaptrade_items(:configured_item).snaptrade_accounts.find_by!(snaptrade_account_id: VALID_ACCOUNT_ID)
    assert_nil brokerage.current_balance, "its holdings have not been fetched"
  end

  test "an unlinked account missing from a complete account list is pruned" do
    @provider.stubs(:list_accounts).returns([ { "id" => VALID_ACCOUNT_ID, "name" => "Individual" } ])
    @provider.stubs(:get_balances).returns([])

    @importer.send(:import_accounts)

    assert_not SnaptradeAccount.exists?(@snaptrade_account.id)
  end

  # The flag is how anything outside the job chain (the item's syncing state,
  # SnaptradeAccount::SplitSecurityRepair) sees that a fetch is on its way,
  # so the job must never be queued without it.
  test "a fresh account with no activities is flagged and queues a background fetch" do
    assert_not @snaptrade_account.activities_fetch_pending?

    assert_enqueued_with(job: SnaptradeActivitiesFetchJob) do
      @importer.send(:import_activities, @snaptrade_account)
    end

    assert @snaptrade_account.reload.activities_fetch_pending?
  end

  test "the first background fetch waits the same 15 seconds as its retries" do
    freeze_time do
      assert_enqueued_with(job: SnaptradeActivitiesFetchJob, at: SnaptradeActivitiesFetchJob::RETRY_DELAY.from_now) do
        @importer.send(:import_activities, @snaptrade_account)
      end
    end
  end

  test "no background fetch is queued when the pending flag cannot be set" do
    @snaptrade_account.stubs(:update!).with(activities_fetch_pending: true).raises(ActiveRecord::ActiveRecordError, "boom")

    assert_no_enqueued_jobs(only: SnaptradeActivitiesFetchJob) do
      assert_raises(ActiveRecord::ActiveRecordError) { @importer.send(:import_activities, @snaptrade_account) }
    end
  end

  # Set before the enqueue, the flag would otherwise outlive a fetch that was
  # never queued, holding the item in "syncing" until SyncCleanerJob clears it.
  test "the pending flag is cleared again when queueing the fetch raises" do
    queue = mock("configured_job")
    queue.stubs(:perform_later).raises(RuntimeError, "queue down")
    SnaptradeActivitiesFetchJob.stubs(:set).returns(queue)

    assert_raises(RuntimeError) { @importer.send(:import_activities, @snaptrade_account) }

    assert_not @snaptrade_account.reload.activities_fetch_pending?
  end

  # Active Job reports an adapter's EnqueueError by returning false, not by
  # raising.
  test "the pending flag is cleared again when the queue refuses the fetch" do
    queue = mock("configured_job")
    queue.stubs(:perform_later).returns(false)
    SnaptradeActivitiesFetchJob.stubs(:set).returns(queue)

    @importer.send(:import_activities, @snaptrade_account)

    assert_not @snaptrade_account.reload.activities_fetch_pending?
  end

  # A refused enqueue raises nothing, so support only learns of it from
  # /settings/debug.
  test "a refused fetch is logged against this connection" do
    family = families(:dylan_family)
    account = family.accounts.create!(name: "Linked 401k", balance: 0, currency: "USD", accountable: Investment.new)
    @snaptrade_account.ensure_account_provider!(account)
    @snaptrade_account.reload

    queue = mock("configured_job")
    queue.stubs(:perform_later).returns(false)
    SnaptradeActivitiesFetchJob.stubs(:set).returns(queue)

    assert_difference -> { DebugLogEntry.where(provider_key: "snaptrade", level: "error").count }, 1 do
      @importer.send(:import_activities, @snaptrade_account)
    end

    entry = DebugLogEntry.order(:created_at).last
    assert_equal [ "SnaptradeItem::Importer", "provider_sync", family, @snaptrade_account.account_provider, @snaptrade_account.id ],
                 [ entry.source, entry.category, entry.family, entry.account_provider, entry.metadata["snaptrade_account_id"] ]
  end

  # An incomplete fetch (the provider's page cap or a missing page) raises, so
  # the stored history and its sync cursor stay as they were.
  test "a fetch that raises keeps the stored activities and the sync cursor" do
    synced_at = 2.days.ago.change(usec: 0)
    stored = Array.new(SnaptradeItem::Importer::MINIMUM_HISTORY_FOR_INCREMENTAL) { |i| { "id" => "a#{i}" } }
    @snaptrade_account.update!(raw_activities_payload: stored, last_activities_sync: synced_at)
    snaptrade_items(:configured_item).update!(last_synced_at: synced_at)
    @provider.stubs(:get_account_activities).raises(Provider::Snaptrade::ApiError.new("hit the page cap"))

    @importer.send(:import_activities, @snaptrade_account)

    @snaptrade_account.reload
    assert_equal stored, @snaptrade_account.raw_activities_payload
    assert_equal synced_at, @snaptrade_account.last_activities_sync
  end

  # A failed fetch is not SnapTrade still syncing: the job would repeat the
  # whole fetch (up to the page cap) only to fail the same way.
  test "a fresh account whose fetch raises is not flagged and queues no background fetch" do
    @provider.stubs(:get_account_activities).raises(Provider::Snaptrade::ApiError.new("hit the page cap"))

    assert_no_enqueued_jobs(only: SnaptradeActivitiesFetchJob) do
      @importer.send(:import_activities, @snaptrade_account)
    end

    assert_not @snaptrade_account.reload.activities_fetch_pending?
  end

  # The liability sign repair only judges history from a fetch that succeeded
  test "a failed activities fetch is recorded, and the next successful one clears it" do
    @provider.stubs(:get_account_activities).raises(Provider::Snaptrade::ApiError.new("hit the page cap"))
    @importer.send(:import_activities, @snaptrade_account)
    assert @snaptrade_account.reload.activities_fetch_failed?

    @provider.stubs(:get_account_activities).returns([])
    @importer.send(:import_activities, @snaptrade_account)
    assert_not @snaptrade_account.reload.activities_fetch_failed?
  end

  private

    # Holdings rows earlier syncs stored for a position, as date => quantity.
    def record_position(security, quantities)
      provider_link = @snaptrade_account.ensure_account_provider!(accounts(:depository))
      quantities.each do |date, qty|
        accounts(:depository).holdings.create!(security: security, date: date, qty: qty, price: 10, amount: qty * 10,
          currency: "USD", account_provider: provider_link)
      end
    end

    # Imports a linked USD account with a stored total of 100, from a listing
    # without a valuation. An error in place of a value makes that fetch fail.
    def import_linked_account(cash:, positions:, category: "DEPOSIT")
      item = snaptrade_items(:configured_item)
      @snaptrade_account.update!(snaptrade_account_id: VALID_ACCOUNT_ID, current_balance: 100, cash_balance: 90, raw_balances_payload: [ { "currency" => { "code" => "USD" }, "cash" => 90 } ])
      @snaptrade_account.ensure_account_provider!(accounts(:depository))
      provider = mock("snaptrade_provider")
      provider.stubs(:list_accounts).returns([ { "id" => VALID_ACCOUNT_ID, "name" => "Savings", "account_category" => category, "balance" => {} } ])
      provider.stubs(get_account_activities: [], get_activities: [], rate_limit_error: nil)
      cash.is_a?(Exception) ? provider.stubs(:get_balances).raises(cash) : provider.stubs(:get_balances).returns([ { "currency" => { "code" => "USD" }, "cash" => cash } ])
      positions.is_a?(Exception) ? provider.stubs(:get_positions).raises(positions) : provider.stubs(:get_positions).returns(positions)

      SnaptradeItem::Importer.new(item, snaptrade_provider: provider).import
    end
end
