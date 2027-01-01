require "application_system_test_case"

class BudgetFormTest < ApplicationSystemTestCase
  test "global rollover replaces category toggles in setup" do
    sign_in users(:family_admin)
    visit edit_budget_path(Budget.date_to_param(Date.current))
    assert_equal "false", find("#budget_global_rollover").value
    select "Carry unused budget as one balance", from: "budget_global_rollover"
    fill_in "budget_budgeted_spending", with: "1000"
    click_button "Continue"
    assert_current_path budget_budget_categories_path(Budget.date_to_param(Date.current))
    assert_no_selector "input[name='budget_category[rollover_enabled]']", visible: :all
    assert budgets(:one).reload.global_rollover?
  end

  # Income is optional, so nothing would stop a blanked one from being saved.
  test "switching autosuggest off brings back the amounts it replaced" do
    Budget.any_instance.stubs(:estimated_income).returns(3_000)
    Budget.any_instance.stubs(:estimated_spending).returns(2_000)
    budgets(:one).update!(budgeted_spending: 5_000, expected_income: 7_000)
    sign_in users(:family_admin)
    visit edit_budget_path(Budget.date_to_param(Date.current))

    find("label[for=auto_fill]").click
    assert_field "budget_expected_income", with: "3000.00"
    assert_field "budget_budgeted_spending", with: "2000.00"

    find("label[for=auto_fill]").click
    assert_field "budget_expected_income", with: "7000.00"
    assert_field "budget_budgeted_spending", with: "5000.00"
  end

  test "an amount autosuggest replaces takes its error with it" do
    Budget.any_instance.stubs(:estimated_income).returns(3_000)
    Budget.any_instance.stubs(:estimated_spending).returns(2_000)
    budgets(:one).update!(budgeted_spending: 5_000, expected_income: 7_000)
    sign_in users(:family_admin)
    visit edit_budget_path(Budget.date_to_param(Date.current))

    fill_in "budget_budgeted_spending", with: "100-"
    assert_field "budget_budgeted_spending", valid: false
    find("label[for=auto_fill]").click
    assert_field "budget_budgeted_spending", with: "2000.00", valid: true

    fill_in "budget_expected_income", with: "100-"
    assert_field "budget_expected_income", valid: false
    find("label[for=auto_fill]").click
    assert_field "budget_expected_income", with: "7000.00", valid: true
    # What was typed before is back, and so is its error.
    assert_field "budget_budgeted_spending", with: "100-", valid: false
  end

  # Money fields refuse decimals in a currency that has none.
  test "autosuggest fills whole amounts in a currency without decimals" do
    Budget.any_instance.stubs(:estimated_income).returns(BigDecimal("250000.4"))
    Budget.any_instance.stubs(:estimated_spending).returns(0)
    budgets(:one).update!(currency: "JPY")
    sign_in users(:family_admin)
    visit edit_budget_path(Budget.date_to_param(Date.current))

    find("label[for=auto_fill]").click

    assert_field "budget_expected_income", with: "250000", valid: true
    assert_field "budget_budgeted_spending", with: "0", valid: true
  end
end
