# frozen_string_literal: true

require "test_helper"

# moomoo is on the provider kit's records but keeps its own syncer (see
# MoomooItem::SyncerTest), so it takes the record half of the kit's model
# contract rather than ProviderItemLifecycleTests.
class MoomooItem::LifecycleTest < ActiveSupport::TestCase
  include ProviderItemRecordLifecycleTests

  test "lifecycle: the connection's provider accounts are the linkable rows, read without their raw history" do
    provider_item.moomoo_accounts.create!(moomoo_account_id: "2222", name: "Futures", currency: "SGD", account_kind: "futures", enable_markets: [ 5 ])

    assert_equal provider_item.linkable_moomoo_accounts.ids.sort, provider_item.provider_accounts.ids.sort
    assert_not provider_item.provider_accounts.first.has_attribute?(:raw_fills_payload)
  end

  private
    def provider_item
      @provider_item ||= moomoo_items(:connected_item)
    end

    def other_provider_account
      @other_provider_account ||= lunchflow_accounts(:investment_account)
    end
end
