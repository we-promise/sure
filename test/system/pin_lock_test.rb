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
    assert_no_selector "[data-pin-lock-target='overlay'][open]"
    assert_text "PIN lock is enabled in this browser."

    page.driver.browser.navigate.refresh
    assert_no_selector "[data-pin-lock-target='overlay'][open]"

    page.execute_script("sessionStorage.removeItem('sure.pinLock.authenticated')")
    page.driver.browser.navigate.refresh
    assert_selector "[data-pin-lock-target='overlay'][open]"

    within "[data-pin-lock-target='overlay']" do
      fill_in "PIN", with: "1234"
      click_button "Unlock"
    end
    assert_no_selector "[data-pin-lock-target='overlay'][open]"

    visit transactions_path
    assert_no_selector "[data-pin-lock-target='overlay'][open]"
  end

  test "incorrect PIN shows error and does not unlock" do
    sign_in users(:family_admin)
    visit transactions_path
    page.execute_script("localStorage.removeItem('sure.pinLock.v1'); sessionStorage.removeItem('sure.pinLock.authenticated')")
    page.driver.browser.navigate.refresh
    visit settings_appearance_path

    click_button "Enable PIN lock"
    within "[data-pin-lock-target='overlay']" do
      fill_in "PIN", with: "1234"
      click_button "Enable PIN lock"
    end
    assert_no_selector "[data-pin-lock-target='overlay'][open]"

    page.driver.browser.navigate.refresh
    assert_selector "[data-pin-lock-target='overlay'][open]"

    within "[data-pin-lock-target='overlay']" do
      fill_in "PIN", with: "0000"
      click_button "Unlock"
    end
    assert_selector "[data-pin-lock-target='overlay'][open]"
    assert_text "That PIN is incorrect."
  end

  test "five incorrect PIN attempts trigger 30 second lockout" do
    sign_in users(:family_admin)
    visit transactions_path
    page.execute_script("localStorage.removeItem('sure.pinLock.v1'); sessionStorage.removeItem('sure.pinLock.authenticated')")
    page.driver.browser.navigate.refresh
    visit settings_appearance_path

    click_button "Enable PIN lock"
    within "[data-pin-lock-target='overlay']" do
      fill_in "PIN", with: "1234"
      click_button "Enable PIN lock"
    end
    assert_no_selector "[data-pin-lock-target='overlay'][open]"

    page.driver.browser.navigate.refresh
    assert_selector "[data-pin-lock-target='overlay'][open]"

    5.times do
      within "[data-pin-lock-target='overlay']" do
        fill_in "PIN", with: "0000"
        click_button "Unlock"
      end
    end

    assert_selector "[data-pin-lock-target='overlay'][open]"
    assert_text "Too many attempts. Try again in 30 seconds."
  end

  test "disable requires current PIN and wrong PIN does not disable" do
    sign_in users(:family_admin)
    visit transactions_path
    page.execute_script("localStorage.removeItem('sure.pinLock.v1'); sessionStorage.removeItem('sure.pinLock.authenticated')")
    page.driver.browser.navigate.refresh
    visit settings_appearance_path

    click_button "Enable PIN lock"
    within "[data-pin-lock-target='overlay']" do
      fill_in "PIN", with: "1234"
      click_button "Enable PIN lock"
    end
    assert_no_selector "[data-pin-lock-target='overlay'][open]"
    assert_text "PIN lock is enabled in this browser."

    click_button "Disable PIN lock"
    within "[data-pin-lock-target='overlay']" do
      fill_in "PIN", with: "0000"
      click_button "Disable PIN lock"
    end
    assert_selector "[data-pin-lock-target='overlay'][open]"
    assert_text "That PIN is incorrect."

    within "[data-pin-lock-target='overlay']" do
      fill_in "PIN", with: "1234"
      click_button "Disable PIN lock"
    end
    assert_no_selector "[data-pin-lock-target='overlay'][open]"
    assert_text "PIN lock is not enabled in this browser."
  end
end
