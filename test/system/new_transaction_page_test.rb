require "application_system_test_case"

# The installed app's New transaction shortcut opens /transactions/new as a
# page of its own rather than as a dialog over another page.
class NewTransactionPageTest < ApplicationSystemTestCase
  setup do
    @account = accounts(:depository)
    sign_in users(:family_admin)
  end

  test "saving from the new transaction page leaves the form" do
    visit new_transaction_path

    select_ds("Account", @account)
    fill_in "entry[amount]", with: 4.5
    # The name search re-renders the field, so type the name last.
    find("#entry_name").click
    fill_in "entry_name", with: "Shortcut coffee"
    assert_field "entry_name", with: "Shortcut coffee"
    click_button "Add transaction"

    assert_current_path account_path(@account)
    assert_no_selector "dialog[open] form[action='#{transactions_path}']"
    assert_equal 1, Entry.where(name: "Shortcut coffee").count
  end
end
