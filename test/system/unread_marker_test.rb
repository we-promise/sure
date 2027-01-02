require "application_system_test_case"

class UnreadMarkerTest < ApplicationSystemTestCase
  include EntriesTestHelper

  test "a list served from a hover prefetch marks its rows read once displayed" do
    user = users(:family_admin)
    user.update_column(:transactions_read_before, 1.hour.ago)
    entry = create_transaction(account: accounts(:depository), external_id: "prefetched", source: "simplefin", name: "Prefetched row")
    # A real prefetch cannot be triggered from Capybara; render the prefetch
    # variant of the response directly instead.
    TransactionsController.any_instance.stubs(:prefetch_request?).returns(true)

    sign_in user
    visit transactions_path
    assert_text "Prefetched row"

    assert_eventually { !user.unread_entries.exists?(id: entry.id) }
  end

  test "opening an unread row hides its dot right away" do
    user = users(:family_admin)
    user.update_column(:transactions_read_before, 1.hour.ago)
    entry = create_transaction(account: accounts(:depository), external_id: "opened-row", source: "simplefin", name: "Opened row")

    sign_in user
    visit transactions_path
    within("##{ActionView::RecordIdentifier.dom_id(entry)}") do
      assert_selector "[data-unread-dot-target=dot]"
      click_link "Opened row"
      assert_no_selector "[data-unread-dot-target=dot]"
    end
  end

  [ false, true ].product([ 390, 1440 ]).each do |compact, width|
    test "mark all as read clears the dot in the #{compact ? 'compact' : 'classic'} list at #{width}px" do
      page.current_window.resize_to(width, 900)
      user = users(:family_admin)
      user.update!(transactions_read_before: 1.hour.ago, preferences: (user.preferences || {}).merge(
        "preview_features_enabled" => true, "transactions_compact" => compact
      ))
      entry = create_transaction(account: accounts(:depository), external_id: "unread", source: "simplefin", name: "Unread row")
      # The current page is marked read on render. Keep unseen rows on page two.
      10.times do |i|
        create_transaction(account: accounts(:depository), external_id: "older-#{i}", source: "simplefin", date: 1.week.ago.to_date)
      end
      sign_in user
      visit transactions_path(per_page: 10)

      selector = "##{ActionView::RecordIdentifier.dom_id(entry)} [data-unread-dot-target=dot]"
      assert_selector selector
      assert user.unread_entries.exists?
      click_on I18n.t("transactions.index.mark_all_read")
      assert_no_selector selector, wait: 15
      assert_text "Unread row"
      assert_not user.reload.unread_entries.exists?
    ensure
      page.current_window.resize_to(1440, 900)
    end
  end

  private
    def assert_eventually(timeout: Capybara.default_max_wait_time)
      deadline = Time.current + timeout
      sleep 0.1 until yield || Time.current > deadline
      assert yield
    end
end
