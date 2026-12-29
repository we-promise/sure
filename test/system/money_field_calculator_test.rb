require "application_system_test_case"

class MoneyFieldCalculatorTest < ApplicationSystemTestCase
  setup do
    sign_in users(:family_admin)
    visit new_transaction_path
    # The open/closed choice lives in localStorage and survives between tests.
    execute_script("window.localStorage.clear()")
    visit new_transaction_path
  end

  test "operator row stays closed until the calculator button opens it" do
    amount = find("[data-money-field-target='amount']")
    amount.click

    assert_selector "[data-money-field-target='operators']:not([data-expanded])", visible: :all
    assert_no_selector "button[aria-label='Add']"

    find("button[aria-label='Show calculator']").click

    assert_selector "[data-money-field-target='operators'][data-expanded]"
    assert_selector "button[aria-label='Add']"
    assert_selector "[data-money-field-target='amount']:focus"
    assert_selector "[data-money-field-target='amount'][placeholder='e.g. 12.50+4.30']"
  end

  test "on a touch screen the operator row docks at the bottom and the field keeps its size" do
    # A touch screen (pointer: coarse) exists only through Chrome DevTools;
    # Firefox and other WebDriver browsers skip this test.
    skip "Chrome only: needs DevTools touch emulation" unless page.driver.browser.respond_to?(:execute_cdp)
    browser = page.driver.browser
    browser.manage.window.resize_to(390, 844)
    browser.execute_cdp("Emulation.setTouchEmulationEnabled", enabled: true, maxTouchPoints: 5)
    execute_script("window.localStorage.setItem('moneyField.calculatorOpen', 'true')")
    visit new_transaction_path

    amount = find("[data-money-field-target='amount']")
    field = amount.find(:xpath, "ancestor::div[contains(concat(' ', @class, ' '), ' form-field ')][1]")
    closed_height = field.rect.height
    # A tap under touch emulation does not return in this driver; focus is what
    # the tap would do.
    execute_script("arguments[0].focus()", amount)
    amount.send_keys "12+4a"

    bar = find("[data-money-field-target='operators'][data-expanded]")
    assert_equal "fixed", evaluate_script("getComputedStyle(arguments[0]).position", bar)
    assert_in_delta evaluate_script("window.innerWidth"), bar.rect.width, 1
    assert_in_delta evaluate_script("window.innerHeight"), bar.rect.y + bar.rect.height, 2
    within(bar) do
      assert_selector "[data-money-field-target='preview']", exact_text: "= 16.00"
      assert_selector "[data-money-field-target='hint']", exact_text: "Numbers, + − × ÷ and ( ) only"
    end
    assert_equal closed_height, field.rect.height

    # With the bar closed, the result and hints stay in the field.
    execute_script("arguments[0].click()", find("button[aria-label='Hide calculator']"))
    assert_no_selector "[data-money-field-target='operators'][data-expanded]", visible: :all
    within(field) { assert_selector "[data-money-field-target='preview']", exact_text: "= 16.00" }
  ensure
    browser&.execute_cdp("Emulation.setTouchEmulationEnabled", enabled: false)
    browser&.manage&.window&.resize_to(1400, 1400)
  end

  test "on a touch screen opening the bar keeps the field's height when a result shows" do
    skip "Chrome only: needs DevTools touch emulation" unless page.driver.browser.respond_to?(:execute_cdp)
    browser = page.driver.browser
    # A phone's width: headless windows do not get narrower than 500px, and
    # the result has a line of its own only in a narrow field.
    browser.execute_cdp("Emulation.setDeviceMetricsOverride", width: 390, height: 844, deviceScaleFactor: 1, mobile: true)
    browser.execute_cdp("Emulation.setTouchEmulationEnabled", enabled: true, maxTouchPoints: 5)
    visit new_transaction_path

    amount = find("[data-money-field-target='amount']")
    field = amount.find(:xpath, "ancestor::div[contains(concat(' ', @class, ' '), ' form-field ')][1]")
    execute_script("arguments[0].focus()", amount)
    amount.send_keys "12+4"
    within(field) { assert_selector "[data-money-field-target='preview']", exact_text: "= 16.00" }
    with_result = field.rect.height

    # The result moves into the bar; its line in the field stays, so nothing
    # under the field shifts when the bar opens or closes.
    execute_script("arguments[0].click()", find("button[aria-label='Show calculator']"))
    assert_selector "[data-money-field-target='operators'][data-expanded]"
    assert_equal with_result, field.rect.height
    execute_script("arguments[0].click()", find("button[aria-label='Hide calculator']"))
    assert_no_selector "[data-money-field-target='operators'][data-expanded]", visible: :all
    assert_equal with_result, field.rect.height
  ensure
    browser&.execute_cdp("Emulation.setTouchEmulationEnabled", enabled: false)
    browser&.execute_cdp("Emulation.clearDeviceMetricsOverride")
    browser&.manage&.window&.resize_to(1400, 1400)
  end

  test "on a touch screen a hint that appears while the bar is open does not grow the field" do
    skip "Chrome only: needs DevTools touch emulation" unless page.driver.browser.respond_to?(:execute_cdp)
    browser = page.driver.browser
    browser.execute_cdp("Emulation.setTouchEmulationEnabled", enabled: true, maxTouchPoints: 5)
    # The result has a line of its own in a phone's narrow field and shares
    # the amount's line in a wider one; either way the field keeps its
    # height. Emulated, as headless windows do not get narrower than 500px.
    [ 390, 700 ].each do |width|
      browser.execute_cdp("Emulation.setDeviceMetricsOverride", width: width, height: 844, deviceScaleFactor: 1, mobile: true)
      visit new_transaction_path

      amount = find("[data-money-field-target='amount']")
      field = amount.find(:xpath, "ancestor::div[contains(concat(' ', @class, ' '), ' form-field ')][1]")
      execute_script("arguments[0].focus()", amount)
      amount.send_keys "12+4.5"
      within(field) { assert_selector "[data-money-field-target='preview']", exact_text: "= 16.50" }
      with_result = field.rect.height

      execute_script("arguments[0].click()", find("button[aria-label='Show calculator']"))
      assert_selector "[data-money-field-target='operators'][data-expanded]"
      # A second decimal point is refused with a hint, shown in the bar; the
      # result's line is kept, and the hint takes no line of its own.
      amount.send_keys "."
      assert_selector "[data-money-field-target='operators'] [data-money-field-target='hint']", text: /./
      assert_equal with_result, field.rect.height, "at #{width}px"
      execute_script("arguments[0].click()", find("button[aria-label='Hide calculator']"))
    end
  ensure
    browser&.execute_cdp("Emulation.setTouchEmulationEnabled", enabled: false)
    browser&.execute_cdp("Emulation.clearDeviceMetricsOverride")
    browser&.manage&.window&.resize_to(1400, 1400)
  end

  test "on a touch screen a line kept for the bar stays when its text clears" do
    skip "Chrome only: needs DevTools touch emulation" unless page.driver.browser.respond_to?(:execute_cdp)
    browser = page.driver.browser
    browser.execute_cdp("Emulation.setDeviceMetricsOverride", width: 390, height: 844, deviceScaleFactor: 1, mobile: true)
    browser.execute_cdp("Emulation.setTouchEmulationEnabled", enabled: true, maxTouchPoints: 5)
    visit new_transaction_path

    amount = find("[data-money-field-target='amount']")
    field = amount.find(:xpath, "ancestor::div[contains(concat(' ', @class, ' '), ' form-field ')][1]")
    execute_script("arguments[0].focus()", amount)
    # A result and a hint both showing when the bar opens.
    amount.send_keys "12+4.5", "."
    within(field) do
      assert_selector "[data-money-field-target='preview']", exact_text: "= 16.50"
      assert_selector "[data-money-field-target='hint']", text: /./
    end
    with_both = field.rect.height
    execute_script("arguments[0].click()", find("button[aria-label='Show calculator']"))
    assert_selector "[data-money-field-target='operators'][data-expanded]"
    assert_equal with_both, field.rect.height

    # The hint clears after a while, and the result once the text is a
    # plain amount again: their lines stay while the bar is open.
    within(field) { assert_selector "[data-money-field-target='hint']", text: "", exact_text: true, visible: :all, wait: 5 }
    assert_equal with_both, field.rect.height
    amount.send_keys [ :control, "a" ], "12"
    within(field) { assert_selector "[data-money-field-target='preview']", text: "", exact_text: true, visible: :all }
    assert_equal with_both, field.rect.height
  ensure
    browser&.execute_cdp("Emulation.setTouchEmulationEnabled", enabled: false)
    browser&.execute_cdp("Emulation.clearDeviceMetricsOverride")
    browser&.manage&.window&.resize_to(1400, 1400)
  end

  test "shows the result of an expression only while one is typed" do
    amount = find("[data-money-field-target='amount']")
    preview = "[data-money-field-target='preview']"

    amount.fill_in with: "16.80"
    assert_selector preview, text: "", exact_text: true, visible: :all

    amount.fill_in with: "12.50+4.30"
    assert_selector preview, exact_text: "= 16.80"

    amount.fill_in with: "12.50+"
    assert_selector preview, text: "", exact_text: true, visible: :all
  end

  test "operator buttons build an expression and = evaluates it in place" do
    amount = find("[data-money-field-target='amount']")
    amount.click
    find("button[aria-label='Show calculator']").click

    amount.send_keys "12.50"
    find("button[aria-label='Add']").click
    amount.send_keys "4.30"
    assert_selector "[data-money-field-target='preview']", exact_text: "= 16.80"

    # The next operator keeps the result of the finished part on screen.
    find("button[aria-label='Add']").click
    assert_selector "[data-money-field-target='preview']", exact_text: "= 16.80"
    amount.send_keys :backspace

    find("button[aria-label='Calculate']").click

    assert_selector("[data-money-field-target='amount']") { |input| input.value == "16.80" }
    assert_selector "[data-money-field-target='amount']:focus"
    assert_selector "[data-money-field-target='preview']", text: "", exact_text: true, visible: :all
  end

  test "letters and other text are not entered into the amount" do
    amount = find("[data-money-field-target='amount']")
    amount.click
    amount.send_keys "12abc+4€y.5"

    assert_selector("[data-money-field-target='amount']") { |input| input.value == "12+4.5" }
    assert_selector "[data-money-field-target='preview']", exact_text: "= 16.50"
  end

  test "remembers an open calculator for the next amount field" do
    find("[data-money-field-target='amount']").click
    find("button[aria-label='Show calculator']").click
    assert_selector "button[aria-label='Add']"

    visit new_transaction_path
    find("[data-money-field-target='amount']").click

    assert_selector "button[aria-label='Add']"
    find("button[aria-label='Hide calculator']").click
    assert_no_selector "button[aria-label='Add']"

    visit new_transaction_path
    find("[data-money-field-target='amount']").click
    assert_no_selector "button[aria-label='Add']"
  end

  test "the row closes when focus leaves the field and opens again on return" do
    amount = find("[data-money-field-target='amount']")
    amount.click
    find("button[aria-label='Show calculator']").click
    assert_selector "button[aria-label='Add']"

    fill_in "Date", with: Date.current
    assert_no_selector "button[aria-label='Add']"

    amount.click
    assert_selector "button[aria-label='Add']"
  end

  test "the button opens the row even when the saved choice is open and the field is unfocused" do
    execute_script("window.localStorage.setItem('moneyField.calculatorOpen', 'true')")
    visit new_transaction_path
    assert_selector "button[aria-label='Show calculator']"

    find("button[aria-label='Show calculator']").click

    assert_selector "button[aria-label='Add']"
    assert_selector "[data-money-field-target='amount']:focus"
    assert_equal "true", evaluate_script("window.localStorage.getItem('moneyField.calculatorOpen')")
  end

  test "an opened calculator carries over to the other money fields on the page" do
    @user = users(:family_admin)
    @user.update!(show_sidebar: false, show_ai_sidebar: false)
    Security.stubs(:provider).returns(nil)
    Security.stubs(:providers).returns([])
    visit account_path(accounts(:investment), tab: "holdings")
    click_on "New activity"

    price = find_field("model[price]")
    price.click
    within(price.ancestor("[data-controller='money-field']")) do
      find("button[aria-label='Show calculator']").click
      assert_selector "button[aria-label='Add']"
    end

    fee = find_field("model[fee]")
    fee.click
    within(fee.ancestor("[data-controller='money-field']")) do
      assert_selector "button[aria-label='Add']"
      assert_selector "button[aria-label='Hide calculator']"
    end

    # Each button controls its own field's row, even where fields are
    # rendered alike (a row cloned from a template). A calculator-free field
    # (the amount filter) has neither.
    pairs = page.evaluate_script(<<~JS)
      Array.from(document.querySelectorAll("[data-controller='money-field']:has([data-money-field-target='toggle'])")).map((field) => [
        field.querySelector("[data-money-field-target='toggle']").getAttribute("aria-controls"),
        field.querySelector("[data-money-field-target='operators']").id
      ])
    JS
    assert_operator pairs.size, :>, 1
    pairs.each { |controls, id| assert_equal id, controls }
    assert_equal pairs.size, pairs.map(&:last).uniq.size
  end

  test "the example and the result follow the field's currency" do
    amount = find("[data-money-field-target='amount']")
    amount.click
    find("button[aria-label='Show calculator']").click

    choose_currency "EUR"
    assert_selector "[data-money-field-target='amount'][placeholder='e.g. 12,50+4,30']"
    amount.fill_in with: "12,50+4,30"
    assert_selector "[data-money-field-target='preview']", exact_text: "= 16,80"

    amount.fill_in with: ""
    choose_currency "JPY"
    # Picking the currency can move focus to the select (Firefox does), which
    # closes the row and its example; back in the amount it shows again.
    amount.click
    assert_selector "[data-money-field-target='amount'][placeholder='e.g. 1250+430']"
  end

  test "a caller's own placeholder stays while the row is open" do
    visit new_credit_card_path
    field = find_field("account[accountable_attributes][minimum_payment]")
    field.click
    within(field.ancestor("[data-controller='money-field']")) do
      find("button[aria-label='Show calculator']").click
      assert_selector "button[aria-label='Add']"
    end

    assert_selector "input[name='account[accountable_attributes][minimum_payment]'][placeholder='100']"
  end

  test "the row comes back after a Turbo morph resets the field's markup" do
    amount = find("[data-money-field-target='amount']")
    amount.click
    find("button[aria-label='Show calculator']").click
    assert_selector "button[aria-label='Add']"

    # What a morph does to the row: the server's closed, inert markup, with
    # focus still in the amount.
    execute_script <<~JS
      const row = document.querySelector("[data-money-field-target='operators']")
      row.removeAttribute("data-expanded")
      row.inert = true
      row.dispatchEvent(new CustomEvent("turbo:morph-element", { bubbles: true }))
    JS

    assert_selector "[data-money-field-target='operators'][data-expanded]:not([inert])", visible: :all
    assert_selector "button[aria-label='Hide calculator']"
  end

  test "= also evaluates a click without a press, as assistive technology sends it" do
    amount = find("[data-money-field-target='amount']")
    amount.click
    find("button[aria-label='Show calculator']").click
    amount.send_keys "12.50+4.30"

    execute_script("document.querySelector(\"button[aria-label='Calculate']\").click()")

    assert_selector("[data-money-field-target='amount']") { |input| input.value == "16.80" }
  end

  test "operators insert once on a click without a press, and once on a real click" do
    amount = find("[data-money-field-target='amount']")
    amount.click
    find("button[aria-label='Show calculator']").click
    amount.send_keys "12"

    # Assistive technology: a click alone, with detail 0.
    execute_script("document.querySelector(\"button[aria-label='Add']\").click()")
    assert_selector("[data-money-field-target='amount']") { |input| input.value == "12+" }

    amount.send_keys "4"
    # A pointer press inserts on mousedown; its click must not insert again.
    find("button[aria-label='Multiply']").click
    assert_selector("[data-money-field-target='amount']") { |input| input.value == "12+4*" }
  end

  test "Enter and Space on an operator button insert it once" do
    amount = find("[data-money-field-target='amount']")
    amount.click
    find("button[aria-label='Show calculator']").click
    amount.send_keys "12"

    # Focus on the button leaves the amount, which normalizes "12" to "12.00"
    # (as Tab to the button does); the key then inserts one operator.
    find("button[aria-label='Add']").send_keys(:enter)
    assert_selector("[data-money-field-target='amount']") { |input| input.value == "12.00+" }

    amount.send_keys "4"
    find("button[aria-label='Subtract']").send_keys(:space)
    assert_selector("[data-money-field-target='amount']") { |input| input.value == "16.00-" }
  end

  test "an operator glyph typed into the amount is read as its operator" do
    amount = find("[data-money-field-target='amount']")
    amount.send_keys "12×4"

    assert_selector("[data-money-field-target='amount']") { |input| input.value == "12*4" }
    assert_selector "[data-money-field-target='preview']", exact_text: "= 48.00"
    submitted = page.evaluate_script(<<~JS, amount)
      (function (input) { return new FormData(input.form).get(input.name) })(arguments[0])
    JS
    assert_equal "48.00", submitted
  end

  test "the letter x typed between numbers multiplies" do
    amount = find("[data-money-field-target='amount']")
    amount.send_keys "12x4"

    assert_selector("[data-money-field-target='amount']") { |input| input.value == "12*4" }
    assert_selector "[data-money-field-target='preview']", exact_text: "= 48.00"
  end

  test "parentheses group part of an expression" do
    amount = find("[data-money-field-target='amount']")
    amount.send_keys "2*(3+4"

    # The group still open previews as if it were closed.
    assert_selector "[data-money-field-target='preview']", exact_text: "= 14.00"

    amount.send_keys ")+1"
    assert_selector "[data-money-field-target='preview']", exact_text: "= 15.00"
    assert_selector "[data-money-field-target='hint']", text: "", exact_text: true, visible: :all

    amount.send_keys :tab
    assert_selector("[data-money-field-target='amount']") { |input| input.value == "15.00" }
  end

  test "an expression that cannot be read says so under the amount, whatever its length" do
    amount = find("[data-money-field-target='amount']")
    amount.send_keys "1+2+3+4+5+6+7+8+9+10+11+12+13+14+15)"

    assert_equal false, page.evaluate_script("arguments[0].validity.valid", amount)
    hint = find("[data-money-field-target='hint']", exact_text: "Not a valid amount")
    assert_selector "[data-money-field-target='preview']", text: "", exact_text: true, visible: :all
    # The hint has its own line, so the amount keeps the width of its row.
    assert_operator hint.rect.y, :>, amount.rect.y + amount.rect.height - 1

    amount.send_keys :backspace
    assert_selector "[data-money-field-target='hint']", text: "", exact_text: true, visible: :all
    assert_selector "[data-money-field-target='preview']", exact_text: "= 120.00"
  end

  test "a character the field does not take shows why instead of nothing happening" do
    amount = find("[data-money-field-target='amount']")
    amount.send_keys "12+4a"

    assert_selector("[data-money-field-target='amount']") { |input| input.value == "12+4" }
    assert_selector "[data-money-field-target='hint']", exact_text: "Numbers, + − × ÷ and ( ) only"
    # The result stays next to the amount, and privacy mode blurs only it.
    assert_selector "[data-money-field-target='preview'].privacy-sensitive", exact_text: "= 16.00"
    assert_no_selector "[data-money-field-target='hint'].privacy-sensitive", visible: :all

    # The next accepted keystroke replaces the hint.
    amount.send_keys "3"
    assert_selector "[data-money-field-target='hint']", text: "", exact_text: true, visible: :all
  end

  # calculator: false renders no button, operator row or result slot and
  # marks the field as taking a plain number; this turns a rendered field
  # into one.
  test "a field without the calculator takes a plain number and says why" do
    execute_script(<<~JS)
      const field = document.querySelector("[data-controller~='money-field']")
      field.querySelectorAll("[data-money-field-target='preview'], [data-money-field-target='toggle'], [data-money-field-target='operators']")
        .forEach((element) => element.remove())
      field.dataset.moneyFieldRejectedNumberHintValue = "Numbers only"
      field.dataset.moneyFieldCalculatorValue = "false"
    JS
    amount = find("[data-money-field-target='amount']")

    # A typed operator stays, the field invalid until it is removed: dropped,
    # "1", "+", "2" would read as 12.
    amount.send_keys "-12+"
    assert_selector("[data-money-field-target='amount']") { |input| input.value == "-12+" }
    assert_selector "[data-money-field-target='amount']:invalid"
    assert_selector "[data-money-field-target='hint']", exact_text: "Numbers only"
    amount.send_keys :backspace
    assert_selector "[data-money-field-target='amount']:valid"

    amount.send_keys "5-"
    assert_selector("[data-money-field-target='amount']") { |input| input.value == "-125-" }
    assert_selector "[data-money-field-target='hint']", exact_text: "Numbers only"
    amount.send_keys :backspace

    amount.send_keys ".5"
    assert_selector "[data-money-field-target='hint']", text: "", exact_text: true, visible: :all
    amount.send_keys :tab
    assert_selector("[data-money-field-target='amount']") { |input| input.value == "-125.50" }

    # A second minus, even in front of the first one, stays flagged too.
    execute_script(<<~JS)
      const input = document.querySelector("[data-money-field-target='amount']")
      input.focus()
      input.setSelectionRange(0, 0)
    JS
    amount.send_keys "-"
    assert_selector("[data-money-field-target='amount']") { |input| input.value == "--125.50" }
    assert_selector "[data-money-field-target='amount']:invalid"
    assert_selector "[data-money-field-target='hint']", exact_text: "Numbers only"
    amount.send_keys :backspace
    assert_selector("[data-money-field-target='amount']") { |input| input.value == "-125.50" }

    # Paste follows the same rule: an expression is refused, a number is taken.
    assert paste_into_amount("1+2"), "an expression paste should be refused"
    assert paste_into_amount("--12"), "a doubled minus should be refused"
    assert_selector("[data-money-field-target='amount']") { |input| input.value == "-125.50" }
    assert_selector "[data-money-field-target='hint']", exact_text: "Numbers only"

    execute_script("document.querySelector(\"[data-money-field-target='amount']\").select()")
    paste_into_amount("-12.5")
    assert_selector("[data-money-field-target='amount']") { |input| input.value == "-12.50" }

    # A typographic minus is a minus, pasted or dropped; a dropped expression
    # is refused like a pasted one (a dropped "+1" is read as 1, as a paste).
    execute_script("document.querySelector(\"[data-money-field-target='amount']\").select()")
    paste_into_amount("\u22127.25")
    assert_selector("[data-money-field-target='amount']") { |input| input.value == "-7.25" }
    dropped = evaluate_script(<<~JS)
      (() => {
        const input = document.querySelector("[data-money-field-target='amount']")
        const data = new DataTransfer()
        data.setData("text/plain", "1+2")
        const event = new InputEvent("beforeinput", { inputType: "insertFromDrop", dataTransfer: data, bubbles: true, cancelable: true })
        return !input.dispatchEvent(event)
      })()
    JS
    assert dropped, "a dropped expression should be refused"
    assert_selector "[data-money-field-target='hint']", exact_text: "Numbers only"

    # Text set some other way with a typographic minus is a plain number too;
    # an expression is invalid and says so in the field.
    execute_script(<<~JS)
      const input = document.querySelector("[data-money-field-target='amount']")
      input.value = "\u22125"
      input.dispatchEvent(new Event("input", { bubbles: true }))
    JS
    assert_selector "[data-money-field-target='amount']:valid"
    execute_script(<<~JS)
      const input = document.querySelector("[data-money-field-target='amount']")
      input.value = "3+1"
      input.dispatchEvent(new Event("input", { bubbles: true }))
    JS
    assert_selector "[data-money-field-target='amount']:invalid"
    assert_selector "[data-money-field-target='hint']", exact_text: "Numbers only"

    # An expression that arrives without typing or pasting (autofill, undo)
    # is flagged on leaving the field, not worked out.
    execute_script(<<~JS)
      const input = document.querySelector("[data-money-field-target='amount']")
      input.focus()
      input.value = "12+3"
      input.dispatchEvent(new Event("input", { bubbles: true }))
    JS
    amount.send_keys :tab
    assert_selector("[data-money-field-target='amount']") { |input| input.value == "12+3" }
    assert_selector "[data-money-field-target='amount']:invalid"

    # A currency switch does not work it out either.
    find("select[name='entry[currency]']").find("option[value='EUR']").select_option
    assert_selector "[data-money-field-separator-currency-value='EUR']"
    assert_selector("[data-money-field-target='amount']") { |input| input.value == "12+3" }
    assert_selector "[data-money-field-target='amount']:invalid"

    # Text set with no input event at all is checked on leaving the field.
    execute_script(<<~JS)
      const input = document.querySelector("[data-money-field-target='amount']")
      input.focus()
      input.value = "5"
      input.dispatchEvent(new Event("input", { bubbles: true }))
      input.value = "7+1"
    JS
    amount.send_keys :tab
    assert_selector "[data-money-field-target='amount']:invalid"

    # It is also checked again on submit, which stops the form.
    blocked, message = evaluate_script(<<~JS)
      (() => {
        const input = document.querySelector("[data-money-field-target='amount']")
        input.value = "5"
        input.dispatchEvent(new Event("input", { bubbles: true }))
        input.value = "12+4"
        const submit = new Event("submit", { bubbles: true, cancelable: true })
        input.form.dispatchEvent(submit)
        return [submit.defaultPrevented, input.validationMessage]
      })()
    JS
    assert blocked, "the form should not submit an unread expression"
    refute_empty message
  end

  test "a second decimal point in one number shows why it was not taken" do
    amount = find("[data-money-field-target='amount']")
    amount.send_keys "12.5."

    assert_selector("[data-money-field-target='amount']") { |input| input.value == "12.5" }
    assert_selector "[data-money-field-target='hint']", exact_text: "One decimal point per number"

    # The hint fades on its own.
    assert_selector "[data-money-field-target='hint']", text: "", exact_text: true, visible: :all, wait: 4
  end

  test "a click alone on the calculator button from outside the field opens the row" do
    # Focus starts on the field before the amount, as after a Tab.
    page.execute_script(<<~JS)
      const amount = document.querySelector("[data-money-field-target='amount']")
      const fields = [...amount.form.querySelectorAll("input:not([type=hidden]), select, button")]
      fields[fields.indexOf(amount) - 1]?.focus()
      document.querySelector("button[aria-label='Show calculator']").click()
    JS

    assert_selector "[data-money-field-target='operators'][data-expanded]:not([inert])"
    assert_selector "[data-money-field-target='toggle'][aria-expanded='true']"
  end

  test "a held press keeps the row and the result in place until its click" do
    amount = find("[data-money-field-target='amount']")
    amount.click
    find("button[aria-label='Show calculator']").click
    amount.send_keys "12.50+4.30"
    assert_selector "[data-money-field-target='preview']", exact_text: "= 16.80"

    # Press somewhere else and hold it past the one-second fallback: focus
    # leaves (the amount evaluates to 16.80), but nothing below may move yet.
    state = evaluate_async_script <<~JS
      const done = arguments[0]
      document.body.dispatchEvent(new PointerEvent("pointerdown", { bubbles: true }))
      document.activeElement.blur()
      setTimeout(() => done({
        preview: document.querySelector("[data-money-field-target='preview']").textContent,
        expanded: document.querySelector("[data-money-field-target='operators']").hasAttribute("data-expanded")
      }), 1300)
    JS
    assert_equal({ "preview" => "= 16.80", "expanded" => true }, state)

    # Released, but its click may still follow within the grace time.
    expanded = evaluate_async_script <<~JS
      const done = arguments[0]
      document.body.dispatchEvent(new PointerEvent("pointerup", { bubbles: true }))
      setTimeout(() => done(
        document.querySelector("[data-money-field-target='operators']").hasAttribute("data-expanded")
      ), 400)
    JS
    assert expanded

    execute_script("document.body.click()")
    assert_selector "[data-money-field-target='operators']:not([data-expanded])", visible: :all
    assert_selector "[data-money-field-target='preview']", text: "", exact_text: true, visible: :all
  end

  test "the bracket buttons build a group" do
    amount = find("[data-money-field-target='amount']")
    amount.click
    find("button[aria-label='Show calculator']").click

    amount.send_keys "2"
    find("button[aria-label='Multiply']").click
    find("button[aria-label='Open bracket']").click
    amount.send_keys "3"
    find("button[aria-label='Add']").click
    amount.send_keys "4"
    find("button[aria-label='Close bracket']").click

    assert_selector("[data-money-field-target='amount']") { |input| input.value == "2*(3+4)" }
    assert_selector "[data-money-field-target='preview']", exact_text: "= 14.00"
    assert_selector "[data-money-field-target='amount']:focus"
  end

  test "a bracket left open is named after leaving, = or Enter, never completed" do
    amount = find("[data-money-field-target='amount']")
    amount.click
    find("button[aria-label='Show calculator']").click
    amount.send_keys "2*(3+4"
    # While typing, the open group previews as if closed.
    assert_selector "[data-money-field-target='preview']", exact_text: "= 14.00"

    find("button[aria-label='Calculate']").click
    assert_finished_with_hint "2*(3+4", "Close the bracket"

    amount.send_keys ")"
    assert_selector "[data-money-field-target='hint']", text: "", exact_text: true, visible: :all
    amount.send_keys :backspace, :enter
    assert_finished_with_hint "2*(3+4", "Close the bracket"
    assert_current_path new_transaction_path

    amount.send_keys :tab
    assert_finished_with_hint "2*(3+4", "Close the bracket"

    # Back in the field, the text is being typed again and previews as before.
    amount.click
    assert_selector "[data-money-field-target='preview']", exact_text: "= 14.00"
    assert_selector "[data-money-field-target='hint']", text: "", exact_text: true, visible: :all
    amount.send_keys ")"
    assert_selector "[data-money-field-target='preview']", exact_text: "= 14.00"
  end

  test "a trailing operator or separator is named after leaving, never dropped" do
    amount = find("[data-money-field-target='amount']")
    [ "12+", "12+4*", "2*(3+", "12−" ].each do |text|
      amount.fill_in with: ""
      amount.send_keys text
      amount.send_keys :tab
      assert_finished_with_hint text.tr("−", "-"), "Finish the expression"
    end

    # A trailing separator reads on its own ("12."), so it is no hint.
    amount.fill_in with: ""
    amount.send_keys "12+4.", :tab
    assert_selector("[data-money-field-target='amount']") { |input| input.value == "16.00" }
    assert_selector "[data-money-field-target='hint']", text: "", exact_text: true, visible: :all

    # More closing brackets than opening ones cannot be finished by adding.
    amount.fill_in with: ""
    amount.send_keys "(2+3))", :tab
    assert_finished_with_hint "(2+3))", "Not a valid amount"
  end

  test "parentheses and other expressions round exactly like the bare amount" do
    amount = find("[data-money-field-target='amount']")
    tiny = "0.0049999999999999999999"
    [ tiny, "(#{tiny})", "#{tiny}+0", "#{tiny}*1" ].each do |text|
      amount.fill_in with: ""
      amount.send_keys text
      if text.match?(/[+*]/)
        assert_selector "[data-money-field-target='preview']", exact_text: "= 0.00"
      end
      # The submitted value, read before leaving the field.
      assert_equal "0.00", submitted_amount, text
      amount.send_keys :tab
      assert_selector("[data-money-field-target='amount']") { |input| input.value == "0.00" }
    end
  end

  test "a pasted group reads as the same text typed, in every currency" do
    amount = find("[data-money-field-target='amount']")
    { "USD" => [ "(25)", "+(25)", "( 25 )", "(25.50)" ],
      "EUR" => [ "(25)", "+(25)", "( 25 )", "(25,50)", "(25.50)" ],
      "JPY" => [ "(25)", "+(25)", "( 25 )" ] }.each do |currency, texts|
      choose_currency currency
      texts.each do |text|
        amount.fill_in with: ""
        amount.send_keys text, :tab
        typed = submitted_amount

        amount.fill_in with: ""
        paste_into amount, text
        amount.send_keys :tab
        assert_equal typed, submitted_amount, "#{currency} #{text}"
        assert_operator typed.to_d, :>, 0, "#{currency} #{text}"
      end
    end
  end

  test "pasted parentheses with a currency symbol or grouping stay negative" do
    amount = find("[data-money-field-target='amount']")
    { "$(25)" => "-25.00", "(1,200.00)" => "-1200.00", "(1,200)" => "-1200.00", "(25) €" => "-25.00" }.each do |text, value|
      amount.fill_in with: ""
      paste_into amount, text
      assert_selector("[data-money-field-target='amount']") { |input| input.value == value }
    end
  end

  private
    # Returns whether the page refused the paste (called preventDefault).
    def paste_into_amount(text)
      page.driver.browser.execute_script(<<~JS, text)
        const input = document.querySelector("[data-money-field-target='amount']")
        const data = new DataTransfer()
        data.setData("text/plain", arguments[0])
        const event = Object.defineProperty(new ClipboardEvent("paste", { bubbles: true, cancelable: true }), "clipboardData", { value: data })
        return !input.dispatchEvent(event)
      JS
    end

    def choose_currency(code)
      find("select[name='entry[currency]']").find("option[value='#{code}']").select_option
      assert_selector "[data-money-field-separator-currency-value='#{code}']"
    end

    def assert_finished_with_hint(value, hint)
      assert_selector("[data-money-field-target='amount']") { |input| input.value == value }
      assert_selector "[data-money-field-target='hint']", exact_text: hint
      assert_selector "[data-money-field-target='preview']", text: "", exact_text: true, visible: :all
      assert_selector "[data-money-field-target='amount']:invalid"
    end

    # The value the form submits, after the field's own formdata handler.
    def submitted_amount
      page.evaluate_script(<<~JS)
        new FormData(document.querySelector("[data-money-field-target='amount']").form).get("entry[amount]")
      JS
    end

    # Fires a real paste event, as for text copied from a statement.
    # clipboardData is set on the event, not passed to it: Firefox ignores it
    # in the ClipboardEvent constructor.
    def paste_into(input, text)
      page.execute_script(<<~JS, input, text)
        const [input, text] = arguments
        const data = new DataTransfer()
        data.setData("text/plain", text)
        input.focus()
        if (input.dispatchEvent(Object.defineProperty(new ClipboardEvent("paste", { bubbles: true, cancelable: true }), "clipboardData", { value: data }))) {
          input.setRangeText(text, input.selectionStart, input.selectionEnd, "end")
          input.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: "insertFromPaste" }))
        }
      JS
    end
end
