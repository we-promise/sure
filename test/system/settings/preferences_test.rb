require "application_system_test_case"

class Settings::PreferencesTest < ApplicationSystemTestCase
  setup do
    sign_in @user = users(:family_admin)
    @user.family.update!(timezone: "America/New_York")
  end

  test "finds a time zone by its identifier, saves it and keeps it after reload" do
    visit settings_preferences_path

    trigger = find("button#timezone_trigger")
    container = trigger.ancestor("div.relative", match: :first)
    trigger.click
    container.find("input[type='search']", visible: true).set("Asia/Ho_Chi")
    container.find("[role='listbox'] [role='option'][data-value='Asia/Ho_Chi_Minh']", visible: true).click

    assert_text "(+07:00) Asia/Ho Chi Minh"
    # The form auto-submits; wait for the save before reloading the page.
    page.document.synchronize do
      raise Capybara::ExpectationNotMet unless @user.family.reload.timezone == "Asia/Ho_Chi_Minh"
    end

    visit settings_preferences_path
    assert_selector "button#timezone_trigger", text: "(+07:00) Asia/Ho Chi Minh"
  end

  test "Enter picks the country typed, not an earlier one that only contains its name" do
    visit settings_preferences_path

    trigger = find("button#country_trigger")
    trigger.click
    search = trigger.ancestor("div.relative", match: :first).find("[data-select-target='menu'].opacity-100 input[type='search']")
    search.set("guinea")
    search.send_keys(:enter)

    assert_selector "button#country_trigger", text: /\A\S+ Guinea\z/
  end

  test "a person can turn their own AI off" do
    @user.update!(ai_enabled: true)
    visit settings_preferences_path

    find("label[for='user_ai_enabled']").click

    assert_text "AI Assistant has been disabled."
    assert_current_path settings_preferences_path
    assert_not @user.reload.ai_enabled
  end
end
