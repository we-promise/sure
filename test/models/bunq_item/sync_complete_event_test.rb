# frozen_string_literal: true

require "test_helper"
require "turbo/broadcastable/test_helper"

class BunqItem::SyncCompleteEventTest < ActiveSupport::TestCase
  include Turbo::Broadcastable::TestHelper

  setup do
    @item = bunq_items(:one)
  end

  # Syncable#sync_broadcaster resolves `self.class::SyncCompleteEvent`; without
  # this class every bunq sync ended in
  # `uninitialized constant BunqItem::SyncCompleteEvent`.
  test "a sync completion sends the family toast" do
    streams = capture_turbo_stream_broadcasts(@item.family) do
      BunqItem::SyncCompleteEvent.new(@item).broadcast
    end

    targets = streams.map { |stream| stream["target"] }
    assert_includes targets, "sync-toast"
  end

  test "a broken broadcast is logged, not raised" do
    @item.family.stubs(:broadcast_sync_complete).raises(StandardError, "boom")

    assert_nothing_raised { BunqItem::SyncCompleteEvent.new(@item).broadcast }
  end
end
