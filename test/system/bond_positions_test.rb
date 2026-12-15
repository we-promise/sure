require "application_system_test_case"

class BondPositionsTest < ApplicationSystemTestCase
  setup do
    sign_in @user = users(:family_admin)
    @user.update!(
      show_sidebar: false,
      show_ai_sidebar: false,
      preferences: (@user.preferences || {}).merge("preview_features_enabled" => true)
    )
    @account = accounts(:investment)
  end

  test "a product preset fills the form and the bond shows in holdings" do
    open_new_bond_modal

    select "US T-Note (2 years)", from: "Product"

    assert_field "Term (months)", with: "24", readonly: true
    assert_select "Bond type", selected: "Fixed Coupon Bond", disabled: true
    assert_select "Coupon frequency", selected: "Semi-annual", disabled: true
    assert_text "The product sets the bond type, term and coupon frequency."

    fill_in "Purchase date", with: 1.month.ago.to_date
    fill_in "bond_position[amount]", with: 2500
    fill_in "Interest rate (%)", with: 4.2
    click_button "Add bond"

    assert_selector "#notification-tray", text: "Bond added"

    visit account_path(@account, tab: "holdings")
    click_link "US T-Note (2 years)"

    within "#drawer" do
      assert_text "Current book value"
      find("summary", text: /\Adetails\z/i).click
      fill_in "bond_position[amount]", with: 3000
      click_button "Update bond"
    end

    assert_selector "#notification-tray", text: "Bond updated"
    assert_equal 3000.to_d, @account.bond_positions.sole.amount
  end

  test "a zero-coupon bill pays at maturity and custom terms unlock the fields" do
    open_new_bond_modal

    select "Zero-Coupon Bill", from: "Bond type"
    assert_select "Coupon frequency", selected: "At maturity", disabled: true

    select "US T-Note (2 years)", from: "Product"
    select "Custom / no preset", from: "Product"

    assert_select "Bond type", disabled: false
    assert_field "Term (months)", readonly: false
  end

  private
    def open_new_bond_modal
      visit account_path(@account)
      click_on "New"
      click_on "New bond"
      assert_text "Add bond to #{@account.name}"
    end
end
