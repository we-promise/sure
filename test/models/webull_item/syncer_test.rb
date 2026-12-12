# frozen_string_literal: true

require "test_helper"

class WebullItem::SyncerTest < ActiveSupport::TestCase
  setup do
    @webull_item = webull_items(:one)
    @syncer = WebullItem::Syncer.new(@webull_item)
    Sentry.stubs(:capture_exception)
  end

  test "a pending approval tells the user to approve it in the Webull app" do
    @webull_item.expects(:import_latest_webull_data)
                .raises(Provider::Webull::AuthorizationPendingError.new(I18n.t("webull_items.errors.approval_pending"), :approval_pending))

    error = assert_raises(WebullItem::Syncer::SafeSyncError) { @syncer.perform_sync(recording_sync) }

    assert_equal I18n.t("webull_items.errors.approval_pending"), error.message
  end

  test "rejected credentials report invalid credentials" do
    @webull_item.expects(:import_latest_webull_data)
                .raises(Provider::Webull::AuthenticationError.new("rejected", :unauthorized))

    error = assert_raises(WebullItem::Syncer::SafeSyncError) { @syncer.perform_sync(recording_sync) }

    assert_equal I18n.t("webull_items.syncer.credentials_invalid"), error.message
  end

  private

    def recording_sync
      Class.new do
        attr_accessor :sync_stats, :status_text
        attr_reader :window_start_date, :window_end_date

        def initialize
          @sync_stats = {}
        end

        def update!(attributes)
          self.sync_stats = attributes[:sync_stats] if attributes.key?(:sync_stats)
          self.status_text = attributes[:status_text] if attributes.key?(:status_text)
        end
      end.new
    end
end
