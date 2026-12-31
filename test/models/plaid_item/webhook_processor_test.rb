require "test_helper"

class PlaidItem::WebhookProcessorTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @plaid_item = plaid_items(:one)
  end

  test "syncs the item once its investment transaction history is ready" do
    PlaidItem.any_instance.expects(:sync_later).once

    process_webhook("INVESTMENTS_TRANSACTIONS", "HISTORICAL_UPDATE")
  end

  test "syncs again after a running sync once the investment transaction history is ready" do
    active_sync = @plaid_item.syncs.create!
    active_sync.start!

    assert_enqueued_with job: PlaidFollowUpSyncJob, args: [ @plaid_item, { active_sync_id: active_sync.id } ] do
      process_webhook("INVESTMENTS_TRANSACTIONS", "HISTORICAL_UPDATE")
    end
  end

  test "does not sync the item for an unhandled webhook" do
    PlaidItem.any_instance.expects(:sync_later).never

    process_webhook("INVESTMENTS_TRANSACTIONS", "UNKNOWN_UPDATE")
  end

  private
    def process_webhook(webhook_type, webhook_code)
      PlaidItem::WebhookProcessor.new(
        { webhook_type: webhook_type, webhook_code: webhook_code, item_id: @plaid_item.plaid_id, error: nil }.to_json
      ).process
    end
end
