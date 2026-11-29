require "application_system_test_case"

class PinLockTest < ApplicationSystemTestCase
  test "PIN lock is configured in Appearance and requested once per tab session" do
    sign_in users(:family_admin)
    visit transactions_path
    page.execute_script("localStorage.removeItem('sure.pinLock.v1'); sessionStorage.removeItem('sure.pinLock.authenticated')")
    page.driver.browser.navigate.refresh
    visit settings_appearance_path

    assert_selector "h2", text: "PIN lock"
    assert_button "Enable PIN lock"

    click_button "Enable PIN lock"
    within "[data-pin-lock-target='overlay']" do
      fill_in "PIN", with: "1234"
      click_button "Enable PIN lock"
    end
    assert_no_selector "[data-pin-lock-target='overlay']:not(.hidden)"
    assert_text "PIN lock is enabled in this browser."

    page.driver.browser.navigate.refresh
    assert_no_selector "[data-pin-lock-target='overlay']:not(.hidden)"

    page.execute_script("sessionStorage.removeItem('sure.pinLock.authenticated')")
    page.driver.browser.navigate.refresh
    assert_selector "[data-pin-lock-target='overlay']:not(.hidden)"

    within "[data-pin-lock-target='overlay']" do
      fill_in "PIN", with: "1234"
      click_button "Unlock"
    end
    assert_no_selector "[data-pin-lock-target='overlay']:not(.hidden)"

    visit transactions_path
    assert_no_selector "[data-pin-lock-target='overlay']:not(.hidden)"
  end
end
