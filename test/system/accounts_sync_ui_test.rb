require "application_system_test_case"

class AccountsSyncUiTest < ApplicationSystemTestCase
  setup do
    @user = users(:family_admin)
    # These tests control sync state explicitly; login must not start a new
    # sync when fixtures were loaded before midnight.
    @user.family.update!(auto_sync_on_login: false)
    Sync.incomplete.for_family(@user.family).destroy_all
    # Exercise the previous-day fixture boundary without waiting for midnight.
    @user.family.syncs.update_all(created_at: 1.day.ago)
    sign_in @user
    # Guard against background syncs enqueued during the login flow even when auto_sync_on_login is false
    Sync.incomplete.for_family(@user.family).destroy_all
  end

  teardown do
    Sync.incomplete.destroy_all
  end

  test "idle state shows a plain refresh trigger with no cancel control" do
    visit accounts_path

    within "#accounts-sync-controls" do
      assert_selector "button:not([disabled])[aria-label='#{I18n.t("accounts.index.sync")}']"
      assert_no_text I18n.t("accounts.index.cancel_sync")
    end
  end

  test "the sync summary distinguishes imported and missing posted activity" do
    item = lunchflow_items(:one)
    account = @user.family.accounts.create!(owner: @user, name: "Synthetic checking", balance: 0, currency: "USD", accountable: Depository.new)
    link = item.lunchflow_accounts.first
    AccountProvider.create!(provider: link, account: account)
    account.entries.create!(source: "lunchflow", external_id: "lunchflow_first", name: "Synthetic booking",
      date: "2025-01-03", amount: 10, currency: "USD", entryable: Transaction.new)
    link.update!(raw_transactions_payload: [ { id: "second", date: "2025-01-08", amount: 11, isPending: false } ])

    # The bank snapshot was stored, but processing did not materialize its row.
    # Run the syncer's reporting path and read its persisted result through /accounts.
    item.stubs(:import_latest_lunchflow_data).returns(success: true, transaction_fetch_account_ids: [ link.id ])
    item.stubs(:process_accounts).returns([])
    item.stubs(:schedule_account_syncs).returns([])
    sync = item.syncs.create!(status: "completed", completed_at: Time.current)
    LunchflowItem::Syncer.new(item).perform_sync(sync)

    visit accounts_path
    within "#lunchflow_item_#{item.id}" do
      find("summary", text: I18n.t("provider_sync_summary.title")).click
      within "dl" do
        assert_text account.name
        assert_text I18n.l(Date.new(2025, 1, 3), format: :long)
        assert_text I18n.t("provider_sync_summary.posted_activity.missing", date: I18n.l(Date.new(2025, 1, 8), format: :long))
      end
    end
  end

  test "an in-progress family sync shows a spinner and a matching Cancel sync button" do
    Sync.create!(syncable: @user.family, status: :syncing)

    visit accounts_path

    within "#accounts-sync-controls" do
      # `icon(..., as_button: true, class: "animate-spin")` renders a
      # DS::Button whose icon classes are fully internal to the component —
      # the caller's `class:` lands on the button element itself, not the
      # inner svg. Same visual result for a centered square icon button.
      assert_selector "button.animate-spin[disabled]"
      assert_selector "button", text: I18n.t("accounts.index.cancel_sync")
    end
  end

  test "cancelling a sync shows a flash notice, and the tray centers on the content pane" do
    Sync.create!(syncable: @user.family, status: :syncing)

    visit accounts_path
    within "#accounts-sync-controls" do
      click_on I18n.t("accounts.index.cancel_sync")
    end

    assert_text I18n.t("syncs.cancel.cancelled")

    # The tray is a fixed overlay, positioned by notification_tray_controller.js
    # to center on <main> (the actual content pane next to the sidebar) rather
    # than the full viewport — assert the two centers actually match, not just
    # that the tray exists somewhere on screen.
    tray_rect = page.evaluate_script("document.querySelector('[data-notification-tray-target=\"tray\"]').getBoundingClientRect()")
    main_rect = page.evaluate_script("document.querySelector('#main').getBoundingClientRect()")

    tray_center = tray_rect["left"] + tray_rect["width"] / 2.0
    main_center = main_rect["left"] + main_rect["width"] / 2.0

    assert_in_delta main_center, tray_center, 1.0,
      "expected the tray (center: #{tray_center}) to align with the content pane (center: #{main_center}), not drift to viewport-center"
  end
end
