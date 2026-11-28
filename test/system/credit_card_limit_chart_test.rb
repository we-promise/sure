require "application_system_test_case"

# The credit limit line is drawn by the chart's JavaScript, so where it lands
# can only be checked in a browser.
class CreditCardLimitChartTest < ApplicationSystemTestCase
  CHART = "#lineChart[data-controller='time-series-chart']".freeze

  setup do
    sign_in users(:family_admin)
    @account = accounts(:credit_card)
  end

  test "the limit line sits inside the chart, above a balance far below it, with no band" do
    chart_card(charges: [ 300, 233.10 ], limit: 6000)

    line_y, plot_height = reference_line_geometry
    assert line_y >= 0, "the limit line must be inside the plot, not above it (y=#{line_y})"
    assert line_y < plot_height
    assert line_y < trendline_top, "the limit sits above the balance line"
    assert_no_selector "#{CHART} [data-chart-reference='band']", visible: :all
  end

  test "a balance at 80% of the limit tints the band under the limit line" do
    chart_card(charges: [ 3000, 1800 ], limit: 6000)

    assert_selector "#{CHART} [data-chart-reference='band']"
  end

  test "a card without a limit draws no limit line" do
    chart_card(charges: [ 300, 233.10 ], limit: nil)

    assert_no_selector "#{CHART} [data-chart-reference]", visible: :all
  end

  private
    def chart_card(charges:, limit:)
      @account.entries.destroy_all
      charges.each_with_index do |amount, i|
        @account.entries.create!(name: "Purchase", date: Date.current - (20 - i * 10).days, amount: amount,
                                 currency: "USD", entryable: Transaction.new)
      end
      @account.credit_card.update!(credit_limit: limit)
      Balance::Materializer.new(@account, strategy: :forward).materialize_balances
      @account.update!(balance: charges.sum)

      visit account_path(@account)
      assert_selector "#{CHART} svg path"
    end

    def reference_line_geometry
      assert_selector "#{CHART} [data-chart-reference='line']", visible: :all
      page.evaluate_script(<<~JS)
        (() => {
          const line = document.querySelector("#{CHART} [data-chart-reference='line']");
          const svg = line.ownerSVGElement;
          return [Number(line.getAttribute("y1")), svg.getBoundingClientRect().height];
        })()
      JS
    end

    def trendline_top
      page.evaluate_script(<<~JS)
        (() => {
          const path = document.querySelector("#{CHART} svg path[stroke^='url(']");
          const box = path.getBBox();
          return box.y;
        })()
      JS
    end
end
