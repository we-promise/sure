require "application_system_test_case"

class EquityGrantsTest < ApplicationSystemTestCase
  setup do
    sign_in users(:family_admin)
    @account = accounts(:investment)
    @account.investment.update!(subtype: "stock_plan")
  end

  test "adds a grant with a schedule and edits it" do
    visit account_path(@account)
    click_on "Equity grants"

    click_on "Add grant"
    fill_in "Ticker", with: "ACME"
    fill_in "Grant ID", with: "RS1"
    fill_in "Units granted", with: "100"
    click_on "Save grant"
    assert_text "Grant added"
    assert_text "ACME · RS1"

    find("[aria-label='Add vests to ACME · RS1']").click
    fill_in "First vest date", with: Date.current + 30
    fill_in "Units per vest", with: "25"
    fill_in "Number of vests", with: "4"
    fill_in "Months between vests", with: "3"
    within("dialog") { click_on "Add vests" }
    assert_text "4 vests added."
    assert_selector "[aria-label='Upcoming vests'] tbody tr", count: 4

    find("[aria-label='Edit ACME · RS1']").click
    fill_in "Units granted", with: "90"
    click_on "Save grant"
    assert_text "The vests add up to more than was granted"
  end

  test "a form that can't be saved stays open with what was typed" do
    @account.equity_grants.create!(ticker: "ACME", grant_identifier: "RS1")

    visit account_path(@account, tab: "grants")
    click_on "Add grant"
    fill_in "Ticker", with: "WXYZ"
    fill_in "Grant ID", with: "RS1"
    click_on "Save grant"

    within "dialog" do
      assert_text "has already been taken"
      assert_field "Ticker", with: "WXYZ"
    end
  end
end
