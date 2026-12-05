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
      "(0,125)" => "0.13", "-(-25)" => "25.00", "+(-25)" => "-25.00", "((25))" => "25.00",
      # Typing cannot produce a currency symbol or grouped thousands: a statement's minus.
      "$(0,125)" => "-0.13", "(1,200.00)" => "-1200.00", "20,000" => "20000.00"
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
    assert_selector(:field, "Cost per Share") { |input| input.value == "0.000000000116415321826934814453" }
    assert_equal true, page.evaluate_script("arguments[0].validity.valid", price)

    price.fill_in with: ""
    price.send_keys "99999999999999.001"
    assert_equal false, page.evaluate_script("arguments[0].validity.valid", price)
    assert_match "99999999999999", page.evaluate_script("arguments[0].validationMessage", price)

    price.fill_in with: ""
    price.send_keys "99999999999999"
    assert_equal true, page.evaluate_script("arguments[0].validity.valid", price)
  end

  private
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
    def paste_into(input, text)
      page.execute_script(<<~JS, input, text)
        const [input, text] = arguments
        const data = new DataTransfer()
        data.setData("text/plain", text)
        input.focus()
        if (input.dispatchEvent(new ClipboardEvent("paste", { clipboardData: data, bubbles: true, cancelable: true }))) {
          input.setRangeText(text, input.selectionStart, input.selectionEnd, "end")
          input.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: "insertFromPaste" }))
        }
      JS
    end
end
