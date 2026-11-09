# frozen_string_literal: true

require "test_helper"
require_relative "../../support/tricount_test_helper"

# Tricount is on the provider kit's records but keeps its own syncer (see
# TricountItem::SyncerTest), so it takes the record half of the kit's model
# contract rather than ProviderItemLifecycleTests.
class TricountItem::LifecycleTest < ActiveSupport::TestCase
  include TricountTestHelper
  include ProviderItemRecordLifecycleTests

  test "lifecycle: unlinking retains the imported data, the only disposition Tricount supports" do
    assert_equal [ ProviderDisconnectable::RETAIN ], provider_item.supported_dispositions
    assert_raises(ArgumentError) { provider_item.disposition!(ProviderDisconnectable::DISCARD) }
  end

  private
    def provider_item
      @provider_item ||= families(:dylan_family).tricount_items.create!(name: "Tricount", sharing_tokens: SHARING_TOKEN).tap do |item|
        item.tricount_accounts.new.upsert_from_tricount!(tricount_registry)
      end
    end

    def other_provider_account
      @other_provider_account ||= lunchflow_accounts(:investment_account)
    end
end
