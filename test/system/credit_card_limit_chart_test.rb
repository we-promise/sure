require "application_system_test_case"

# The credit limit line is drawn by the chart's JavaScript, so where it lands
# can only be checked in a browser.
class CreditCardLimitChartTest < ApplicationSystemTestCase
  CHART = "#lineChart[data-controller='time-series-chart']".freeze
  LEGEND = "ul[aria-label='#{I18n.t("UI.account.chart.credit_card.legend")}']".freeze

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

    line_y, = reference_line_geometry
    band_y, band_height = band_geometry
    assert_in_delta line_y, band_y, 1, "the band's top edge is the limit line"
    assert band_height.positive?
    band_fill, line_stroke = page.evaluate_script(<<~JS)
      (() => {
        const band = document.querySelector("#{CHART} [data-chart-reference='band']");
        const line = document.querySelector("#{CHART} [data-chart-reference='line']");
        return [getComputedStyle(band).fill, getComputedStyle(line).stroke];
      })()
    JS
    assert_equal line_stroke, band_fill, "the band takes the limit line's colour"
  end

  # The y-domain holds the limit but not the 80% threshold, so a balance that
  # stays close to the limit for the whole period puts the threshold below the plot.
  test "a band whose threshold falls below the plot stops at the plot's bottom edge" do
    chart_card(charges: [ 5500, 100 ], limit: 6000, days_ago: 200)

    line_y, plot_height = reference_line_geometry
    band_y, band_height = band_geometry
    assert_in_delta line_y, band_y, 1, "the band's top edge is the limit line"
    assert band_height.positive?
    assert band_y + band_height <= plot_height + 1, "the band must end inside the plot (bottom=#{band_y + band_height}, plot=#{plot_height})"
  end

  test "a balance at the limit meets the limit line" do
    chart_card(charges: [ 3000, 3000 ], limit: 6000)

    line_y, = reference_line_geometry
    assert_in_delta line_y, trendline_top, 1
  end

  test "the legend swatch tints its fill like the band and borders it like the line" do
    chart_card(charges: [ 3000, 1800 ], limit: 6000)

    assert_selector "#{CHART} [data-chart-reference='band']"
    swatch = page.evaluate_script(<<~JS)
      (() => {
        const band = document.querySelector("#{CHART} [data-chart-reference='band']");
        const line = document.querySelector("#{CHART} [data-chart-reference='line']");
        const swatch = getComputedStyle(document.querySelector("#{LEGEND} li:last-child span"));
        return {
          opacity: swatch.opacity, border: swatch.borderTopColor, background: swatch.backgroundColor,
          stroke: getComputedStyle(line).stroke, bandOpacity: getComputedStyle(band).opacity
        };
      })()
    JS
    assert_equal "1", swatch["opacity"], "the swatch's border is at full strength"
    assert_equal swatch["stroke"], swatch["border"]
    assert_in_delta swatch["bandOpacity"].to_f, colour_alpha(swatch["background"]), 0.01
  end

  # Flatness is the balance's own: an unchanged balance reads as a hairline
  # whether or not a limit is drawn, and the limit still joins the y-domain.
  test "an unchanged balance under a limit stays a hairline, with the limit on the chart" do
    chart_card(charges: [ 500 ], limit: 6000, days_ago: 200)

    assert_equal "0.4", trendline_attribute("stroke-opacity")
    line_y, plot_height = reference_line_geometry
    assert line_y.between?(0, plot_height), "the limit line must be inside the plot (y=#{line_y})"
    assert line_y < trendline_top, "the limit sits above the balance line"
  end

  test "the chart builds its y-scale once per draw" do
    chart_card(charges: [ 3000, 1800 ], limit: 6000)

    same_scale, top_before, top_after = page.evaluate_script(<<~JS)
      (() => {
        const element = document.querySelector("#{CHART}");
        const chart = window.Stimulus.getControllerForElementAndIdentifier(element, "time-series-chart");
        const same = chart._d3YScale === chart._d3YScale;
        const before = chart._d3YScale.domain()[1];
        chart.dataValue = { ...chart.dataValue, reference_line: { ...chart.dataValue.reference_line, value: 60000 } };
        chart._reinstall();
        return [same, before, chart._d3YScale.domain()[1]];
      })()
    JS
    assert same_scale, "one draw reads one y-scale"
    assert top_after > top_before, "a redraw builds a new y-scale (#{top_before} -> #{top_after})"
  end

  test "a draw builds its own y-scale without a teardown first" do
    chart_card(charges: [ 3000, 1800 ], limit: 6000)

    top_before, top_after = page.evaluate_script(<<~JS)
      (() => {
        const element = document.querySelector("#{CHART}");
        const chart = window.Stimulus.getControllerForElementAndIdentifier(element, "time-series-chart");
        const before = chart._d3YScale.domain()[1];
        chart.dataValue = { ...chart.dataValue, reference_line: { ...chart.dataValue.reference_line, value: 60000 } };
        chart._draw();
        return [before, chart._d3YScale.domain()[1]];
      })()
    JS
    assert top_after > top_before, "the draw built a new y-scale (#{top_before} -> #{top_after})"
  end

  test "a card without a limit draws no limit line" do
    chart_card(charges: [ 300, 233.10 ], limit: nil)

    assert_no_selector "#{CHART} [data-chart-reference]", visible: :all
  end

  private
    def chart_card(charges:, limit:, days_ago: 20)
      @account.entries.destroy_all
      charges.each_with_index do |amount, i|
        @account.entries.create!(name: "Purchase", date: Date.current - (days_ago - i * 10).days, amount: amount,
                                 currency: "USD", entryable: Transaction.new)
      end
      @account.credit_card.update!(credit_limit: limit)
      Balance::Materializer.new(@account, strategy: :forward).materialize_balances
      @account.update!(balance: charges.sum)

      visit account_path(@account)
      assert_selector "#{CHART} svg path"
    end

    # The line's y is in the plot group's coordinates, so it is checked against
    # the plot's own height, not the svg's, which adds the top and bottom margins.
    def reference_line_geometry
      assert_selector "#{CHART} [data-chart-reference='line']", visible: :all
      page.evaluate_script(<<~JS)
        (() => {
          const line = document.querySelector("#{CHART} [data-chart-reference='line']");
          const chart = window.Stimulus.getControllerForElementAndIdentifier(line.closest("#{CHART}"), "time-series-chart");
          return [Number(line.getAttribute("y1")), chart._d3ContainerHeight];
        })()
      JS
    end

    def band_geometry
      page.evaluate_script(<<~JS)
        (() => {
          const band = document.querySelector("#{CHART} [data-chart-reference='band']");
          return [Number(band.getAttribute("y")), Number(band.getAttribute("height"))];
        })()
      JS
    end

    # The alpha of a computed colour: rgba(r, g, b, a) or color(space r g b / a).
    def colour_alpha(colour)
      (colour[%r{/\s*([\d.]+)\)\z}, 1] || colour[/rgba\([^)]*,\s*([\d.]+)\)\z/, 1] || 1).to_f
    end

    def trendline_attribute(name)
      page.find("#{CHART} svg path[stroke^='url(']")[name]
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
