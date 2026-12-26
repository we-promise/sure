require "test_helper"

class BalanceSheet::SyncStatusMonitorTest < ActiveSupport::TestCase
  setup do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    @family = families(:empty)
    @account = @family.accounts.create!(name: "Checking", balance: 100, currency: @family.currency, accountable: Depository.new)
  end

  test "an account stops syncing when its sync starts and finishes within one second" do
    started_at = Time.current.change(usec: 100_000)

    travel_to started_at, with_usec: true
    sync = @account.syncs.create!
    sync.start!
    assert account_syncing?, "a page rendered mid-sync shows the account as syncing"

    travel_to started_at + 0.15.seconds, with_usec: true
    sync.complete!
    assert_not account_syncing?
  end

  test "works for a family with no sync activity time" do
    @family.update_columns(latest_sync_activity_at: nil)

    assert_not account_syncing?
  end

  private
    # A fresh family each time, as each page load has.
    def account_syncing?
      BalanceSheet::SyncStatusMonitor.new(Family.find(@family.id)).account_syncing?(@account)
    end
end
