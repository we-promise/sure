require "application_system_test_case"

class GocardlessTest < ApplicationSystemTestCase
  setup do
    @item = families(:dylan_family).gocardless_items.create!(name: "Test bank", secret_id: "test-id", secret_key: "test-key")
    Provider::Gocardless.any_instance.stubs(:get_institutions).returns([
      { id: "TEST_BANK", name: "Test Bank", bic: "TESTGB", transaction_total_days: 730 },
      { id: "SECOND_BANK", name: "Second Bank", bic: "SECONDGB", transaction_total_days: 90 }
    ])
    sign_in users(:family_admin)
  end

  test "bank picker displays and searches institutions" do
    visit new_gocardless_item_path
    assert_text "Test Bank"
    assert_text "Second Bank"
    find('input[data-bank-search-target="input"]').set("TESTGB")
    assert_text "Test Bank"
    assert_no_text "Second Bank"
    page.save_screenshot(Rails.root.join("tmp/screenshots/gocardless-bank-picker.png"))
  end

  test "changing country refreshes the bank picker through Stimulus" do
    Provider::Gocardless.any_instance.stubs(:get_institutions).with(country: "IE").returns([
      { id: "IRISH_BANK", name: "Irish Test Bank", bic: "TESTIE", transaction_total_days: 90 }
    ])
    visit new_gocardless_item_path
    assert_text "Second Bank"
    find("select[name=country]").select("Ireland")
    within("dialog[open]", text: "Irish Test Bank") do
      assert_text "Irish Test Bank"
      assert_no_text "Second Bank"
    end
  end

  test "shared account setup imports the selected bank account" do
    @item.update!(requisition_id: "test-requisition")
    account = @item.gocardless_accounts.create!(name: "Test Current", account_id: "test-current", currency: "GBP", current_balance: 42, account_type: "CACC")
    visit setup_accounts_gocardless_item_path(@item)
    assert_text "Test Current"
    page.save_screenshot(Rails.root.join("tmp/screenshots/gocardless-account-setup.png"))
    click_button "Create Accounts"
    assert_current_path accounts_path
    assert_text "Test Current"
    assert_equal "Depository", account.reload.account.accountable_type
    assert_equal 42, account.account.balance
  end
end
