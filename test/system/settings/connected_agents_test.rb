require "application_system_test_case"

class Settings::ConnectedAgentsTest < ApplicationSystemTestCase
  test "someone finds the address by searching for MCP, and revokes a connection" do
    user = users(:family_admin)
    app = Doorkeeper::Application.create!(name: "Claude", redirect_uri: "https://claude.ai/callback", confidential: false)
    Doorkeeper::AccessToken.create!(application: app, resource_owner_id: user.id, scopes: "read_write", expires_in: 1.year) # pipelock:ignore
    login_as user

    visit settings_profile_path
    fill_in I18n.t("settings.settings_search.placeholder"), with: "MCP", match: :first
    click_link "Connected agents", match: :first
    assert_text "Can read and change everything you can"
    capture "connected-agents"

    click_button "Revoke Claude", enable_aria_label: true
    within("dialog[open]") { click_button "Revoke" }
    assert_text "Connection revoked."
    assert_no_text "Can read and change everything you can"
    capture "connected-agents-none"
  end
end
