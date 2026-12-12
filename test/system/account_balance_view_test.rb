require "application_system_test_case"

# The balance switch is driven by a Stimulus controller, so only a browser
# shows that picking a figure swaps it, keeps it across a reload, and leaves
# the rest of the card where it was.
class AccountBalanceViewTest < ApplicationSystemTestCase
  include EntriesTestHelper

  CURRENT_FIGURE = "[data-balance-view-target='current']".freeze
  PROJECTED_FIGURE = "[data-balance-view-target='projected']".freeze

  setup do
    @account = accounts(:depository)
    create_transaction(account: @account, amount: 200, date: 3.days.from_now.to_date)

    sign_in users(:family_admin)
  end

  test "switches the main figure to the projected balance and back" do
    visit account_url(@account)

    current = I18n.t("UI.account.chart.balance_view.current")
    projected = I18n.t("UI.account.chart.balance_view.projected")

    assert_selector "button[aria-pressed='true']", text: current
    assert_selector CURRENT_FIGURE, text: "$5,000.00"
    assert_no_selector PROJECTED_FIGURE
    chart_top = chart_top_offset

    click_on projected

    assert_selector "button[aria-pressed='true']", text: projected
    assert_selector PROJECTED_FIGURE, text: "$4,800.00"
    assert_no_selector CURRENT_FIGURE
    assert_current_path(/balance_view=projected/)
    assert_equal chart_top, chart_top_offset, "switching figures must not move the chart"

    visit current_url
    assert_selector "button[aria-pressed='true']", text: projected
    assert_selector PROJECTED_FIGURE, text: "$4,800.00"

    click_on current

    assert_selector CURRENT_FIGURE, text: "$5,000.00"
    assert_no_selector PROJECTED_FIGURE
    assert_no_current_path(/balance_view=/)
  end

  private
    def chart_top_offset
      page.evaluate_script("document.getElementById('lineChart').getBoundingClientRect().top")
    end
end
