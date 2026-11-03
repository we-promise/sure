# frozen_string_literal: true

require "test_helper"

# eToro is on the provider kit's records but keeps its own syncer (see
# EtoroItemSyncerTest), so it takes the record half of the kit's model
# contract rather than ProviderItemLifecycleTests.
class EtoroItem::LifecycleTest < ActiveSupport::TestCase
  include ProviderItemRecordLifecycleTests

  test "lifecycle: a copy-trading account set up on its own is unlinked with the connection" do
    main = etoro_accounts(:main_account)
    copy = main.copy_accounts.create!(
      etoro_item: provider_item, mirror_id: 7, etoro_account_id: "#{main.etoro_account_id}-copy-7",
      name: "eToro copy: trader7", currency: "USD", display_mode: :copies
    )
    _account, link = link_provider_account(copy)

    provider_item.unlink_all!

    assert_not AccountProvider.exists?(link.id)
  end

  private
    def provider_item
      @provider_item ||= etoro_items(:configured_item)
    end

    def other_provider_account
      @other_provider_account ||= lunchflow_accounts(:investment_account)
    end
end
