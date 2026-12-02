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

  test "Escape key and native cancel do not dismiss locked PIN dialog" do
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

    page.driver.browser.navigate.refresh
    assert_selector "[data-pin-lock-target='overlay'][open]"

    # Escape keydown must not dismiss a locked dialog
    page.execute_script("""
      const dialog = document.querySelector('[data-pin-lock-target="overlay"]');
      const event = new KeyboardEvent('keydown', { key: 'Escape', cancelable: true, bubbles: true });
      dialog.dispatchEvent(event);
    """)
    assert_selector "[data-pin-lock-target='overlay'][open]"

    # Native cancel event must not dismiss a locked dialog
    page.execute_script("""
      const dialog = document.querySelector('[data-pin-lock-target="overlay"]');
      const event = new Event('cancel', { cancelable: true, bubbles: true });
      dialog.dispatchEvent(event);
    """)
    assert_selector "[data-pin-lock-target='overlay'][open]"
  end

  test "PIN enabled in another tab locks this tab via storage event" do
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

    # Simulate another tab: clear session auth, write PIN config to localStorage,
    # then dispatch a storage event as the other tab would.
    page.execute_script("""
      sessionStorage.removeItem('sure.pinLock.authenticated');
      localStorage.setItem('sure.pinLock.v1', JSON.stringify({ salt: 'deadbeef', hash: 'deadbeef', iterations: 1000, pin_length: 4 }));
      const event = new StorageEvent('storage', {
        key: 'sure.pinLock.v1',
        newValue: localStorage.getItem('sure.pinLock.v1'),
      });
      window.dispatchEvent(event);
    """)

    assert_selector "[data-pin-lock-target='overlay'][open]"
  end

  test "wrong PIN confirmation does not save and returns to entry step" do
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
    assert_selector "[data-pin-lock-target='overlay'][open]"

    # Wrong confirmation
    within "[data-pin-lock-target='overlay']" do
      fill_in "PIN", with: "5678"
      click_button "Confirm PIN"
    end
    assert_selector "[data-pin-lock-target='overlay'][open]"
    assert_text "That PIN is incorrect."

    # Verify PIN was not saved
    page.driver.browser.navigate.refresh
    assert_selector "[data-pin-lock-target='overlay'][open]"
  end

  test "correct PIN confirmation saves and locks on next visit" do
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
    assert_selector "[data-pin-lock-target='overlay'][open]"

    # Correct confirmation
    within "[data-pin-lock-target='overlay']" do
      fill_in "PIN", with: "1234"
      click_button "Confirm PIN"
    end
    assert_no_selector "[data-pin-lock-target='overlay'][open]"
    assert_text "PIN lock is enabled in this browser."

    # Next visit requires unlock
    page.driver.browser.navigate.refresh
    assert_selector "[data-pin-lock-target='overlay'][open]"
  end
end
