require "application_system_test_case"

# Android Back reaches a page as a close request on the newest CloseWatcher,
# the same request Escape makes on desktop Chrome. A modal <dialog> closes on
# it natively; the phone accounts sheet is a plain element and keeps a
# watcher of its own while it is open.
class MobileAccountsSheetTest < ApplicationSystemTestCase
  SHEET = "[data-app-layout-target='mobileSidebar']".freeze

  setup do
    sign_in users(:family_admin)
    page.driver.browser.manage.window.resize_to(390, 844)
    visit transactions_path
    record_close_watchers
  end

  test "a close request closes the accounts sheet and leaves the page where it was" do
    skip_without_close_watcher
    open_sheet

    page.execute_script("window.closeWatchers.at(-1).requestClose()")

    assert_no_selector SHEET
    assert_current_path transactions_path
  end

  test "Escape closes the accounts sheet" do
    skip_without_close_watcher
    open_sheet

    page.send_keys(:escape)

    assert_no_selector SHEET
    assert_current_path transactions_path
  end

  test "closing the sheet with its X releases its watcher" do
    skip_without_close_watcher
    open_sheet
    within(SHEET) { find("[data-action='app-layout#closeMobileSidebar']").click }

    assert_no_selector SHEET
    assert_equal [ true ], page.evaluate_script("window.closeWatchers.map((watcher) => watcher.destroyed)")

    open_sheet
    assert_equal 2, page.evaluate_script("window.closeWatchers.length"), "a reopened sheet gets a new watcher"
    page.execute_script("window.closeWatchers.at(-1).requestClose()")
    assert_no_selector SHEET
  end

  test "Back after opening an account from the sheet returns to the page with the sheet closed" do
    page.execute_script("document.getElementById('main').dataset.leftFrom = 'transactions'")
    open_sheet
    account = accounts(:depository)
    # Groups in the sheet may be collapsed; a script click follows the link
    # through Turbo all the same.
    page.execute_script("document.querySelector(\"#{SHEET} a[href='#{account_path(account)}']\").click()")
    assert_current_path account_path(account)

    page.go_back

    assert_selector "#main[data-left-from='transactions']", visible: :all
    assert_no_selector SHEET
  end

  test "a morph refresh that hides the sheet releases its watcher" do
    skip_without_close_watcher
    page.execute_script("document.getElementById('main').dataset.beforeMorph = 'yes'")
    open_sheet

    # What a Turbo broadcast refresh calls: a morph that skips the snapshot
    # cache, so turbo:before-cache does not fire.
    page.execute_script("Turbo.session.refresh(document.baseURI)")

    assert_no_selector SHEET
    assert_no_selector "#main[data-before-morph]", visible: :all
    assert_equal [ true ], page.evaluate_script("window.closeWatchers.map((watcher) => watcher.destroyed)")
  end

  private
    # Browsers without CloseWatcher leave the sheet with only its X.
    def skip_without_close_watcher
      skip "needs CloseWatcher" unless page.evaluate_script("typeof CloseWatcher === 'function'")
    end

    def open_sheet
      find("[data-action='app-layout#openMobileSidebar']").click
      assert_selector SHEET
    end

    # Records each watcher the page creates, and whether it was destroyed.
    def record_close_watchers
      page.execute_script(<<~JS)
        window.closeWatchers = []
        if (window.CloseWatcher) window.CloseWatcher = class extends window.CloseWatcher {
          constructor(...args) {
            super(...args)
            this.destroyed = false
            window.closeWatchers.push(this)
          }

          destroy() {
            this.destroyed = true
            super.destroy()
          }
        }
      JS
    end
end
