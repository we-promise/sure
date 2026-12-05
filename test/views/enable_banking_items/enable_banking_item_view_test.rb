require "test_helper"

class EnableBankingItemViewTest < ActionView::TestCase
  # Outside the accounts index nothing preloads the latest sync, so each read
  # of it is a query (the link-existing-account stream renders the card this way).
  test "the card reads its own latest sync once when nothing is preloaded" do
    item = EnableBankingItem.create!(family: families(:dylan_family), name: "EB", country_code: "FI", application_id: "app", client_certificate: "cert")
    item.syncs.create!(status: "failed", error: "The bank refused the session", sync_stats: { "total_accounts" => 1 })

    # Counts the card's own reads of its latest sync, the ones it makes through
    # latest_sync_record or latest_sync_stats, not through another model method.
    app_dir = Rails.root.join("app").to_s
    lookups = 0
    count = lambda do |*|
      frames = caller.select { |line| line.start_with?(app_dir) }
      next unless frames.first&.match?(/syncable\.rb:\d+:in .*latest_sync_record'/)

      reader = frames.drop_while { |line| line.match?(/syncable\.rb:\d+:in .*latest_sync_(record|stats)'/) }.first
      lookups += 1 if reader&.include?("_enable_banking_item.html.erb")
    end

    ActiveSupport::Notifications.subscribed(count, "sql.active_record") do
      render partial: "enable_banking_items/enable_banking_item", locals: { enable_banking_item: item, visible_accounts: [] }
    end

    assert_equal 1, lookups
    assert_includes rendered, I18n.t("provider_sync_summary.health.errors", count: 1)
  end
end
