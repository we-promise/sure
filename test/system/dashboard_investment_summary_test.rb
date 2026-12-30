require "application_system_test_case"

class DashboardInvestmentSummaryTest < ApplicationSystemTestCase
  REGION = "#investment-summary [role='region'][aria-label='Top holdings'][tabindex='0']".freeze

  setup do
    @user = users(:family_admin)

    # The widest row the widget renders: a name too long for a phone-width
    # cell, a seven-figure value, and a cost basis so RETURN shows a
    # percentage rather than "-".
    @vdhg = Holding.create!(
      account: accounts(:investment),
      security: Security.create!(ticker: "VDHG", name: "Vanguard Diversified High Growth Index ETF"),
      date: Date.current, qty: 10_000, price: 125.274117, amount: 1_252_741.17, currency: "USD",
      cost_basis: 100, cost_basis_source: "manual"
    )
  end

  test "the holdings table fits a phone without scrolling" do
    page.current_window.resize_to(390, 844)
    sign_in @user
    visit root_path

    assert_fits_with_two_columns
  end

  test "the holdings table fits a small phone without scrolling" do
    page.current_window.resize_to(375, 812)
    sign_in @user
    visit root_path

    assert_fits_with_two_columns
  end

  test "the holdings table fits a 360px phone without scrolling" do
    page.current_window.resize_to(360, 800)
    sign_in @user
    visit root_path

    assert_fits_with_two_columns
  end

  test "the holdings table fits the card a 1024px window leaves it" do
    page.current_window.resize_to(1024, 900)
    sign_in @user
    visit root_path

    assert_fits_with_two_columns
  end

  test "the holdings table fits the narrow two-column card" do
    @user.update!(show_sidebar: true, show_ai_sidebar: true,
                  preferences: (@user.preferences || {}).merge("dashboard_two_column" => true))
    assert @user.family.assistant_enabled?, "the AI sidebar only opens when the family has the assistant enabled"
    page.current_window.resize_to(1600, 1400)
    sign_in @user
    visit root_path

    find("#investment-summary table")
    widths = page.evaluate_script(<<~JS)
      (() => {
        const section = document.querySelector("section[data-section-key='investment_summary']");
        const main = document.getElementById("main");
        const frame = document.querySelector("#{REGION}").parentElement;
        const style = getComputedStyle(frame);
        const content = frame.clientWidth - parseFloat(style.paddingLeft) - parseFloat(style.paddingRight);
        return { section: section.getBoundingClientRect().width, main: main.clientWidth, frame: content };
      })()
    JS
    assert_operator widths["section"], :<, widths["main"] / 2.0, "the dashboard is not two-column: #{widths.inspect}"
    assert_operator widths["frame"], :<, 448, "the card is wide enough for four columns, so this test proves nothing: #{widths.inspect}"

    assert_fits_with_two_columns
  end

  test "the holdings table scrolls sideways when even two columns do not fit" do
    page.current_window.resize_to(280, 700)
    sign_in @user
    visit root_path

    find("#investment-summary table")
    clip = page.evaluate_script(<<~JS)
      (() => {
        const el = #{clipping_ancestor_js};
        return {
          overflow_x: getComputedStyle(el).overflowX,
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
        const visible = (cell) => cell.offsetParent !== null;
        const box = el.getBoundingClientRect();
        const header = [...el.querySelectorAll("thead th")].filter(visible).pop().getBoundingClientRect();
        const cell = [...el.querySelectorAll("tbody tr:last-child td")].filter(visible).pop().getBoundingClientRect();
        return { box: [ box.left, box.right ], header: [ header.left, header.right ], cell: [ cell.left, cell.right ] };
      })()
    JS

    left, right = edges["box"]
    %w[header cell].each do |part|
      part_left, part_right = edges[part]
      assert_operator part_left, :>=, left - 1, "the last #{part} starts outside the scroller: #{edges.inspect}"
      assert_operator part_right, :<=, right + 1, "the last #{part} ends outside the scroller: #{edges.inspect}"
    end

    # The holding column keeps the width its text needs, so the table scrolls
    # rather than letting the text run under the VALUE column.
    overlap = page.evaluate_script(<<~JS)
      (() => {
        const row = [...document.querySelectorAll("#{REGION} tbody tr")].find((tr) => tr.textContent.includes("VDHG"));
        const cell = row.querySelector("th");
        const text = cell.querySelector(".flex-1");
        return {
          cell_right: cell.getBoundingClientRect().right,
          text_right: text.getBoundingClientRect().right,
          weight_right: row.querySelector("th span.whitespace-nowrap").getBoundingClientRect().right,
          value_left: [...row.querySelectorAll("td")].find((td) => td.offsetParent !== null).getBoundingClientRect().left
        };
      })()
    JS
    assert_operator overlap["text_right"], :<=, overlap["cell_right"] + 1, "the holding text overflows its cell: #{overlap.inspect}"
    assert_operator overlap["weight_right"], :<=, overlap["value_left"] + 1, "the weight runs under VALUE: #{overlap.inspect}"
  end

  test "the holdings region scrolls from the keyboard" do
    page.current_window.resize_to(280, 700)
    sign_in @user
    visit root_path

    region = find(REGION)
    page.execute_script("arguments[0].scrollIntoView({ block: 'center' }); arguments[0].focus()", region)
    assert page.evaluate_script("document.activeElement === arguments[0]", region), "the holdings region did not take focus"
    assert_equal 0, page.evaluate_script("arguments[0].scrollLeft", region)

    region.send_keys(:arrow_right)

    wait_until { page.evaluate_script("arguments[0].scrollLeft", region).positive? }
    assert page.evaluate_script("arguments[0].scrollLeft", region).positive?, "Right arrow did not scroll the holdings region"
  end

  test "the holdings table shows all four columns on desktop" do
    sign_in @user
    visit root_path

    region = find(REGION)
    frame = region.find(:xpath, "..")
    within region do
      assert_selector "thead th", count: 4, visible: true
      assert_no_selector "tbody tr th", text: "·"
      assert_no_selector "tbody td:nth-child(3) p", visible: true
      row = find("tbody tr", text: "VDHG")
      assert_selector "tbody tr th span", exact_text: @vdhg.name, visible: true
      assert_equal [ expected_weight, expected_value, expected_return ], row.all("td", visible: true).map { |td| td.text.strip },
        "the VDHG row's WEIGHT, VALUE and RETURN cells"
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

  test "a holding name shows its tooltip on keyboard focus" do
    sign_in @user
    visit root_path

    name = find("#{REGION} tbody tr", text: "VDHG").find("th span.truncate")
    assert_no_selector "[role='tooltip']", text: @vdhg.name, visible: true
    page.execute_script("arguments[0].focus()", name)

    assert_selector "[role='tooltip']", text: @vdhg.name, visible: true
  end

  test "the holding name uses the width a wide card leaves it" do
    page.current_window.resize_to(1920, 1200)
    sign_in @user
    visit root_path

    name = find("#{REGION} tbody tr th span.truncate", exact_text: @vdhg.name, visible: true)
    sizes = page.evaluate_script("({ scroll: arguments[0].scrollWidth, client: arguments[0].clientWidth })", name)
    assert_equal sizes["client"], sizes["scroll"], "the name is cut short despite the spare width: #{sizes.inspect}"
  end

  private
    def expected_value
      Money.new(@vdhg.amount, @vdhg.currency).format
    end

    # The widget's weight comes from InvestmentStatement#top_holdings, whose
    # denominator includes the fixture family's other holdings and cash.
    def expected_weight
      allocation = InvestmentStatement.new(@user.family).top_holdings.find { |holding| holding.ticker == "VDHG" }
      ActiveSupport::NumberHelper.number_to_percentage(allocation.weight, precision: 1)
    end

    def expected_return
      cost = @vdhg.qty * @vdhg.cost_basis
      "#{((@vdhg.amount - cost) / cost * 100).to_f.round(1)}%"
    end

    # The first ancestor of the table that clips it sideways. Whatever the
    # markup, this is the element that decides whether the last column can be reached.
    def clipping_ancestor_js
      <<~JS.squish
        (() => {
          let el = document.querySelector("#investment-summary table").parentElement;
          while (el && getComputedStyle(el).overflowX === "visible") el = el.parentElement;
          return el;
        })()
      JS
    end

    def assert_fits_with_two_columns
      region = find(REGION)
      within region do
        assert_equal [ "HOLDING", "VALUE" ], all("thead th", visible: true).map { |th| th.text.strip.upcase }
        row = find("tbody tr", text: "VDHG")
        assert_selector "tbody tr th", text: "VDHG", visible: true
        within(row) do
          assert_selector "th span", text: /·.*\s#{Regexp.escape(expected_weight)}\z/m, visible: true
          cells = all("td", visible: true)
          assert_equal 1, cells.size, "the phone row shows only the VALUE cell"
          assert_match(/\A#{Regexp.escape(expected_value)}\s/, cells.first.text, "the VALUE cell's first line")
          assert_equal expected_return, cells.first.find("p span:last-child").text.strip, "the VALUE cell's return line"
        end
      end

      sizes = page.evaluate_script(<<~JS, region)
        (() => {
          const region = arguments[0];
          const box = region.getBoundingClientRect();
          const row = [...region.querySelectorAll("tbody tr")].find((tr) => tr.textContent.includes("VDHG"));
          const parts = [row.querySelector("th span.whitespace-nowrap"), row.querySelector("td p span:last-child")].map((el) => el.getBoundingClientRect());
          const name = row.querySelector("th span.truncate").getBoundingClientRect();
          const weight = row.querySelector("th span.whitespace-nowrap").getBoundingClientRect();
          return {
            name: [ name.top, name.bottom ],
            weight_middle: (weight.top + weight.bottom) / 2,
            avatar_width: row.querySelector("th .rounded-full").getBoundingClientRect().width,
            scroll_width: region.scrollWidth,
            client_width: region.clientWidth,
            box: [ box.left, box.right ],
            parts: parts.map((r) => [ r.left, r.right ])
          };
        })()
      JS
      assert_equal sizes["client_width"], sizes["scroll_width"], "the table scrolls on a narrow card: #{sizes.inspect}"
      assert_equal 32, sizes["avatar_width"], "the logo is squeezed: #{sizes.inspect}"
      left, right = sizes["box"]
      sizes["parts"].each do |part_left, part_right|
        assert_operator part_left, :>=, left - 1, "a phone line starts outside the card: #{sizes.inspect}"
        assert_operator part_right, :<=, right + 1, "a phone line ends outside the card: #{sizes.inspect}"
      end
      name_top, name_bottom = sizes["name"]
      assert_operator sizes["weight_middle"], :>, name_top, "the weight is above the name: #{sizes.inspect}"
      assert_operator sizes["weight_middle"], :<, name_bottom, "the weight wraps below the name: #{sizes.inspect}"
      weight, return_line = sizes["parts"]
      assert_operator weight[1], :<=, return_line[0], "the weight runs into the return: #{sizes.inspect}"
    end
end
