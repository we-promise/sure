require "application_system_test_case"

# The operator row on a phone: real touch input (Chrome DevTools
# Input.dispatchTouchEvent) on a 320px wide touch screen, the narrowest the
# layout supports. The row is a bar docked across the screen above the
# keyboard; it holds + − × ÷ ( ) and =, and must fit on one line.
class MoneyFieldTouchTest < ApplicationSystemTestCase
  AMOUNT = "[data-money-field-target='amount']".freeze
  PREVIEW = "[data-money-field-target='preview']".freeze
  HINT = "[data-money-field-target='hint']".freeze
  OPERATOR_LABELS = [ "Add", "Subtract", "Multiply", "Divide", "Open bracket", "Close bracket", "Calculate" ].freeze

  setup do
    # Touch input needs a browser of its own (see ChartTouchTest).
    Capybara.current_session.driver.quit
    # Real touch input exists only through Chrome DevTools; Firefox and other
    # WebDriver browsers skip these.
    skip "Chrome only: needs DevTools touch input" unless page.driver.browser.respond_to?(:execute_cdp)
    sign_in users(:family_admin)
    cdp("Emulation.setDeviceMetricsOverride", width: 320, height: 640, deviceScaleFactor: 1, mobile: true)
    cdp("Emulation.setTouchEmulationEnabled", enabled: true, maxTouchPoints: 1)
    visit new_transaction_path
    execute_script("window.localStorage.clear()")
    visit new_transaction_path
    assert_selector AMOUNT
  end

  def after_teardown
    super
  ensure
    Capybara.current_session.driver.quit
  end

  test "the docked operator row fits a 320px screen on one line, with touch-sized buttons" do
    tap_on AMOUNT
    tap_on "button[aria-label='Show calculator']"
    assert_selector "[data-money-field-target='operators'][data-expanded]"
    assert_selector "button[aria-label='Close bracket']"

    layout = page.evaluate_script(<<~JS)
      (() => {
        const bar = document.querySelector("[data-money-field-target='operators']").getBoundingClientRect()
        const buttons = #{OPERATOR_LABELS.to_json}.map((label) =>
          document.querySelector(`button[aria-label='${label}']`).getBoundingClientRect())
        return {
          pageOverflow: document.documentElement.scrollWidth - window.innerWidth,
          rows: new Set(buttons.map((r) => Math.round(r.top))).size,
          inside: buttons.every((r) => r.left >= bar.left - 0.5 && r.right <= bar.right + 0.5),
          barWidth: bar.width,
          minWidth: Math.min(...buttons.map((r) => r.width)),
          minHeight: Math.min(...buttons.map((r) => r.height))
        }
      })()
    JS
    assert_operator layout["pageOverflow"], :<=, 0, "no horizontal page scroll"
    assert_equal 1, layout["rows"], "all seven buttons on one line"
    assert layout["inside"], "every button inside the bar"
    assert_in_delta 320, layout["barWidth"], 1, "the bar spans the screen"
    assert_operator layout["minWidth"], :>=, 24
    assert_operator layout["minHeight"], :>=, 44
  end

  test "tapping the bracket buttons builds a group and = names a bracket left open" do
    tap_on AMOUNT
    tap_on "button[aria-label='Show calculator']"
    assert_selector "button[aria-label='Open bracket']"

    type_into_amount "2"
    tap_on "button[aria-label='Multiply']"
    tap_on "button[aria-label='Open bracket']"
    type_into_amount "3"
    tap_on "button[aria-label='Add']"
    type_into_amount "4"
    assert_selector PREVIEW, exact_text: "= 14.00"
    assert_selector "#{AMOUNT}:focus"

    tap_on "button[aria-label='Calculate']"
    assert_selector(AMOUNT) { |input| input.value == "2*(3+4" }
    # The bar stays open with the result line on top of it.
    within("[data-money-field-target='operators'][data-expanded]") do
      assert_selector HINT, exact_text: "Close the bracket"
    end
    assert_selector PREVIEW, text: "", exact_text: true, visible: :all

    tap_on "button[aria-label='Close bracket']"
    assert_selector HINT, text: "", exact_text: true, visible: :all
    tap_on "button[aria-label='Calculate']"
    assert_selector(AMOUNT) { |input| input.value == "14.00" }
    assert_selector "#{AMOUNT}:focus"
  end

  test "a tap elsewhere leaves an unfinished expression named, not completed" do
    tap_on AMOUNT
    tap_on "button[aria-label='Show calculator']"
    type_into_amount "12"
    tap_on "button[aria-label='Add']"
    assert_selector(AMOUNT) { |input| input.value == "12+" }

    tap_on find("h1, h2, h3", text: "New transaction")
    # The bar closes; the hint stays in the field.
    assert_no_selector "[data-money-field-target='operators'][data-expanded]", visible: :all
    within(first("[data-controller='money-field']")) { assert_selector HINT, exact_text: "Finish the expression" }
    assert_selector(AMOUNT) { |input| input.value == "12+" }
    assert_selector "#{AMOUNT}:invalid"
  end

  test "a signed group tapped in and = read as typed, and pasted the same" do
    tap_on AMOUNT
    tap_on "button[aria-label='Show calculator']"
    tap_on "button[aria-label='Subtract']"
    tap_on "button[aria-label='Open bracket']"
    tap_on "button[aria-label='Subtract']"
    type_into_amount "25"
    tap_on "button[aria-label='Close bracket']"
    assert_selector(AMOUNT) { |input| input.value == "-(-25)" }
    tap_on "button[aria-label='Calculate']"
    assert_selector(AMOUNT) { |input| input.value == "25.00" }

    page.execute_script(<<~JS, find(AMOUNT))
      const input = arguments[0]
      input.value = ""
      const data = new DataTransfer()
      data.setData("text/plain", "-(-25)")
      input.dispatchEvent(Object.defineProperty(new ClipboardEvent("paste", { bubbles: true, cancelable: true }), "clipboardData", { value: data }))
    JS
    assert_selector(AMOUNT) { |input| input.value == "25.00" }
  end

  private
    def cdp(command, **params)
      page.driver.browser.execute_cdp(command, **params)
    end

    # A real tap on the middle of the first visible match.
    def tap_on(selector_or_element)
      element = selector_or_element.is_a?(String) ? first(selector_or_element) : selector_or_element
      element.scroll_to(:center)
      x, y = page.evaluate_script(<<~JS, element)
        (() => {
          const r = arguments[0].getBoundingClientRect()
          return [r.left + r.width / 2, r.top + r.height / 2]
        })()
      JS
      cdp("Input.dispatchTouchEvent", type: "touchStart", touchPoints: [ { x: x, y: y } ])
      cdp("Input.dispatchTouchEvent", type: "touchEnd", touchPoints: [])
    end

    # The on-screen keypad's digits, typed into the focused amount.
    def type_into_amount(text)
      cdp("Input.insertText", text: text)
    end
end
