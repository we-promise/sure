require "application_system_test_case"

class SimplefinVerifiedRelinkTest < ApplicationSystemTestCase
  test "a refused activity source change explains why inside the open dialog" do
    user = users(:family_admin)
    account = user.family.accounts.create!(name: "Brokerage", balance: 100, currency: "USD", accountable: Investment.new)
    item = user.family.simplefin_items.create!(name: "Original", access_url: "https://example.invalid/original")
    other = user.family.simplefin_items.create!(name: "Other", access_url: "https://example.invalid/other")
    source, candidate = [ item, other ].map do |connection|
      connection.simplefin_accounts.create!(name: connection.name, account_type: "investment", currency: "USD", current_balance: 100)
    end
    link = AccountProvider.create!(account: account, provider: source)
    account.update!(verified_investment_snapshot_date: Date.current)

    sign_in user
    visit accounts_path
    page.execute_script("document.querySelector('turbo-frame#modal').src = arguments[0]", select_existing_account_simplefin_items_path(account_id: account.id))
    within "turbo-frame#modal dialog:modal" do
      find("input[value='#{candidate.id}']").click
      click_button I18n.t("simplefin_items.select_existing_account.link_account")
      assert_selector "#simplefin-relink-error [role='alert']", text: I18n.t("verified_investment_snapshot.relink_refused"), visible: true
    end
    assert_equal source.id, link.reload.provider_id
  end
end
