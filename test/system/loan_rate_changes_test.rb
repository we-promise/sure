require "application_system_test_case"

# The rate-change rows share their input names ("rate_changes[][rate]"), and
# the server pairs each rate with its date by the order of the submitted
# entries. The rate is a decimal field, which rewrites its own entry to the
# dot form on submit; that rewrite must not collapse the other rows' rates.
class LoanRateChangesTest < ApplicationSystemTestCase
  RATE = "account[accountable_attributes][rate_changes][][rate]".freeze
  DATE = "account[accountable_attributes][rate_changes][][effective_date]".freeze

  setup do
    sign_in @user = users(:family_admin)
    @user.update!(show_sidebar: false, show_ai_sidebar: false, locale: "de")
    @account = accounts(:loan)
    @account.loan.update!(rate_type: "variable", start_date: Date.new(2026, 1, 1),
                          variable_rate_schedule: { "2026-04-01" => "7.25", "2026-07-01" => "6.5" })
  end

  test "every rate-change row submits its own rate in dot form, after its date" do
    visit edit_loan_url(@account)
    # Written with a dot for a submit without JavaScript, shown with the comma.
    assert_selector "input[name='#{RATE}'][value='7.25']", visible: :all
    assert_selector("input[name='#{RATE}']", visible: :all, match: :first) { |input| input.value == "7,25" }

    # new FormData(form) fires the same "formdata" event a submit does.
    expected = [ [ DATE, "2026-04-01" ], [ RATE, "7.250" ], [ DATE, "2026-07-01" ], [ RATE, "6.500" ] ]
    page.document.synchronize do
      raise Capybara::ExpectationNotMet, submitted_rate_rows.inspect unless submitted_rate_rows == expected
    end
  end

  # The paste parser reads "0.125" as grouping (125) in a German amount
  # field; a decimal field reads a pasted plain decimal as typed.
  test "a pasted plain decimal rate is read as typed, not as grouping" do
    visit edit_loan_url(@account)
    rate = find("input[name='account[accountable_attributes][interest_rate]']")
    rate.set("")
    page.execute_script(<<~JS, rate)
      const [input] = arguments
      const data = new DataTransfer()
      data.setData("text/plain", "0.125")
      input.focus()
      input.dispatchEvent(Object.defineProperty(new ClipboardEvent("paste", { bubbles: true, cancelable: true }), "clipboardData", { value: data }))
      if (input.value === "") input.value = "0.125"
      input.dispatchEvent(new Event("input", { bubbles: true }))
    JS
    submitted = page.evaluate_script(<<~JS, rate)
      (function (input) { return new FormData(input.form).get(input.name) })(arguments[0])
    JS
    assert_equal 0.125, submitted.to_d.to_f
  end

  # Squeezed into one line on a 390 px phone, the rate was about 60 px wide
  # and its result ran past the field; below sm the Remove button wraps.
  test "a rate-change row leaves the rate room on a phone" do
    # Sized through WebDriver, so the test runs in any supported browser.
    page.current_window.resize_to(390, 844)
    visit edit_loan_url(@account)
    assert_operator page.evaluate_script("window.innerWidth"), :<, 640, "the phone viewport is under the sm breakpoint"
    page.execute_script("document.querySelectorAll('[data-loan-rate-changes-target=section] details').forEach((d) => d.open = true)")

    rate = first("input[name='#{RATE}']")
    width = page.evaluate_script(<<~JS, rate)
      (function (input) { return input.closest("[data-controller='money-field']").getBoundingClientRect().width })(arguments[0])
    JS
    assert_operator width, :>=, 144, "rate field is only #{width}px wide"
  ensure
    reset_viewport
  end

  private
    def submitted_rate_rows
      page.evaluate_script(<<~JS)
        (() => {
          const form = document.querySelector("input[name='#{RATE}']").form
          return [...new FormData(form).entries()].filter(([key]) => key === "#{RATE}" || key === "#{DATE}")
        })()
      JS
    end
end
