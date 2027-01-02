require "application_system_test_case"

class LoanCurrencyTest < ApplicationSystemTestCase
  test "changing the account currency preserves three-decimal loan amounts on save" do
    account = accounts(:loan)
    currency = Money::Currency.new("KWD")
    sign_in users(:family_admin)
    visit account_path(account)
    within_testid("account-menu") do
      find("button").click
      click_link "Edit"
    end

    assert_field "account[currency]", with: "USD"
    select currency.iso_code, from: "account[currency]"

    amounts = { initial_balance: "1234.567", down_payment: "234.567" }
    amounts.each do |field, amount|
      fill_in "account[accountable_attributes][#{field}]", with: amount
    end
    click_button "Update Account"

    assert_no_field "account[currency]"
    account.reload
    assert_equal currency.iso_code, account.currency
    amounts.each do |field, amount|
      assert_equal BigDecimal(amount), account.loan.public_send(field)
    end
  end
end
