require "application_system_test_case"

# The balance switch navigates the account's Turbo frame, so only a browser
# shows that the address bar follows, that the choice survives a reload and a
# new period, and that the rest of the card stays where it was.
class AccountBalanceViewTest < ApplicationSystemTestCase
  include EntriesTestHelper

  setup do
    @account = accounts(:depository)
    create_transaction(account: @account, amount: 200, date: 3.days.from_now.to_date)

    sign_in users(:family_admin)
  end

  test "switches the main figure to the projected balance and back" do
    visit account_url(@account)

    assert_balance_view "current", "$5,000.00"
    chart_top = chart_top_offset

    click_on label("projected")

    assert_balance_view "projected", "$4,800.00"
    assert_current_path(/balance_view=projected/)
    assert_equal chart_top, chart_top_offset, "switching figures must not move the chart"

    visit current_url
    assert_balance_view "projected", "$4,800.00"

    find("button[aria-label^='#{I18n.t("UI.period_picker.aria_label", period: "")}']").click
    find("a[role='menuitemradio'][href*='period=last_90_days']").click

    assert_current_path(/period=last_90_days/)
    assert_balance_view "projected", "$4,800.00"

    click_on label("current")

    assert_balance_view "current", "$5,000.00"
    assert_no_current_path(/balance_view=/)
  end

  private
    def label(key)
      I18n.t("UI.account.chart.balance_view.#{key}")
    end

    def assert_balance_view(key, figure)
      within "##{ActionView::RecordIdentifier.dom_id(@account, :chart)}" do
        assert_selector "a.segmented-control__segment[aria-current='true']", text: label(key)
        assert_selector "p.text-3xl", text: figure
      end
    end

    def chart_top_offset
      page.evaluate_script("document.getElementById('lineChart').getBoundingClientRect().top")
    end
end
