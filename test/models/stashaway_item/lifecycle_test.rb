# frozen_string_literal: true

require "test_helper"

# StashAway is on the provider kit's records but keeps its own syncer (see
# StashawayItem::SyncerTest), so it takes the record half of the kit's model
# contract rather than ProviderItemLifecycleTests. Its own unlinking step,
# forgetting where each account's import started, is in StashawayItemTest.
class StashawayItem::LifecycleTest < ActiveSupport::TestCase
  include ProviderItemRecordLifecycleTests

  test "lifecycle: a dry run keeps where each account's import started" do
    stashaway_account = stashaway_accounts(:general)
    link_provider_account(stashaway_account)
    stashaway_account.update!(import_start_date: Date.new(2026, 1, 1), import_base: 100)

    provider_item.unlink_all!(dry_run: true)

    assert_equal Date.new(2026, 1, 1), stashaway_account.reload.import_start_date
  end

  private
    def provider_item
      @provider_item ||= stashaway_items(:connected)
    end

    def other_provider_account
      @other_provider_account ||= lunchflow_accounts(:investment_account)
    end
end
