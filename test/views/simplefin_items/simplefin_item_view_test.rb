require "test_helper"

class SimplefinItemViewTest < ActionView::TestCase
  # Outside the accounts index nothing preloads the latest sync, so each read
  # of the card's sync stats is a query (the link-existing-account stream
  # renders the card this way).
  test "the card reads its own latest sync once when nothing is preloaded" do
    item = SimplefinItem.create!(family: families(:dylan_family), name: "Conn", access_url: "https://example.com/access")
    sfa = item.simplefin_accounts.create!(name: "Checking", account_id: "sf_1", account_type: "depository", currency: "USD", current_balance: 0)
    AccountProvider.create!(account: accounts(:depository), provider: sfa)
    item.syncs.create!(status: "completed", completed_at: Time.current, sync_stats: { "accounts_skipped" => 1 })

    # Counts the card's own reads of its latest sync, the ones it makes through
    # latest_sync_record or latest_sync_stats, not through another model method.
    app_dir = Rails.root.join("app").to_s
    lookups = 0
    count = lambda do |*|
      frames = caller.select { |line| line.start_with?(app_dir) }
      next unless frames.first&.match?(/syncable\.rb:\d+:in .*latest_sync_record'/)

      reader = frames.drop_while { |line| line.match?(/syncable\.rb:\d+:in .*latest_sync_(record|stats)'/) }.first
      lookups += 1 if reader&.include?("_simplefin_item.html.erb")
    end

    ActiveSupport::Notifications.subscribed(count, "sql.active_record") do
      render partial: "simplefin_items/simplefin_item", locals: { simplefin_item: item, visible_accounts: item.accounts }
    end

    assert_equal 1, lookups
    assert_includes rendered, I18n.t("simplefin_items.simplefin_item.accounts_skipped_label", count: 1)
  end
end
