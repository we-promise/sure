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
    type_name "Shortcut coffee"
    click_button "Add transaction"

    assert_current_path account_path(@account)
    assert_no_selector "dialog[open] form[action='#{transactions_path}']"
    assert_equal 1, Entry.where(name: "Shortcut coffee").count
  end

  private
    # Typing in the name field starts a name search whose results re-render the
    # field, so wait for the search for the full name to finish first.
    def type_name(name)
      page.execute_script(<<~JS, name)
        const name = arguments[0];
        const originalFetch = window.fetch;
        window.fetch = (url, init) => {
          const requestUrl = new URL(url, window.location.href);
          if (requestUrl.pathname === "/transactions/name_suggestions" && requestUrl.searchParams.get("q") === name) {
            document.documentElement.dataset.nameSearchCallback = requestUrl.searchParams.get("callback_id");
          }
          return originalFetch(url, init);
        };
      JS
      fill_in "entry_name", with: name
      assert_selector "html[data-name-search-callback]"
      callback_id = find("html")["data-name-search-callback"]
      assert_selector "[data-hw-combobox-target='endOfOptionsStream'][data-callback-id='#{callback_id}']", visible: :all
      assert_field "entry_name", with: name
    end
end
