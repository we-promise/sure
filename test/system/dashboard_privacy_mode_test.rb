require "application_system_test_case"

class DashboardPrivacyModeTest < ApplicationSystemTestCase
  setup do
    @user = users(:family_admin)
    @user.update!(show_sidebar: true, show_ai_sidebar: false)
    sign_in @user
  end

  test "hovering a blurred chart leaves the page without a horizontal scrollbar" do
    visit root_path
    toggle_privacy_mode
    assert_selector "html.privacy-mode"

    hover_chart_right_edge

    assert_no_horizontal_overflow
  end

  test "blurring a chart hovered before leaves the page without a horizontal scrollbar" do
    visit root_path
    hover_chart_right_edge
    assert_selector "#netWorthChart .chart-tooltip"

    toggle_privacy_mode
    assert_selector "html.privacy-mode"

    assert_no_horizontal_overflow
  end

  private
    def toggle_privacy_mode
      find("#main button[data-privacy-mode-target='toggle']").click
    end

    # Near the right edge the tooltip, placed in page coordinates, is furthest
    # from the chart it belongs to.
    def hover_chart_right_edge
      overlay = find("#netWorthChart .drag-select-brush .overlay", visible: :all)
      width = overlay.evaluate_script("this.getBoundingClientRect().width").to_i
      # The second move makes sure a mousemove lands on the overlay itself.
      page.driver.browser.action
        .move_to(overlay.native, width / 2 - 30, 0)
        .move_to(overlay.native, width / 2 - 20, 0)
        .perform
      assert_selector "#netWorthChart .guideline", visible: :all
    end

    def assert_no_horizontal_overflow
      overflow = evaluate_script("(() => { const main = document.getElementById('main'); return main.scrollWidth - main.clientWidth })()")
      assert_equal 0, overflow, "main content scrolls sideways by #{overflow}px"
    end
end
