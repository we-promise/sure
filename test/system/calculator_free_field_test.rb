require "application_system_test_case"

# A field without the calculator (here a loan's interest rate) takes a plain
# number the way a money field takes an amount: a pasted statement amount is
# read, and whatever cannot be read, typed or set some other way, stays in the
# field marked invalid with a hint.
class CalculatorFreeFieldTest < ApplicationSystemTestCase
  RATE = "input[name='account[accountable_attributes][interest_rate]']"

  setup do
    sign_in users(:family_admin)
    visit edit_loan_url(accounts(:loan))
    # Script-set values and pastes below need the field's controller.
    page.document.synchronize do
      connected = evaluate_script(<<~JS, find(RATE))
        !!window.Stimulus.getControllerForElementAndIdentifier(arguments[0].closest("[data-controller~='money-field']"), "money-field")
      JS
      raise Capybara::ExpectationNotMet, "money field not connected" unless connected
    end
  end

  test "a pasted statement amount is read with the field's separator" do
    # One separator before three digits is the decimal point here, as when
    # typed, whether or not a symbol or sign came with it.
    # The decimal point is shown as it was pasted, as a typed one is kept.
    { "$1,234" => "1,234", "+1,234" => "1,234", "1 234,567" => "1234,567", "1 234" => "1234.000",
      "\u221212.5" => "-12.500", "$-7" => "-7.000", "1.500.000" => "1500000.000",
      # Typing reads no brackets here, so they are the statement's minus.
      "(12)" => "-12.000", "( 12 )" => "-12.000", "+(12)" => "-12.000", "$(1,5)" => "-1,500" }.each do |pasted, shown|
      paste_into_rate(pasted, clear: true)
      assert_selector(RATE) { |input| input.value == shown }
    end
  end

  test "a number pasted into the middle of one must leave a plain number" do
    paste_into_rate("0.7", clear: true)
    # At the caret, not over a selection: "-0,100" after "0.700" is no number.
    refused = execute_script(<<~JS, find(RATE))
      const input = arguments[0]
      input.focus()
      input.setSelectionRange(input.value.length, input.value.length)
      const data = new DataTransfer()
      data.setData("text/plain", "-0,100")
      return !input.dispatchEvent(Object.defineProperty(new ClipboardEvent("paste", { bubbles: true, cancelable: true }), "clipboardData", { value: data }))
    JS
    assert refused
    assert_selector(RATE) { |input| input.value == "0.700" }
    assert_selector "[data-money-field-target='hint']", exact_text: "Numbers only"
  end

  test "a paste at the caret that would add a second decimal point is refused" do
    paste_into_rate("0.7", clear: true)
    [ "2.5", "-$1,234", "1,5" ].each do |text|
      refused = execute_script(<<~JS, find(RATE), text)
        const [input, text] = arguments
        input.focus()
        input.setSelectionRange(input.value.length, input.value.length)
        const data = new DataTransfer()
        data.setData("text/plain", text)
        return !input.dispatchEvent(Object.defineProperty(new ClipboardEvent("paste", { bubbles: true, cancelable: true }), "clipboardData", { value: data }))
      JS
      assert refused, text
      assert_selector(RATE) { |input| input.value == "0.700" }
      assert_selector "[data-money-field-target='hint']", exact_text: "Numbers only"
    end
  end

  test "a paste goes at the cursor or over the selection, and must leave a plain number" do
    paste_into_rate("0.7", clear: true)
    # [selection start, selection end, pasted, result]; nil result: refused.
    [ [ 0, 5, "2.5", "2.500" ], [ 0, 0, "1", "10.700" ], [ 2, 2, "5", "0.5700" ], [ 5, 5, "-1", nil ] ].each do |from, to, text, result|
      page.execute_script(<<~JS, find(RATE), from, to, text)
        const [input, from, to, text] = arguments
        input.value = "0.700"
        input.focus()
        input.setSelectionRange(from, to)
        const data = new DataTransfer()
        data.setData("text/plain", text)
        if (input.dispatchEvent(Object.defineProperty(new ClipboardEvent("paste", { bubbles: true, cancelable: true }), "clipboardData", { value: data }))) {
          input.setRangeText(text, input.selectionStart, input.selectionEnd, "end")
        }
      JS
      assert_selector(RATE) { |input| input.value == (result || "0.700") }
    end
  end

  test "a drop that carries its text in event.data is read like a paste" do
    find(RATE).fill_in with: ""
    dropped = execute_script(<<~JS, find(RATE))
      const input = arguments[0]
      const event = new InputEvent("beforeinput", { inputType: "insertFromDrop", data: "$2,5", bubbles: true, cancelable: true })
      return !input.dispatchEvent(event)
    JS
    assert dropped
    assert_selector(RATE) { |input| input.value == "2,500" }
  end

  test "a drop that would leave an operator here is refused" do
    paste_into_rate("0.7", clear: true)
    assert_selector(RATE) { |input| input.value == "0.700" }
    # "+1" read as a paste is 1, but put in after "0.700" its "+" is the
    # operator, which a field without the calculator does not take.
    execute_script(<<~JS, find(RATE))
      const input = arguments[0]
      input.focus()
      const data = new DataTransfer()
      data.setData("text/plain", "+1")
      if (input.dispatchEvent(new InputEvent("beforeinput", { inputType: "insertFromDrop", dataTransfer: data, bubbles: true, cancelable: true }))) {
        input.setRangeText("+1", input.value.length, input.value.length, "select")
        input.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: "insertFromDrop" }))
      }
    JS
    assert_selector(RATE) { |input| input.value == "0.700" }
    assert_selector "#{RATE}:valid"
    assert_selector "[data-money-field-target='hint']", exact_text: "Numbers only"
  end

  test "a submit checks every field set without an input event, not only the first" do
    insurance = "input[name='account[accountable_attributes][insurance_rate]']"
    # Otherwise valid, so the browser's own check lets the submit through.
    find("input[name='account[accountable_attributes][initial_balance]']").fill_in(with: "1000")
    # Both set by a script, so their validity is stale until checked again.
    execute_script(<<~JS, find(RATE), find(insurance))
      arguments[0].value = "12+3"
      arguments[1].value = "1+2"
    JS
    assert_selector "#{insurance}:valid"
    execute_script("arguments[0].form.requestSubmit()", find(RATE))
    # Not sent, and both fields flagged, not only the one whose guard ran.
    assert_selector "#{RATE}:invalid"
    assert_selector "#{insurance}:invalid"
    assert_current_path edit_loan_path(accounts(:loan))
  end

  test "a character the rate cannot take stays, typed, and blocks saving until removed" do
    find("input[name='account[accountable_attributes][initial_balance]']").fill_in(with: "1000")
    rate = find(RATE)
    # Separate keystrokes, as a user types them: an operator, a letter, a
    # second decimal point.
    # A second decimal point is made of number characters, so it is named as
    # an amount that cannot be read, as any other unreadable one is.
    {
      %w[1 + 2] => [ "1+2", "Numbers only" ],
      %w[1 a 2] => [ "1a2", "Numbers only" ],
      %w[4 . 0 . 5] => [ "4.0.5", "Not a valid amount" ]
    }.each do |keys, (typed, hint)|
      rate.fill_in with: ""
      keys.each { |key| rate.send_keys key }
      assert_selector(RATE) { |input| input.value == typed }
      assert_selector "#{RATE}:invalid"
      within(rate.ancestor("[data-controller~='money-field']")) do
        assert_selector "[data-money-field-target='hint']", exact_text: hint
      end
    end

    # Saving is blocked while it is there.
    rate.fill_in with: ""
    %w[1 + 2].each { |key| rate.send_keys key }
    execute_script("arguments[0].form.requestSubmit()", rate)
    assert_current_path edit_loan_path(accounts(:loan))
    assert_selector "#{RATE}:invalid"

    # Removed, the rate reads again.
    rate.send_keys :left, :backspace
    assert_selector(RATE) { |input| input.value == "12" }
    assert_selector "#{RATE}:valid"
  end

  test "digits pasted over part of a rate keep their leading zeros" do
    paste_into_rate("4", clear: true)
    assert_selector(RATE) { |input| input.value == "4.000" }
    # The maintainer's case: "000" selected in 4.000 and "005" pasted.
    execute_script(<<~JS, find(RATE))
      const input = arguments[0]
      input.focus()
      input.setSelectionRange(2, 5)
      const data = new DataTransfer()
      data.setData("text/plain", "005")
      if (input.dispatchEvent(Object.defineProperty(new ClipboardEvent("paste", { bubbles: true, cancelable: true }), "clipboardData", { value: data }))) {
        input.setRangeText("005", input.selectionStart, input.selectionEnd, "end")
        input.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: "insertFromPaste" }))
      }
    JS
    assert_selector(RATE) { |input| input.value == "4.005" }
    assert_selector "#{RATE}:valid"
    submitted = evaluate_script("new FormData(arguments[0].form).get(arguments[0].name)", find(RATE))
    assert_equal BigDecimal("4.005"), BigDecimal(submitted)
  end

  test "one submit checks the form's money fields once" do
    find("input[name='account[accountable_attributes][initial_balance]']").fill_in(with: "1000")
    count = execute_script(<<~JS, find(RATE))
      const form = arguments[0].form
      let checks = 0
      form.addEventListener("money-field:revalidate", () => { checks += 1 })
      // Kept from leaving the page; runs after the money fields' guards.
      form.addEventListener("submit", (event) => event.preventDefault(), { once: true })
      form.requestSubmit()
      return checks
    JS
    # One check, by the first guard, however many money fields the form has.
    assert_operator page.all("[data-controller~='money-field']", visible: :all).size, :>, 1
    assert_equal 1, count
  end

  test "a typographic minus left in the field can still be edited" do
    find(RATE).fill_in with: ""
    paste_into_rate("\u22120,100", clear: true)
    rate = find(RATE)
    execute_script("arguments[0].setSelectionRange(arguments[0].value.length, arguments[0].value.length)", rate)
    rate.send_keys "1"
    assert_selector(RATE) { |input| input.value.end_with?("1") }
    assert_selector "[data-money-field-target='hint']", text: "", exact_text: true, visible: :all
  end

  test "a dropped statement amount is read like a pasted one" do
    find(RATE).fill_in with: ""
    dropped = execute_script(<<~JS, find(RATE))
      const input = arguments[0]
      const data = new DataTransfer()
      data.setData("text/plain", "$2,5")
      const event = new InputEvent("beforeinput", { inputType: "insertFromDrop", dataTransfer: data, bubbles: true, cancelable: true })
      return !input.dispatchEvent(event)
    JS
    assert dropped
    assert_selector(RATE) { |input| input.value == "2,500" }
  end

  test "a pasted expression or doubled sign is refused with a hint" do
    paste_into_rate("4.5", clear: true)
    %w[1+2 --12 -(12) (12)(3) 1e3 abc].each do |pasted|
      assert paste_into_rate(pasted, clear: false), "#{pasted} should be refused"
      assert_selector(RATE) { |input| input.value == "4.500" }
    end
    assert_selector "[data-money-field-target='hint']", exact_text: "Numbers only"
  end

  test "a space inside a typed number stays and is invalid, around it it is fine" do
    rate = find(RATE)
    rate.fill_in with: ""
    rate.send_keys " 5 "
    assert_selector(RATE) { |input| input.value == " 5 " }
    assert_selector "#{RATE}:valid"
    rate.send_keys "1"
    assert_selector(RATE) { |input| input.value == " 5 1" }
    assert_selector "#{RATE}:invalid"
    assert_selector "[data-money-field-target='hint']", exact_text: "Numbers only"
  end

  test "a space inside a number set some other way is invalid with a hint" do
    # As autofill does it: into the focused field, with an input event.
    execute_script(<<~JS, find(RATE))
      arguments[0].focus()
      arguments[0].value = "1 000"
      arguments[0].dispatchEvent(new Event("input", { bubbles: true }))
    JS
    assert_selector "#{RATE}:invalid"
    within(find(RATE).ancestor("[data-controller~='money-field']")) do
      assert_selector "[data-money-field-target='hint']", exact_text: "Numbers only", wait: 5
    end
  end

  private
    def paste_into_rate(text, clear:)
      execute_script(<<~JS, find(RATE), text, clear)
        const [input, text, clear] = arguments
        input.focus()
        if (clear) { input.value = ""; input.dispatchEvent(new Event("input", { bubbles: true })) }
        input.select()
        const data = new DataTransfer()
        data.setData("text/plain", text)
        const event = Object.defineProperty(new ClipboardEvent("paste", { bubbles: true, cancelable: true }), "clipboardData", { value: data })
        if (input.dispatchEvent(event)) {
          input.setRangeText(text, input.selectionStart, input.selectionEnd, "end")
          input.dispatchEvent(new InputEvent("input", { inputType: "insertFromPaste", data: text, bubbles: true }))
          return false
        }
        return true
      JS
    end
end
