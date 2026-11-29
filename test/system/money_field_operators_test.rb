require "application_system_test_case"

# The +/−/×/÷ row under a money field belongs to that field: it opens from
# its calculator button and shows only while focus is inside that field, not
# while another field of the same form or DS::Dialog section has it.
class MoneyFieldOperatorsTest < ApplicationSystemTestCase
  OPERATOR_ROW = "button[aria-label='Add']".freeze

  setup do
    sign_in @user = users(:family_admin)
    @user.update!(show_sidebar: false, show_ai_sidebar: false)
    visit new_transaction_url
    execute_script("window.localStorage.setItem('moneyField.calculatorOpen', 'true')")
  end

  test "the operator row shows for the transaction drawer's amount, not its name" do
    entry = transactions(:one).entry

    visit transactions_url
    page.execute_script <<~JS
      document.querySelector("turbo-frame#drawer").src = "#{transaction_url(entry)}"
    JS

    within "turbo-frame#drawer" do
      find_field("entry[name]").click
      assert_no_selector OPERATOR_ROW

      find_field("entry[amount]").click
      assert_selector OPERATOR_ROW

      find_field("entry[name]").click
      assert_no_selector OPERATOR_ROW
    end
  end

  test "the operator row stays reachable by Tab from the new transaction's amount" do
    visit new_transaction_url

    fill_in "Description", with: "Groceries"
    assert_no_selector OPERATOR_ROW

    find_field("entry[amount]").click
    assert_selector OPERATOR_ROW

    # Amount → calculator button → currency select → first operator button.
    find_field("entry[amount]").send_keys(:tab)
    assert_selector "button[aria-label='Hide calculator']:focus"
    page.driver.browser.action.send_keys(:tab).perform
    page.driver.browser.action.send_keys(:tab).perform
    assert_selector "#{OPERATOR_ROW}:focus"

    fill_in "Description", with: "Groceries"
    assert_no_selector OPERATOR_ROW
  end
end
