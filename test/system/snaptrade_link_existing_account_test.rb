require "application_system_test_case"

class SnaptradeLinkExistingAccountTest < ApplicationSystemTestCase
  test "linking an account from the accounts list opens the account" do
    sign_in users(:family_admin)
    account = accounts(:investment)
    snaptrade_account = snaptrade_accounts(:fidelity_401k)

    visit accounts_path
    # Stands in for the account menu's "Link with provider" > SnapTrade links, which load this page in the modal.
    page.execute_script("document.querySelector('turbo-frame#modal').src = arguments[0]", select_existing_account_snaptrade_items_path(account_id: account.id))
    within("dialog") { find("form", text: snaptrade_account.name).click_button("Link") }

    assert_current_path account_path(account)
    assert_equal account, snaptrade_account.reload.current_account
  end
end
