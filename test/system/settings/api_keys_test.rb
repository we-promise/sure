require "application_system_test_case"

class Settings::ApiKeysTest < ApplicationSystemTestCase
  setup do
    @user = users(:family_admin)
    @user.api_keys.destroy_all # Ensure clean state
    login_as @user
  end

  test "should show empty state when user has no API keys" do
    visit settings_api_keys_path

    assert_text "API Keys"
    assert_text "No API keys yet"
    assert_link "New API Key", href: new_settings_api_key_path
  end

  test "should create multiple keys, list them, and revoke one" do
    # Create the first key
    visit settings_api_keys_path
    click_link "New API Key"

    assert_current_path new_settings_api_key_path
    assert_text "Create New API Key"

    fill_in "API Key Name", with: "First Key"
    choose "Read/Write"
    click_button "Save API Key"

    # Newly-created confirmation page shows the plain key
    assert_text "API Key Created Successfully"
    assert_text "First Key"
    api_key_display = find("[data-clipboard-target='source']")
    assert api_key_display.text.length > 30 # Should be a long hex string

    # Back to the list, the first key is shown
    click_link "Continue to API Key Settings"
    assert_current_path settings_api_keys_path
    assert_text "First Key"

    # Create a SECOND key with a different name
    click_link "New API Key"
    fill_in "API Key Name", with: "Second Key"
    choose "Read Only"
    click_button "Save API Key"

    assert_text "API Key Created Successfully"
    click_link "Continue to API Key Settings"

    # Both keys appear in the list
    assert_current_path settings_api_keys_path
    assert_text "First Key"
    assert_text "Second Key"

    # Revoke the first key via the custom confirmation dialog
    within all(".bg-container", text: "First Key").first do
      click_button "Revoke"
    end

    assert_selector "#confirm-dialog", visible: true
    within "#confirm-dialog" do
      click_button "Confirm"
    end
    assert_no_selector "#confirm-dialog"

    # First key gone, second remains
    assert_no_text "First Key"
    assert_text "Second Key"

    assert @user.api_keys.where(name: "First Key").first.revoked?
    refute @user.api_keys.active.where(name: "Second Key").empty?
  end

  test "should create a key limited to chosen areas until a chosen date" do
    visit new_settings_api_key_path
    assert_no_selector :select, "api_key_permissions_transactions"
    assert_no_field "Expiration date"

    fill_in "API Key Name", with: "Importer"
    choose "Custom"
    select "Read/Write", from: "api_key_permissions_transactions"
    select "Custom date", from: "Expiration"
    fill_in "Expiration date", with: 10.days.from_now.to_date
    click_button "Save API Key"

    assert_text "API Key Created Successfully"
    key = @user.api_keys.find_by!(name: "Importer")
    assert_equal %w[transactions:write], key.scopes
    assert_in_delta 10.days.from_now, key.expires_at, 1.day

    click_link "Continue to API Key Settings"
    assert_text "Transactions: Read/Write"
  end

  test "should ignore an invalid custom date after choosing a preset period" do
    visit new_settings_api_key_path

    fill_in "API Key Name", with: "Preset"
    choose "Read Only"
    select "Custom date", from: "Expiration"
    fill_in "Expiration date", with: 1.year.ago.to_date
    select "30 days", from: "Expiration"
    assert_no_field "Expiration date"
    click_button "Save API Key"

    assert_text "API Key Created Successfully"
    assert_in_delta 30.days.from_now, @user.api_keys.find_by!(name: "Preset").expires_at, 1.day
  end

  test "should show API keys in navigation" do
    visit settings_api_keys_path

    within("nav") do
      assert_text "API Keys"
    end
  end
end
