require "application_system_test_case"

# Android Back reaches a page as a close request, the same one Escape makes
# where the browser supports CloseWatcher. A modal <dialog> closes on it
# natively; the phone accounts sheet is a plain element and listens for it.
class MobileAccountsSheetTest < ApplicationSystemTestCase
  SHEET = "[data-app-layout-target='mobileSidebar']".freeze

  setup do
    sign_in users(:family_admin)
    page.driver.browser.manage.window.resize_to(390, 844)
    visit transactions_path
  end

  test "a close request closes the accounts sheet and leaves the page where it was" do
    open_sheet

    page.send_keys(:escape)

    assert_no_selector SHEET
    assert_current_path transactions_path
  end

  test "a sheet closed with its X and opened again still closes on a close request" do
    open_sheet
    within(SHEET) { find("[data-action='app-layout#closeMobileSidebar']").click }
    assert_no_selector SHEET

    open_sheet
    page.send_keys(:escape)

    assert_no_selector SHEET
    assert_current_path transactions_path
  end

  private
    def open_sheet
      find("[data-action='app-layout#openMobileSidebar']").click
      assert_selector SHEET
    end
end
