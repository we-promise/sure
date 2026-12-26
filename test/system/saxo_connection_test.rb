require "application_system_test_case"

class SaxoConnectionTest < ApplicationSystemTestCase
  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    Setting.saxo_app_key = "test-key"
    Setting.saxo_app_secret = "test-secret"
    login_as @user
  end

  test "preview connection form starts authorization without bank credential fields" do
    visit connect_form_settings_providers_path(provider_key: "saxo")
    assert_text I18n.t("saxo_items.description")
    assert_button I18n.t("saxo_items.connect")
    assert_no_field "login"
    assert_no_field "password"
  end

  test "an investment account can start a Saxo connection" do
    visit accounts_url
    click_on I18n.t("accounts.index.new_account")
    assert_selector "turbo-frame#modal[complete]", visible: :all
    click_link Investment.singular_display_name
    assert_selector "turbo-frame#modal[complete]", visible: :all
    click_link I18n.t("accounts.new.method_selector.link_with_provider", provider: "Saxo Bank")

    assert_selector "dialog:modal", text: I18n.t("saxo_items.description")
    assert_selector "dialog:modal", text: I18n.t("saxo_items.market_data_setup")
    assert_selector "dialog:modal form[action='#{saxo_items_path}'][method='post'][data-turbo='false']"
    assert_button I18n.t("saxo_items.connect")
  end

  test "an expired connection offers reconnection in provider settings" do
    item = @user.family.saxo_items.create!(status: :requires_update)

    visit settings_providers_path
    find("summary", text: "Saxo Bank").click

    within "#saxo-providers-panel" do
      assert_text I18n.t("saxo_items.reconnect_required")
      assert_selector "form[action='#{reconnect_saxo_item_path(item)}'][data-turbo='false']"
      assert_button I18n.t("saxo_items.reconnect")
    end
  end

  test "discovered accounts are set up from the connection card as PEA investment accounts" do
    item = @user.family.saxo_items.create!(refresh_token: "refresh")
    provider_account = item.saxo_accounts.create!(account_id: "123", name: "Saxo PEA", account_type: "PEA", currency: "EUR")
    Provider::Saxo.any_instance.stubs(:accounts).returns([
      { "AccountId" => "123", "AccountKey" => "key", "ClientKey" => "client", "Currency" => "EUR", "AccountSubType" => "PEA", "DisplayName" => "Saxo PEA" }
    ])
    SaxoItem.any_instance.stubs(:sync_later)

    visit accounts_url
    within("##{ActionView::RecordIdentifier.dom_id(item)}") { click_link I18n.t("saxo_items.saxo_item.setup_action") }
    within "dialog:modal" do
      assert_text "Saxo PEA"
      click_button I18n.t("saxo_items.setup_accounts.create_accounts")
    end

    # The accounts page is redrawn behind the closing dialog: give the notice time to show.
    assert_text I18n.t("saxo_items.complete_account_setup.success", count: 1), wait: 15
    assert_equal "pea", provider_account.reload.account.investment.subtype
  end

  test "a failed authorization shows a recoverable error" do
    visit callback_saxo_items_path(state: "invalid", error: "access_denied")
    assert_text I18n.t("saxo_items.authorization_failed")
  end
end
