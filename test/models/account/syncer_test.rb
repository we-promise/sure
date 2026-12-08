require "test_helper"

class Account::SyncerTest < ActiveSupport::TestCase
  test "post-sync auto matches only transfers touching the synced account" do
    account = accounts(:depository)

    account.family.expects(:auto_match_transfers!).with(account: account).once

    Account::Syncer.new(account).perform_post_sync
  end

  test "a cost basis method changed while the sync ran starts another sync once it completes" do
    account = accounts(:investment)
    sync = account.syncs.create!
    Account::MarketDataImporter.any_instance.stubs(:import_all)
    Balance::Materializer.any_instance.stubs(:materialize_balances).with do
      # The form saves the new method while this run is calculating.
      Account.where(id: account.id).update_all(cost_basis_method: "fifo")
      true
    end

    assert_difference -> { account.syncs.count }, 1 do
      sync.perform
    end

    assert sync.reload.completed?
    assert account.syncs.where.not(id: sync.id).sole.pending?
  end

  # Post-sync runs after a failed sync too. The method change is restated by
  # the next sync that completes, so a failure must not queue one: each
  # failure would otherwise queue another.
  test "a failed sync after a cost basis method change starts no further sync" do
    account = accounts(:investment)
    account.syncs.create!(status: "completed", completed_at: 1.hour.ago, data: { "cost_basis_method" => "average" })
    Account.where(id: account.id).update_all(cost_basis_method: "fifo")
    sync = account.syncs.create!
    Account::MarketDataImporter.any_instance.stubs(:import_all)
    Balance::Materializer.any_instance.stubs(:materialize_balances).raises(StandardError, "provider down")

    assert_no_difference -> { account.syncs.count } do
      sync.perform
    end

    assert sync.reload.failed?
  end

  test "an unchanged cost basis method starts no further sync" do
    account = accounts(:investment)
    sync = account.syncs.create!
    Account::MarketDataImporter.any_instance.stubs(:import_all)
    Balance::Materializer.any_instance.stubs(:materialize_balances)

    assert_no_difference -> { account.syncs.count } do
      sync.perform
    end

    assert sync.reload.completed?
  end

  private

    def provider_holding(account, account_provider, date:)
      account.holdings.create!(
        security: securities(:aapl), qty: 1, price: 10, amount: 10, currency: "CHF",
        date: date, account_provider_id: account_provider.id
      )
    end
end
