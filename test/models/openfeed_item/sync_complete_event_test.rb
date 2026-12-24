# frozen_string_literal: true

require "test_helper"

class OpenfeedItem::SyncCompleteEventTest < ActiveSupport::TestCase
  test "a finished sync refreshes the linked accounts and the family" do
    item = openfeed_items(:one)
    AccountProvider.create!(account: accounts(:depository), provider: openfeed_accounts(:everyday))
    Account.any_instance.expects(:broadcast_sync_complete).once
    item.family.expects(:broadcast_sync_complete).once

    item.broadcast_sync_complete
  end
end
