require "application_system_test_case"

# The value a money field writes back, checks against its bounds and submits
# is one exact value, and a paste reads as the same text typed: the cases a
# maintainer review found, in real forms.
class MoneyFieldExactValueTest < ApplicationSystemTestCase
  AMOUNT = "[data-money-field-target='amount']".freeze

  setup do
    @user = users(:family_admin)
    # Goals (the consumption form below) sit behind the preview gate.
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    sign_in @user
  end

  test "a pasted group or signed group reads as the same text typed" do
    visit new_transaction_path
    amount = find(AMOUNT)
    {
      # A typed comma is kept, so a pasted one is too.
      "(0,125)" => "0,13", "-(-25)" => "25.00", "+(-25)" => "-25.00", "((25))" => "25.00",
      # Typing cannot produce a currency symbol or grouped thousands: a statement's minus.
      "$(0,125)" => "-0,13", "(1,200.00)" => "-1200.00", "20,000" => "20000.00"
    }.each do |text, value|
      amount.fill_in with: ""
      paste_into amount, text
      assert_selector(AMOUNT) { |input| input.value == value }
    end

    choose_currency "JPY"
    { "(1500.00)" => "1500", "(1,200)" => "1200", "¥(1,200)" => "-1200" }.each do |text, value|
      amount.fill_in with: ""
      paste_into amount, text
      assert_selector(AMOUNT) { |input| input.value == value }
    end
  end

  test "a long pasted literal rounds on its digits before the minimum is checked" do
    goal = goals(:vacation_italy)
    visit consume_goal_path(goal)
    amount = find("input[name='amount']")

    paste_into amount, "0.00499999999999999999999999999999999"
    assert_selector("input[name='amount']") { |input| input.value == "0.00" }
    assert_equal false, page.evaluate_script("arguments[0].validity.valid", amount)

    amount.fill_in with: ""
    paste_into amount, "0.00500000000000000000000000000000001"
    assert_selector("input[name='amount']") { |input| input.value == "0.01" }
    assert_equal true, page.evaluate_script("arguments[0].validity.valid", amount)
  end

  test "an unrounded field writes a long quotient it can read again, and checks its maximum exactly" do
    visit trade_path(entries(:trade))
    price = find_field("Cost per Share")
    keep_from_saving(price)

    price.fill_in with: ""
    price.send_keys "1/8589934592", :tab
    # Rounded to fit one typed number (exact where a typed number is longer).
    assert_selector(:field, "Cost per Share") { |input| input.value.start_with?("0.000000000116415321826934814453") }
    assert_equal true, page.evaluate_script("arguments[0].validity.valid", price)

    price.fill_in with: ""
    price.send_keys "99999999999999.001"
    assert_equal false, page.evaluate_script("arguments[0].validity.valid", price)
    assert_match "99999999999999", page.evaluate_script("arguments[0].validationMessage", price)

    price.fill_in with: ""
    price.send_keys "99999999999999"
    assert_equal true, page.evaluate_script("arguments[0].validity.valid", price)
  end

  test "dropped text reads as pasted, and text that is no amount is refused with a hint" do
    visit new_transaction_path
    amount = find(AMOUNT)
    # A drop is read like a paste here: as typed where typing reads it, as a
    # statement amount where a currency symbol says so.
    drop_into amount, "-(-25)"
    assert_selector(AMOUNT) { |input| input.value == "25.00" }

    set_by_script amount, ""
    # A statement's "$(25)" is -25, as pasting it gives.
    drop_into amount, "$(25)"
    assert_selector(AMOUNT) { |input| input.value == "-25.00" }

    drop_into amount, "abc"
    assert_selector(AMOUNT) { |input| input.value == "-25.00" }
    assert_selector "[data-money-field-target='hint']", exact_text: "Numbers, + − × ÷ and ( ) only"
  end

  test "a grouped number dropped after a sign or into an expression reads as pasted there" do
    visit new_transaction_path
    amount = find(AMOUNT)
    # "1,234" in USD is grouping when pasted; dropped after "-" or into
    # "100+" it was read as typed text (1.234) instead.
    [ [ "-", "-1234" ], [ "100+", "100+1234" ] ].each do |typed, expected|
      set_by_script amount, typed
      drop_into amount, "1,234"
      assert_selector(AMOUNT) { |input| input.value == expected }

      set_by_script amount, typed
      paste_into amount, "1,234"
      assert_selector(AMOUNT) { |input| input.value == expected }
    end
  end

  test "a pasted or dropped number goes in at the caret as typing it would read" do
    visit new_transaction_path
    amount = find(AMOUNT)
    # An explicit "+" is the operator after an operand, not a sign to drop.
    # "12." is an operand too, so "12.+4" takes a paste at the caret.
    [ [ "12+4", "+5", "12+4+5", "= 21.00" ], [ "12.+4", "5", "12.+45", "= 57.00" ], [ "12+", "+5", "12+5", "= 17.00" ] ].each do |typed, inserted, expected, preview|
      %i[paste_into drop_into].each do |insert|
        set_by_script amount, typed
        execute_script("arguments[0].setSelectionRange(arguments[0].value.length, arguments[0].value.length)", amount)
        send(insert, amount, inserted)
        assert_selector(AMOUNT) { |input| input.value == expected }
        assert_selector "[data-money-field-target='preview']", exact_text: preview
      end
    end
  end

  test "digits pasted or dropped over part of a number keep their leading zeros" do
    visit new_transaction_path
    amount = find(AMOUNT)
    %i[paste_into drop_into].each do |insert|
      # "000" of "1+0.000" selected (a paste) or the caret at its end after
      # deleting it (a drop goes where it lands): "005" completes 0.005.
      set_by_script amount, insert == :paste_into ? "1+0.000" : "1+0."
      execute_script("arguments[0].setSelectionRange(4, arguments[0].value.length)", amount)
      send(insert, amount, "005")
      assert_selector(AMOUNT) { |input| input.value == "1+0.005" }
      # Sent rounded to the cent: 1.01, where 1+0.5 would be 1.50.
      assert_equal "1.01", submitted(amount) if insert == :paste_into
    end
  end

  test "a long pasted operand is rounded to what a typed number holds, or refused if it cannot join" do
    visit new_transaction_path
    amount = find(AMOUNT)
    long = "0.123456789012345678901234567890123456789012345"
    %i[paste_into drop_into].each do |insert|
      set_by_script amount, "1+"
      execute_script("arguments[0].setSelectionRange(2, 2)", amount)
      send(insert, amount, long)
      # Rounded at the 38th decimal, the most one typed number holds here.
      assert_selector(AMOUNT) { |input| input.value == "1+0.12345678901234567890123456789012345679" }
      assert_selector "#{AMOUNT}:valid"

      # Joined to digits already there it would be one number too long to
      # read: the expression is left as it was, with a hint.
      set_by_script amount, "1+#{'2' * 38}"
      send(insert, amount, "1234")
      assert_selector(AMOUNT) { |input| input.value == "1+#{'2' * 38}" }
      assert_selector "[data-money-field-target='hint']", exact_text: "Not a valid amount"
    end
  end

  test "an amount dropped after a sign or into an expression reads as pasted there" do
    visit new_transaction_path
    amount = find(AMOUNT)
    [ [ "-", "-1234.56" ], [ "100+", "100+1234.56" ] ].each do |typed, expected|
      set_by_script amount, typed
      drop_into amount, "$1,234.56"
      assert_selector(AMOUNT) { |input| input.value == expected }

      # The same as pasting it there.
      set_by_script amount, typed
      paste_into amount, "$1,234.56"
      assert_selector(AMOUNT) { |input| input.value == expected }
    end
    assert_selector "[data-money-field-target='preview']", exact_text: "= 1334.56"
  end

  test "a value set by script is checked like a typed one" do
    visit trade_path(entries(:trade))
    price = find_field("Cost per Share")
    keep_from_saving(price)
    set_by_script price, "99999999999999.001"
    assert_equal false, page.evaluate_script("arguments[0].validity.valid", price)
    assert_match "99999999999999", page.evaluate_script("arguments[0].validationMessage", price)

    # Longer than one typed number: not read, so the browser blocks the submit.
    set_by_script price, "0.00499999999999999999999999999999999999999999"
    assert_equal false, page.evaluate_script("arguments[0].validity.valid", price)
  end

  test "letters and exponents are never read, typed or pasted" do
    visit new_transaction_path
    amount = find(AMOUNT)
    # An exponent marker is entered as typed here, so "1e3" shows as invalid
    # instead of being read as 13 or 1000.
    amount.send_keys "1e3", :tab
    assert_selector(AMOUNT) { |input| input.value == "1e3" }
    assert_selector "[data-money-field-target='hint']", exact_text: "Not a valid amount"
    assert_equal false, page.evaluate_script("arguments[0].validity.valid", amount)

    [ "1e3", "1E-7", "12abc" ].each do |text|
      amount.fill_in with: ""
      paste_into amount, text
      amount.send_keys :tab
      assert_selector(AMOUNT) { |input| input.value == text }
      assert_selector "[data-money-field-target='hint']", exact_text: "Not a valid amount"
      assert_equal false, page.evaluate_script("arguments[0].validity.valid", amount)
    end
  end

  test "Enter without leaving the field submits the exact text next to the bounds" do
    # The goal consumption form: the amount is its only required field; its
    # minimum is 0.01 and its maximum what is left of the goal.
    goal = goals(:vacation_italy)
    left = (goal.target_amount.to_d - goal.consumed_amount.to_d).round(2)
    visit consume_goal_path(goal)
    amount = find("input[name='amount']")
    record_submits(amount)
    { "#{left.to_s('F')}0049999999999999999" => format("%.2f", left),
      "(0.0149999999999999999999)*1" => "0.01", "0.0150000000000000000001" => "0.02" }.each do |text, sent|
      amount.fill_in with: ""
      amount.send_keys text, :enter
      assert_equal sent, page.evaluate_script("window.submittedAmounts.pop()"), text
    end
    # Over the maximum once rounded, and under the minimum once rounded.
    [ "#{(left + BigDecimal('0.005')).to_s('F')}", "0.0049999999999999999999" ].each do |text|
      amount.fill_in with: ""
      amount.send_keys text, :enter
      assert_nil page.evaluate_script("window.submittedAmounts.pop()"), text
      assert_equal false, page.evaluate_script("arguments[0].validity.valid", amount), text
    end
  end

  test "the old currency's precision holds while a switch is loading" do
    # Leaving the field rounds it with USD's 2 decimals; nothing rounds it to
    # JPY's 0 until the switch has loaded. 10.24 tells the two apart, and the
    # largest amount shows the bound is checked on the same text. While the
    # switch loads the amount is sent unrounded, without trailing zeros.
    [ [ "10.24", "10.24", "10" ], [ "99999999999999.004", "99999999999999", "99999999999999" ] ].each do |typed, pending, landed|
      visit new_transaction_path
      amount = find(AMOUNT)
      amount.send_keys typed
      page.execute_script(<<~JS)
        const fetch = window.fetch
        window.releaseCurrency = null
        window.fetch = (url, ...rest) => {
          if (!String(url).includes("/currencies/")) return fetch(url, ...rest)
          return new Promise((resolve) => { window.releaseCurrency = () => resolve(fetch(url, ...rest)) })
        }
      JS
      find("select[name='entry[currency]']").find("option[value='JPY']").select_option
      assert_equal pending, submitted(amount), typed
      assert_equal true, page.evaluate_script("arguments[0].validity.valid", amount), typed

      page.execute_script("window.releaseCurrency()")
      assert_selector "[data-money-field-separator-currency-value='JPY']"
      assert_equal landed, submitted(amount), typed
    end
  end

  test "an unrounded fee keeps its digits through a currency switch" do
    visit account_path(accounts(:investment), tab: "holdings")
    click_on "New activity"
    fee = find_field("Transaction fee")
    fee.fill_in with: "0.005"
    fee.send_keys :tab
    assert_selector(:field, "Transaction fee") { |input| input.value == "0.005" }

    find("select[name='model[currency]']").find("option[value='EUR']").select_option
    assert_selector "[data-money-field-separator-currency-value='EUR']", count: 2
    assert_selector(:field, "Transaction fee") { |input| input.value == "0.005" }
  end

  test "a paste into an expression goes in at the caret, as typing it would" do
    visit new_transaction_path
    amount = find(AMOUNT)
    amount.send_keys "12.50+"
    paste_into amount, "4.30"
    assert_selector(AMOUNT) { |input| input.value == "12.50+4.30" }
    assert_selector "[data-money-field-target='preview']", exact_text: "= 16.80"

    amount.fill_in with: ""
    amount.send_keys "100-"
    paste_into amount, "$1,234.56"
    assert_selector(AMOUNT) { |input| input.value == "100-1234.56" }
  end

  test "a pasted amount keeps its decimal comma, as a typed one does" do
    visit new_transaction_path
    choose_currency "EUR"
    amount = find(AMOUNT)
    { "12,505" => "12,51", "1.234,56" => "1234,56", "12.50" => "12.50" }.each do |text, value|
      amount.fill_in with: ""
      paste_into amount, text
      assert_selector(AMOUNT) { |input| input.value == value }
    end
  end

  test "a grouped amount with two minuses is refused, not read as typed" do
    visit new_transaction_path
    amount = find(AMOUNT)
    paste_into amount, "-(1,200)"
    assert_selector(AMOUNT) { |input| input.value == "" }
    assert_selector "[data-money-field-target='hint']", exact_text: "Not a valid amount"
  end

  # A field that saves on "change" (a decimal setting) must not get one from
  # the paste itself: the amount may still be edited.
  test "a paste fires no change until the field is left, as typing does" do
    visit new_transaction_path
    amount = find(AMOUNT)
    page.execute_script(<<~JS, amount)
      window.changes = []
      arguments[0].addEventListener("change", (event) => window.changes.push(event.target.value))
    JS
    paste_into amount, "0.2"
    page.execute_script("arguments[0].setRangeText('5', 3, 3, 'end'); arguments[0].dispatchEvent(new InputEvent('input', { bubbles: true }))", amount)
    assert_equal [], page.evaluate_script("window.changes")

    amount.send_keys :tab
    assert_selector(AMOUNT) { |input| input.value == "0.25" }
    assert_equal [ "0.25" ], page.evaluate_script("window.changes")
  end

  test "a paste into an expression while a switch loads keeps the expression" do
    visit new_transaction_path
    amount = find(AMOUNT)
    amount.send_keys "100-"
    page.execute_script(<<~JS)
      const fetch = window.fetch
      window.fetch = (url, ...rest) => {
        if (!String(url).includes("/currencies/")) return fetch(url, ...rest)
        return new Promise((resolve) => { window.releaseCurrency = () => resolve(fetch(url, ...rest)) })
      }
    JS
    find("select[name='entry[currency]']").find("option[value='EUR']").select_option
    page.execute_script("const i = arguments[0]; i.focus(); i.setSelectionRange(i.value.length, i.value.length)", amount)
    paste_into amount, "1,234"
    assert_selector(AMOUNT) { |input| input.value == "100-1234" }

    page.execute_script("window.releaseCurrency()")
    assert_selector "[data-money-field-separator-currency-value='EUR']"
    assert_equal BigDecimal("-1134"), BigDecimal(submitted(amount))
  end

  test "a paste into an expression goes in at the cursor or over the selection, wherever that is" do
    visit new_transaction_path
    amount = find(AMOUNT)
    # [text, selection start, selection end, pasted, result]
    [
      [ "12.50+4.30", 0, 0, "10", "1012.50+4.30" ],         # at the start
      [ "12.50+4.30", 6, 6, "10", "12.50+104.30" ],         # after the operator
      [ "12.50+4.30", 2, 2, "10", "1210.50+4.30" ],         # inside a number
      [ "12.50+4.30", 10, 10, "10", "12.50+4.3010" ],       # at the end
      [ "12.50+4.30", 6, 10, "10", "12.50+10" ],            # over a selected operand
      [ "12.50+4.30", 0, 10, "10", "10.00" ],               # over everything
      [ "2*(3+", 5, 5, "$1,234.56", "2*(3+1234.56" ],       # a statement amount
      [ "12.50", 2, 2, "10", "10.00" ]                      # a plain amount is replaced
    ].each do |text, from, to, pasted, result|
      page.execute_script(<<~JS, amount, text, from, to)
        const [input, text, from, to] = arguments
        input.value = text
        input.focus()
        input.setSelectionRange(from, to)
      JS
      paste_into amount, pasted
      assert_selector(AMOUNT) { |input| input.value == result }
    end
  end

  test "a paste right after a sign, an operator or a bracket goes in at the cursor" do
    visit new_transaction_path
    amount = find(AMOUNT)
    # [text, selection start, selection end, pasted, value when left]
    [
      [ "-", 1, 1, "25", "-25.00" ],
      [ "-25", 1, 3, "30", "-30.00" ],
      [ "-1200.00", 1, 8, "900", "-900.00" ],
      [ "\u2212", 1, 1, "25", "-25.00" ],        # a typographic minus
      [ "\u2013", 1, 1, "25", "-25.00" ],        # an en dash
      [ "(", 1, 1, "25", "(25" ],                # a lone opening bracket: left open, never closed for you
      [ "-1200.00", 0, 8, "900", "900.00" ]      # the whole text selected is replaced
    ].each do |text, from, to, pasted, left|
      page.execute_script(<<~JS, amount, text, from, to)
        const [input, text, from, to] = arguments
        input.value = text
        input.focus()
        input.setSelectionRange(from, to)
      JS
      paste_into amount, pasted
      amount.send_keys :tab
      assert_selector "[data-money-field-target='amount']:not(:focus)"
      assert_equal left, amount.value, "#{text.inspect} + #{pasted}"
    end

    # As typed: "-" followed by "-25" is two signs, which typing does not read either.
    amount.fill_in with: ""
    amount.send_keys "-"
    paste_into amount, "-25"
    assert_selector(AMOUNT) { |input| input.value == "--25" }
    amount.send_keys :tab
    assert_selector(AMOUNT) { |input| input.value == "--25" }
    assert_equal false, page.evaluate_script("arguments[0].validity.valid", amount)
  end

  test "dropped glyphs go in where they are dropped, read as operators" do
    visit new_transaction_path
    amount = find(AMOUNT)
    amount.send_keys "12"
    # The selection is at the start; the text is dropped at the end, where the
    # browser puts it once the drop is not intercepted.
    page.execute_script(<<~JS, amount)
      const input = arguments[0]
      input.setSelectionRange(0, 0)
      const data = new DataTransfer()
      data.setData("text/plain", "\u00d74")
      if (input.dispatchEvent(new InputEvent("beforeinput", { inputType: "insertFromDrop", dataTransfer: data, bubbles: true, cancelable: true }))) {
        input.setRangeText("\u00d74", input.value.length, input.value.length, "end")
        input.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: "insertFromDrop" }))
      }
    JS
    assert_selector(AMOUNT) { |input| input.value == "12*4" }
    assert_selector "[data-money-field-target='preview']", exact_text: "= 48.00"
  end

  test "dropped text into an expression goes where it is dropped" do
    visit new_transaction_path
    amount = find(AMOUNT)
    amount.send_keys "12.50+"
    page.execute_script(<<~JS, amount)
      const input = arguments[0]
      input.setSelectionRange(input.value.length, input.value.length)
      const data = new DataTransfer()
      data.setData("text/plain", "4.30")
      if (input.dispatchEvent(new InputEvent("beforeinput", { inputType: "insertFromDrop", dataTransfer: data, bubbles: true, cancelable: true }))) {
        input.setRangeText("4.30", input.selectionStart, input.selectionEnd, "end")
        input.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: "insertFromDrop" }))
      }
    JS
    assert_selector(AMOUNT) { |input| input.value == "12.50+4.30" }
    assert_selector "[data-money-field-target='preview']", exact_text: "= 16.80"
  end

  test "a paste into an expression while a switch loads is read with the previous currency" do
    visit new_transaction_path
    find("select[name='entry[currency]']").find("option[value='EUR']").select_option
    assert_selector "[data-money-field-separator-currency-value='EUR']"
    amount = find(AMOUNT)
    amount.send_keys "100-"
    page.execute_script(<<~JS)
      const fetch = window.originalFetch ||= window.fetch
      window.fetch = (url, ...rest) => {
        if (!String(url).includes("/currencies/")) return fetch(url, ...rest)
        return new Promise((resolve) => { window.releaseCurrency = () => resolve(fetch(url, ...rest)) })
      }
    JS
    find("select[name='entry[currency]']").find("option[value='USD']").select_option
    page.execute_script("const i = arguments[0]; i.focus(); i.setSelectionRange(i.value.length, i.value.length)", amount)
    # Still read as a euro amount until the switch lands: "1,234" is 1.234.
    paste_into amount, "1,234"
    assert_selector(AMOUNT) { |input| input.value == "100-1,234" }

    # When the switch lands, 100 - 1.234 is written with USD's two decimals.
    page.execute_script("window.releaseCurrency()")
    assert_selector "[data-money-field-separator-currency-value='USD']"
    assert_equal BigDecimal("98.77"), BigDecimal(submitted(amount))

    # Dropped there instead, it is read the same way.
    page.execute_script("window.fetch = window.originalFetch")
    choose_currency "EUR"
    set_by_script amount, ""
    amount.send_keys "100-"
    page.execute_script(<<~JS)
      const fetch = window.originalFetch ||= window.fetch
      window.fetch = (url, ...rest) => {
        if (!String(url).includes("/currencies/")) return fetch(url, ...rest)
        return new Promise((resolve) => { window.releaseCurrency = () => resolve(fetch(url, ...rest)) })
      }
    JS
    find("select[name='entry[currency]']").find("option[value='USD']").select_option
    drop_into amount, "1,234"
    assert_selector(AMOUNT) { |input| input.value == "100-1,234" }
    page.execute_script("window.releaseCurrency()")
    assert_selector "[data-money-field-separator-currency-value='USD']"
    assert_equal BigDecimal("98.77"), BigDecimal(submitted(amount))
  end

  test "a held paste stays held through edits next to it, and is read with the new precision" do
    visit new_transaction_path
    find("select[name='entry[currency]']").find("option[value='EUR']").select_option
    assert_selector "[data-money-field-separator-currency-value='EUR']"
    amount = find(AMOUNT)

    # [currency, typed before the paste, pasted, typed after it, landed text]
    [ [ "USD", "100+", "1,234", "+2", "1336.00" ], [ "CLP", "2*", "1,234", "", "2468" ], [ "USD", "12+4", "+1,234", "", "1250.00" ],
      [ "USD", "100+", "1,234", "5", nil ] ].each do |currency, before, pasted, after, landed|
      set_by_script(amount, "")
      page.execute_script(<<~JS)
        const fetch = window.originalFetch ||= window.fetch
        window.fetch = (url, ...rest) => {
          if (!String(url).includes("/currencies/")) return fetch(url, ...rest)
          return new Promise((resolve) => { window.releaseCurrency = () => resolve(fetch(url, ...rest)) })
        }
      JS
      find("select[name='entry[currency]']").find("option[value='#{currency}']").select_option
      amount.send_keys before
      paste_into amount, pasted
      amount.send_keys after unless after.empty?

      page.execute_script("window.releaseCurrency()")
      assert_selector "[data-money-field-separator-currency-value='#{currency}']"
      if landed
        # "+2" typed after the paste left the pasted number alone: still
        # USD's 1234. In CLP the held "1,234" is grouping, as a paste there.
        # A pasted "+" after an operand stays the operator (12+4+1234).
        assert_selector(AMOUNT) { |input| input.value == landed }
      else
        # "5" typed onto the pasted number makes it typed text: "1,2345"
        # reads as typed, 1.2345, not as a paste, and keeps its comma.
        assert_selector(AMOUNT) { |input| input.value == "101,23" }
      end

      page.execute_script("window.fetch = window.originalFetch")
      find("select[name='entry[currency]']").find("option[value='EUR']").select_option
      assert_selector "[data-money-field-separator-currency-value='EUR']"
    end
  end

  test "every paste held for one lookup is read as a paste when it lands" do
    visit new_transaction_path
    choose_currency "EUR"
    amount = find(AMOUNT)
    hold_lookup
    find("select[name='entry[currency]']").find("option[value='USD']").select_option
    # Typed for USD, with two pastes held in it.
    amount.send_keys "100+"
    paste_into amount, "1,234"
    amount.send_keys "+"
    paste_into amount, "2,345"
    assert_selector(AMOUNT) { |input| input.value == "100+1,234+2,345" }
    page.execute_script("window.releaseCurrency()")
    assert_selector "[data-money-field-separator-currency-value='USD']"
    # 100 + 1234 + 2345, not the first paste read as typed (1.234).
    assert_selector(AMOUNT) { |input| input.value == "3679.00" }
  end

  test "operands typed before a switch are the new currency's once retyped or a factor" do
    # [typed for JPY, then typed for USD, landed text]
    [ [ "1,234+", [ [ :control, "a" ], "1,234+100" ], "101,23" ], [ "(150.000)*", [ "12" ], "1800.00" ],
      # A signed factor ("*+1,234") is a factor too.
      [ "2*+1,234+", [ "1" ], "3,47" ] ].each do |before, after, landed|
      visit new_transaction_path
      choose_currency "JPY"
      amount = find(AMOUNT)
      amount.send_keys before
      hold_lookup
      find("select[name='entry[currency]']").find("option[value='USD']").select_option
      amount.send_keys(*after)
      page.execute_script("window.releaseCurrency()")
      assert_selector "[data-money-field-separator-currency-value='USD']"
      # Retyped, "1,234" is USD's typed 1.234; a bracketed factor is never
      # grouping, so 150.000 is 150, not 150000.
      assert_selector(AMOUNT) { |input| input.value == landed }
      page.execute_script("window.fetch = window.originalFetch")
    end
  end

  test "operands typed before a switch keep their reading when the text is added to" do
    visit new_transaction_path
    choose_currency "JPY"
    amount = find(AMOUNT)
    # "1,234+" typed for JPY is 1234 plus something.
    amount.send_keys "1,234+"
    hold_lookup
    find("select[name='entry[currency]']").find("option[value='USD']").select_option
    paste_into amount, "100"
    assert_selector(AMOUNT) { |input| input.value == "1,234+100" }
    page.execute_script("window.releaseCurrency()")
    assert_selector "[data-money-field-separator-currency-value='USD']"
    # 1234 + 100, not USD's typed reading of "1,234" (1.234).
    assert_selector(AMOUNT) { |input| input.value == "1334.00" }
  end

  test "text typed after a failed lookup keeps its reading through more failed lookups" do
    visit new_transaction_path
    choose_currency "JPY"
    amount = find(AMOUNT)
    # Lookups fail until the test lets them through.
    page.execute_script(<<~JS)
      const fetch = window.originalFetch ||= window.fetch
      window.failLookups = true
      window.fetch = (url, ...rest) => {
        if (!String(url).includes("/currencies/") || !window.failLookups) return fetch(url, ...rest)
        return Promise.reject(new TypeError("offline")).finally(() => setTimeout(() => { window.lookupsFailed = (window.lookupsFailed || 0) + 1 }, 0))
      }
    JS
    find("select[name='entry[currency]']").find("option[value='USD']").select_option
    Timeout.timeout(Capybara.default_max_wait_time) { sleep 0.05 until page.evaluate_script("window.lookupsFailed") == 1 }
    # Typed after the failed lookup: the unhinted reading, 1.234.
    amount.send_keys "1.234"
    find("select[name='entry[currency]']").find("option[value='EUR']").select_option
    Timeout.timeout(Capybara.default_max_wait_time) { sleep 0.05 until page.evaluate_script("window.lookupsFailed") == 2 }
    # Not edited since, and this lookup lands.
    page.execute_script("window.failLookups = false")
    find("select[name='entry[currency]']").find("option[value='USD']").select_option
    assert_selector "[data-money-field-separator-currency-value='USD']"
    # Still 1.234, not JPY's grouping reading (1234).
    assert_selector(AMOUNT) { |input| input.value == "1.23" }
  end

  test "a paste held for a lookup that its paste reading refuses stays refused" do
    visit new_transaction_path
    choose_currency "EUR"
    amount = find(AMOUNT)
    hold_lookup
    find("select[name='entry[currency]']").find("option[value='USD']").select_option
    # Two minuses: refused as a statement amount, though typing would read
    # it (-1.20 in USD). Held, as it reads both ways, until USD lands.
    paste_into amount, "-(1,200)"
    page.execute_script("window.releaseCurrency()")
    assert_selector "[data-money-field-separator-currency-value='USD']"
    assert_selector(AMOUNT) { |input| input.value == "-(1,200)" }
    assert_selector "#{AMOUNT}:invalid"

    # Still refused until it is edited.
    amount.send_keys :backspace
    assert_selector(AMOUNT) { |input| input.value == "-(1,200" }
  end

  test "a lookup that lands after it was given up does not count as failed for the next switch" do
    visit new_transaction_path
    amount = find(AMOUNT)
    hold_lookup
    find("select[name='entry[currency]']").find("option[value='JPY']").select_option
    # Given up after five seconds, then it lands after all.
    sleep 5.5
    page.execute_script("window.releaseCurrency()")
    assert_selector "[data-money-field-separator-currency-value='JPY']"
    page.execute_script("window.fetch = window.originalFetch")

    # Typed for JPY, which rejects this grouping; a switch to EUR must not
    # read it with the unhinted rules of a failed lookup (150*12 = 1800).
    amount.fill_in with: ""
    amount.send_keys "150.000*12"
    find("select[name='entry[currency]']").find("option[value='EUR']").select_option
    assert_selector "[data-money-field-separator-currency-value='EUR']"
    assert_selector(AMOUNT) { |input| input.value == "150.000*12" }
    assert_selector "#{AMOUNT}:invalid"
  end

  test "text retyped to the same while a switch loads still waits for the new currency" do
    visit new_transaction_path
    amount = find(AMOUNT)
    amount.send_keys "1.23"
    page.execute_script(<<~JS)
      const fetch = window.fetch
      window.fetch = (url, ...rest) => {
        if (!String(url).includes("/currencies/")) return fetch(url, ...rest)
        return new Promise((resolve) => { window.releaseCurrency = () => resolve(fetch(url, ...rest)) })
      }
    JS
    find("select[name='entry[currency]']").find("option[value='JPY']").select_option
    assert_selector "#{AMOUNT}:valid"
    # Typed again, the same text is the user's for JPY now, so it waits.
    amount.send_keys [ :control, "a" ], "1.23"
    assert_selector(AMOUNT) { |input| input.value == "1.23" }
    assert_selector "#{AMOUNT}:invalid"
    page.execute_script("window.releaseCurrency()")
    assert_selector "[data-money-field-separator-currency-value='JPY']"
  end

  test "a paste waiting for its lookup keeps waiting on a restored copy of the page" do
    visit new_transaction_path
    find("select[name='entry[currency]']").find("option[value='EUR']").select_option
    assert_selector "[data-money-field-separator-currency-value='EUR']"
    page.execute_script(<<~JS)
      const fetch = window.fetch
      window.heldLookups = []
      window.fetch = (url, ...rest) => {
        if (!String(url).includes("/currencies/")) return fetch(url, ...rest)
        return new Promise((resolve) => window.heldLookups.push(() => resolve(fetch(url, ...rest))))
      }
    JS
    find("select[name='entry[currency]']").find("option[value='JPY']").select_option
    amount = find(AMOUNT)
    amount.fill_in with: ""
    paste_into amount, "1.234"
    assert_selector(AMOUNT) { |input| input.value == "1.234" }

    # Turbo restores a cached copy on back navigation: a clone of the form
    # with its values, and a new controller.
    page.execute_script(<<~JS)
      window.heldLookups = []
      const form = document.querySelector("#{AMOUNT}").form
      const copy = form.cloneNode(true)
      form.querySelectorAll("select").forEach((select, i) => { copy.querySelectorAll("select")[i].value = select.value })
      form.replaceWith(copy)
    JS
    assert_selector(AMOUNT) { |input| input.value == "1.234" }
    # Still a paste waiting for JPY's rules, so not read yet.
    assert_selector "#{AMOUNT}:invalid"

    # The restored copy starts JPY's lookup again on its own.
    assert_operator page.evaluate_script("window.heldLookups.length"), :>=, 1
    page.execute_script("window.heldLookups.forEach((release) => release())")
    assert_selector "[data-money-field-separator-currency-value='JPY']"
    # Read as a paste with JPY's rules once they land: grouping, 1234.
    assert_selector(AMOUNT) { |input| input.value == "1234" }
  end

  test "text typed before a switch keeps its reading on a restored copy of the page" do
    visit new_transaction_path
    choose_currency "EUR"
    amount = find(AMOUNT)
    amount.send_keys "12.50"
    hold_lookup
    find("select[name='entry[currency]']").find("option[value='JPY']").select_option
    # Restored while JPY's lookup is out, the amount not edited since.
    page.execute_script(<<~JS)
      const form = document.querySelector("#{AMOUNT}").form
      const copy = form.cloneNode(true)
      form.querySelectorAll("select").forEach((select, i) => { copy.querySelectorAll("select")[i].value = select.value })
      form.replaceWith(copy)
    JS
    # Not rewritten with the still-installed euro comma.
    assert_selector(AMOUNT) { |input| input.value == "12.50" }
    page.execute_script("window.releaseCurrency()")
    assert_selector "[data-money-field-separator-currency-value='JPY']"
    # Read as typed for EUR, rounded to JPY's whole number.
    assert_selector(AMOUNT) { |input| input.value == "13" }
  end

  test "a restored copy of the page starts the lookup its currency was waiting for" do
    visit new_transaction_path
    find("select[name='entry[currency]']").find("option[value='EUR']").select_option
    assert_selector "[data-money-field-separator-currency-value='EUR']"
    page.execute_script(<<~JS)
      const fetch = window.fetch
      window.heldLookups = []
      window.fetch = (url, ...rest) => {
        if (!String(url).includes("/currencies/")) return fetch(url, ...rest)
        return new Promise((resolve) => window.heldLookups.push(() => resolve(fetch(url, ...rest))))
      }
    JS
    find("select[name='entry[currency]']").find("option[value='USD']").select_option
    amount = find(AMOUNT)
    amount.send_keys "1.234"
    assert_selector "#{AMOUNT}:invalid"

    # Turbo restores a cached copy on back navigation: a clone of the form
    # with its values, and a new controller; the old one's lookup is gone.
    page.execute_script(<<~JS)
      window.heldLookups = []
      const form = document.querySelector("#{AMOUNT}").form
      const copy = form.cloneNode(true)
      form.querySelectorAll("select").forEach((select, i) => { copy.querySelectorAll("select")[i].value = select.value })
      form.replaceWith(copy)
    JS
    # Still typed for USD, so still waiting for its rules.
    assert_selector "#{AMOUNT}:invalid"
    assert_operator page.evaluate_script("window.heldLookups.length"), :>=, 1

    page.execute_script("window.heldLookups.forEach((release) => release())")
    assert_selector "[data-money-field-separator-currency-value='USD']"
    # Read as typed for USD (1.234), not by EUR's grouping (1234).
    assert_selector(AMOUNT) { |input| input.value == "1.23" }
    assert_selector "#{AMOUNT}:valid"
  end

  test "a paste or drop after a sign or expression typed while a switch loads waits for the new currency" do
    visit new_transaction_path
    find("select[name='entry[currency]']").find("option[value='EUR']").select_option
    assert_selector "[data-money-field-separator-currency-value='EUR']"
    amount = find(AMOUNT)

    [ :paste_into, :drop_into ].product([ [ "", "1234.00" ], [ "-", "-1234.00" ], [ "100-", "-1134.00" ] ]).each do |insert, (typed, expected)|
      set_by_script(amount, "")
      page.execute_script(<<~JS)
        const fetch = window.originalFetch ||= window.fetch
        window.fetch = (url, ...rest) => {
          if (!String(url).includes("/currencies/")) return fetch(url, ...rest)
          return new Promise((resolve) => { window.releaseCurrency = () => resolve(fetch(url, ...rest)) })
        }
      JS
      find("select[name='entry[currency]']").find("option[value='USD']").select_option
      # Typed after the switch, so for USD, as is the paste that follows it.
      amount.send_keys typed unless typed.empty?
      send(insert, amount, "1,234")
      assert_selector(AMOUNT) { |input| input.value == "#{typed}1,234" }
      assert_selector "#{AMOUNT}:invalid"

      page.execute_script("window.releaseCurrency()")
      assert_selector "[data-money-field-separator-currency-value='USD']"
      # USD's paste reading, as for "1,234" pasted alone: 1234, not 1.234.
      assert_selector(AMOUNT) { |input| input.value == expected }
      assert_equal BigDecimal(expected), BigDecimal(submitted(amount))

      page.execute_script("window.fetch = window.originalFetch")
      find("select[name='entry[currency]']").find("option[value='EUR']").select_option
      assert_selector "[data-money-field-separator-currency-value='EUR']"
    end
  end

  private
    # Holds the next currency lookup until window.releaseCurrency().
    def hold_lookup
      page.execute_script(<<~JS)
        const fetch = window.originalFetch ||= window.fetch
        window.fetch = (url, ...rest) => {
          if (!String(url).includes("/currencies/")) return fetch(url, ...rest)
          return new Promise((resolve) => { window.releaseCurrency = () => resolve(fetch(url, ...rest)) })
        }
      JS
    end

    def set_by_script(input, text)
      page.execute_script(<<~JS, input, text)
        arguments[0].value = arguments[1]
        arguments[0].dispatchEvent(new Event("input", { bubbles: true }))
      JS
    end

    # The value the form would send, after the field's own formdata handler.
    def submitted(input)
      page.evaluate_script(<<~JS, input)
        (() => { const input = arguments[0]; return new FormData(input.form).get(input.name) })()
      JS
    end

    # Records what each submit would send, without leaving the page.
    def record_submits(input)
      page.execute_script(<<~JS, input)
        const input = arguments[0]
        window.submittedAmounts = []
        input.form.addEventListener("submit", (event) => {
          event.preventDefault()
          event.stopImmediatePropagation()
          window.submittedAmounts.push(new FormData(input.form).get(input.name))
        }, true)
      JS
    end

    # A real drop: the beforeinput the browser fires, then the text inserted.
    def drop_into(input, text)
      page.execute_script(<<~JS, input, text)
        const [input, text] = arguments
        input.focus()
        const data = new DataTransfer()
        data.setData("text/plain", text)
        const event = new InputEvent("beforeinput", { inputType: "insertFromDrop", dataTransfer: data, bubbles: true, cancelable: true })
        if (input.dispatchEvent(event)) {
          // Dropped at the end, and left selected, as the browser leaves it.
          const start = input.value.length
          input.setRangeText(text, start, start, "select")
          input.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: "insertFromDrop" }))
        }
      JS
    end

    def choose_currency(code)
      find("select[name='entry[currency]']").find("option[value='#{code}']").select_option
      assert_selector "[data-money-field-separator-currency-value='#{code}']"
    end

    # The trade drawer saves on change; this test only looks at the field.
    def keep_from_saving(input)
      page.execute_script(<<~JS, input)
        arguments[0].form.addEventListener("submit", (event) => event.preventDefault(), true)
        arguments[0].form.requestSubmit = () => {}
      JS
    end

    # Fires a real paste event, as for text copied from another field or a statement.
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
