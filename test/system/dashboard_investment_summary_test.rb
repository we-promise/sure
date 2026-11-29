require "application_system_test_case"

class DashboardInvestmentSummaryTest < ApplicationSystemTestCase
  REGION = "#investment-summary [role='region'][aria-label='Top holdings'][tabindex='0']".freeze

  setup do
    @user = users(:family_admin)

    # The widest row the widget renders: a name that fills the truncated
    # 20-character cell, a seven-figure value, and a cost basis so RETURN
    # shows a percentage rather than "-".
    Holding.create!(
      account: accounts(:investment),
      security: Security.create!(ticker: "VDHG", name: "Vanguard Diversified High Growth Index ETF"),
      date: Date.current, qty: 10_000, price: 125.274117, amount: 1_252_741.17, currency: "USD",
      cost_basis: 100, cost_basis_source: "manual"
    )
  end

  test "the holdings table scrolls sideways on a phone" do
    page.current_window.resize_to(390, 844)
    sign_in @user

    assert_scrolls_to_return
  end

  test "the holdings table scrolls sideways on a narrow phone" do
    page.current_window.resize_to(320, 700)
    sign_in @user

    assert_scrolls_to_return
  end

  test "the holdings region scrolls from the keyboard" do
    page.current_window.resize_to(390, 844)
    sign_in @user

    region = find(REGION)
    page.execute_script("arguments[0].scrollIntoView({ block: 'center' }); arguments[0].focus()", region)
    assert page.evaluate_script("document.activeElement === arguments[0]", region), "the holdings region did not take focus"
    assert_equal 0, page.evaluate_script("arguments[0].scrollLeft", region)

    region.send_keys(:arrow_right)

    wait_until { page.evaluate_script("arguments[0].scrollLeft", region).positive? }
    assert page.evaluate_script("arguments[0].scrollLeft", region).positive?, "Right arrow did not scroll the holdings region"
  end

  test "the holdings table scrolls when the two-column grid makes the card narrow" do
    @user.update!(show_sidebar: true, show_ai_sidebar: true,
                  preferences: (@user.preferences || {}).merge("dashboard_two_column" => true))
    assert @user.family.assistant_enabled?, "the AI sidebar only opens when the family has the assistant enabled"
    page.current_window.resize_to(1600, 1400)
    sign_in @user

    find("#investment-summary table")
    widths = page.evaluate_script(<<~JS)
      (() => {
        const section = document.querySelector("section[data-section-key='investment_summary']");
        const main = document.getElementById("main");
        const table = document.querySelector("#investment-summary table");
        return { section: section.getBoundingClientRect().width, main: main.clientWidth, table: table.scrollWidth, card: #{clipping_ancestor_js}.clientWidth };
      })()
    JS
    assert_operator widths["section"], :<, widths["main"] / 2.0, "the dashboard is not two-column: #{widths.inspect}"
    assert_operator widths["table"], :>, widths["card"], "the table fits the card, so this test proves nothing: #{widths.inspect}"

    assert_scrolls_to_return
  end

  test "every column stays in the table on a phone" do
    page.current_window.resize_to(390, 844)
    sign_in @user

    within "#investment-summary table" do
      assert_selector "thead th", count: 4, visible: true
      rows = all("tbody tr", visible: true)
      assert_operator rows.size, :>=, 2
      rows.each { |row| assert_equal 4, row.all("th, td", visible: true).size }
    end
  end

  test "the holdings table fits without scrolling on desktop" do
    sign_in @user

    region = find(REGION)
    frame = region.find(:xpath, "..")
    within region do
      assert_selector "thead th", count: 4, visible: true
    end
    styles = page.evaluate_script(<<~JS, region, frame)
      (() => {
        const [region, frame] = [arguments[0], arguments[1]];
        const headers = region.querySelectorAll("thead th");
        const valueCell = region.querySelector("tbody tr td:nth-child(3)");
        return {
          scroll_width: region.scrollWidth,
          client_width: region.clientWidth,
          frame_margin_left: getComputedStyle(frame).marginLeft,
          frame_margin_right: getComputedStyle(frame).marginRight,
          value_align: getComputedStyle(headers[2]).textAlign,
          return_align: getComputedStyle(headers[3]).textAlign,
          value_white_space: getComputedStyle(valueCell).whiteSpace
        };
      })()
    JS

    assert_equal styles["client_width"], styles["scroll_width"], "the table overflows on desktop: #{styles.inspect}"
    assert_selector "#investment-summary .bg-container-inset > #{REGION.delete_prefix("#investment-summary ")}"
    assert_equal "16px", styles["frame_margin_left"]
    assert_equal "16px", styles["frame_margin_right"]
    assert_equal "right", styles["value_align"]
    assert_equal "right", styles["return_align"]
    assert_equal "nowrap", styles["value_white_space"]
  end

  private
    # The first ancestor of the table that clips it sideways. Whatever the
    # markup, this is the element that decides whether RETURN can be reached.
    def clipping_ancestor_js
      <<~JS.squish
        (() => {
          let el = document.querySelector("#investment-summary table").parentElement;
          while (el && getComputedStyle(el).overflowX === "visible") el = el.parentElement;
          return el;
        })()
      JS
    end

    def assert_scrolls_to_return
      find("#investment-summary table")
      clip = page.evaluate_script(<<~JS)
        (() => {
          const el = #{clipping_ancestor_js};
          return {
            overflow_x: getComputedStyle(el).overflowX,
            classes: el.className,
            region: el.matches(#{REGION.sub("#investment-summary ", "").to_json}),
            scroll_width: el.scrollWidth,
            client_width: el.clientWidth
          };
        })()
      JS

      assert_includes %w[auto scroll], clip["overflow_x"], "the table is clipped, not scrolled: #{clip.inspect}"
      assert clip["region"], "the scroller is not the labelled, focusable region: #{clip.inspect}"
      assert_operator clip["scroll_width"], :>, clip["client_width"], "nothing to scroll: #{clip.inspect}"

      edges = page.evaluate_script(<<~JS)
        (() => {
          const el = #{clipping_ancestor_js};
          el.scrollLeft = el.scrollWidth;
          const box = el.getBoundingClientRect();
          const header = el.querySelector("thead th:last-child").getBoundingClientRect();
          const cell = el.querySelector("tbody tr:last-child td:last-child").getBoundingClientRect();
          return {
            box: [ box.left, box.right ],
            header: [ header.left, header.right ],
            cell: [ cell.left, cell.right ]
          };
        })()
      JS

      left, right = edges["box"]
      %w[header cell].each do |part|
        part_left, part_right = edges[part]
        assert_operator part_left, :>=, left - 1, "RETURN #{part} starts outside the scroller: #{edges.inspect}"
        assert_operator part_right, :<=, right + 1, "RETURN #{part} ends outside the scroller: #{edges.inspect}"
      end
    end
end
