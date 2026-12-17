require "application_system_test_case"

# Every amount input is the shared money field: a comma decimal or a simple
# expression is read the same way as on a new transaction, and the server gets
# a plain number.
class MoneyFieldsTest < ApplicationSystemTestCase
  include EntriesTestHelper
  include ActionView::RecordIdentifier

  setup do
    sign_in @user = users(:family_admin)
    @user.update!(show_sidebar: false, show_ai_sidebar: false)
  end

  # The server writes a saved euro amount with a dot, so a submit without
  # JavaScript reads it right; the field shows it with the comma, and an
  # unchanged save keeps the amount.
  test "a saved euro amount shows with a comma and saves unchanged" do
    eur = @user.family.accounts.create!(name: "EUR Savings", balance: 1_000, currency: "EUR", accountable: Depository.new)
    entry = eur.entries.create!(date: Date.current, amount: 12.5, currency: "EUR", name: "Bakery", entryable: Transaction.new)

    visit transaction_url(entry)
    assert_selector("input[name='entry[amount]']") { |input| input.value == "12,50" }
    submitted = 'new FormData(document.querySelector("input[name=\'entry[amount]\']").form).get("entry[amount]")'
    assert_equal "12.50", page.evaluate_script(submitted)
  end

  test "a transfer reads a comma decimal expression and comma fees" do
    visit transactions_url
    click_on "New transaction"
    click_on "Transfer"
    assert_text "New transfer"

    select_ds("From", accounts(:depository))
    select_ds("To", accounts(:credit_card))

    fill_in "transfer[amount]", with: "12,50+4,30"
    find("summary", text: /bank charges/i).click
    fill_in "transfer[source_fee_amount]", with: "1,25"
    fill_in "Date", with: Date.current

    click_button "Create transfer"

    within "#entry-group-#{Date.current}" do
      assert_text "Payment to"
    end
    transfer = Transfer.joins(outflow_transaction: :entry).where(entries: { account_id: accounts(:depository).id }).order(created_at: :desc).first
    assert_equal 16.80.to_d, transfer.outflow_transaction.entry.amount
    assert_equal 1.25.to_d, transfer.derived_source_fee_amount
  end

  test "a credit card's limit and minimum payment floor are read in the card's currency" do
    # A comma decimal in EUR; in JPY, which has no decimals, the dot groups
    # thousands.
    { "EUR" => [ "1234,56", "20,5", 1234.56, 20.5 ], "JPY" => [ "150.000", "1.500", 150_000, 1500 ] }.each do |currency, (limit, floor, saved_limit, saved_floor)|
      visit new_credit_card_path
      fill_in "account[name]", with: "#{currency} card"
      find("select[name='account[currency]']").find("option[value='#{currency}']").select_option
      assert_selector "input[name='account[accountable_attributes][credit_limit]']" do |input|
        input.ancestor("[data-controller~='money-field']")["data-money-field-separator-currency-value"] == currency
      end
      fill_in "account[balance]", with: "100"
      fill_in "account[accountable_attributes][credit_limit]", with: limit
      fill_in "account[accountable_attributes][minimum_payment_floor]", with: floor
      find("input[name='account[accountable_attributes][minimum_payment_floor]']").send_keys :tab
      find("form [type='submit']").click

      assert_no_selector "input[name='account[accountable_attributes][credit_limit]']"
      card = @user.family.accounts.find_by!(name: "#{currency} card").credit_card
      assert_equal BigDecimal(saved_limit.to_s), card.credit_limit, currency
      assert_equal BigDecimal(saved_floor.to_s), card.minimum_payment_floor, currency
    end
  end

  test "a credit card's rates are decimal fields with the locale's decimal comma" do
    @user.update!(locale: "de")
    card = accounts(:credit_card)
    visit edit_credit_card_path(card)
    fill_in "account[accountable_attributes][apr]", with: "19,9"
    fill_in "account[accountable_attributes][minimum_payment_percent]", with: "2,5"
    fill_in "account[accountable_attributes][intro_apr_expires_on]", with: Date.current + 6.months
    fill_in "account[accountable_attributes][after_intro_apr]", with: "24,99"
    find("input[name='account[accountable_attributes][after_intro_apr]']").send_keys :tab
    find("form [type='submit']").click

    assert_no_selector "input[name='account[accountable_attributes][apr]']"
    saved = card.reload.credit_card
    assert_equal BigDecimal("19.9"), saved.apr
    assert_equal BigDecimal("2.5"), saved.minimum_payment_percent
    assert_equal BigDecimal("24.99"), saved.after_intro_apr
  end

  test "a card's stored amounts keep their decimals in a currency without them" do
    account = @user.family.accounts.create!(
      name: "JPY card", balance: 1000, currency: "JPY",
      accountable: CreditCard.new(available_credit: 1234.56, credit_limit: 1234.56, minimum_payment: 56.78, minimum_payment_floor: 12.34, annual_fee: 0.5)
    )
    visit edit_credit_card_path(account)
    # Shown as stored, not rounded to JPY's whole yen.
    { "available_credit" => "1234.56", "credit_limit" => "1234.56", "minimum_payment" => "56.78",
      "minimum_payment_floor" => "12.34", "annual_fee" => "0.5" }.each do |field, shown|
      assert_equal shown, find_field("account[accountable_attributes][#{field}]").value, field
    end
    find("form [type='submit']").click
    assert_no_selector "input[name='account[accountable_attributes][credit_limit]']"

    # Saving without a change keeps them, and locks nothing against syncs.
    card = account.reload.credit_card
    assert_equal BigDecimal("1234.56"), card.credit_limit
    assert_equal BigDecimal("1234.56"), card.available_credit
    assert_equal BigDecimal("56.78"), card.minimum_payment
    assert_equal BigDecimal("12.34"), card.minimum_payment_floor
    assert_not card.locked?(:credit_limit), "an unchanged limit is not locked"
  end

  test "a card in a currency with three decimals saves unchanged" do
    account = @user.family.accounts.create!(
      name: "KWD card", balance: 1000, currency: "KWD",
      accountable: CreditCard.new(available_credit: 12.35, credit_limit: 500, minimum_payment: 1.5, minimum_payment_floor: 2, annual_fee: 0.25)
    )
    visit edit_credit_card_path(account)
    # Written with KWD's three decimals; the trailing zeros carry nothing, so
    # nothing is refused.
    assert_equal "12.350", find_field("account[accountable_attributes][available_credit]").value
    %w[available_credit credit_limit minimum_payment minimum_payment_floor annual_fee].each do |field|
      assert_selector "input[name='account[accountable_attributes][#{field}]']:valid"
    end
    find("form [type='submit']").click
    assert_no_selector "input[name='account[accountable_attributes][credit_limit]']"

    card = account.reload.credit_card
    assert_equal BigDecimal("12.35"), card.available_credit
    assert_equal BigDecimal("0.25"), card.annual_fee
  end

  test "a card's amount with more decimals than it stores is refused, not rounded" do
    account = @user.family.accounts.create!(
      name: "KWD card", balance: 1000, currency: "KWD", accountable: CreditCard.new(credit_limit: 500)
    )
    visit edit_credit_card_path(account)
    # KWD has three decimals; the card's columns store two.
    %w[available_credit credit_limit minimum_payment minimum_payment_floor annual_fee].each do |field|
      input = find_field("account[accountable_attributes][#{field}]")
      input.fill_in with: "12.345"
      input.send_keys :tab
      assert_selector "input[name='account[accountable_attributes][#{field}]']:invalid"
      assert_equal "Enter an amount with at most 2 decimal places.", input.evaluate_script("this.validationMessage"), field
      input.fill_in with: ""
    end

    find_field("account[accountable_attributes][credit_limit]").fill_in with: "12.345"
    find("form [type='submit']").click
    assert_selector "input[name='account[accountable_attributes][credit_limit]']:invalid"
    assert_equal BigDecimal("500"), account.reload.credit_card.credit_limit
  end

  test "a transfer's amount shows the currency of the account it leaves" do
    eur_account = @user.family.accounts.create!(name: "EUR Savings", balance: 1000, currency: "EUR", accountable: Depository.new)

    visit new_transfer_url

    amount_field = find_field("transfer[amount]").ancestor("[data-controller='money-field']")
    assert_selector "[data-money-field-target='symbol']", text: "$"

    select_ds("From", eur_account)

    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "€" }
  end

  test "text typed while a currency switch loads is read for the new currency" do
    jpy_account = @user.family.accounts.create!(name: "JPY Savings", balance: 100_000, currency: "JPY", accountable: Depository.new)

    visit new_transfer_url
    amount_field = find_field("transfer[amount]").ancestor("[data-controller='money-field']")
    select_ds("From", jpy_account)
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "¥" }

    # Hold the next currency lookup until the test releases it.
    page.execute_script(<<~JS)
      const originalFetch = window.fetch;
      window.heldCurrencyLookups = [];
      window.fetch = (url, ...rest) => {
        if (!String(url).includes("/currencies/")) return originalFetch(url, ...rest);
        return new Promise((resolve) => window.heldCurrencyLookups.push(() => resolve(originalFetch(url, ...rest))));
      };
    JS

    select_ds("From", accounts(:depository))
    fill_in "transfer[amount]", with: "1.234"
    # The amount and the source fee both follow the source account.
    assert_operator page.evaluate_script("window.heldCurrencyLookups.length"), :>=, 1

    submitted = 'new FormData(document.querySelector("input[name=\'transfer[amount]\']").form).get("transfer[amount]")'
    # Not JPY's grouping reading (1234): the text was typed for USD.
    assert_equal "1.234", page.evaluate_script(submitted)
    # Until USD's rules land the form is not sent, as they decide the reading.
    assert_selector "input[name='transfer[amount]']:invalid"

    page.execute_script("window.heldCurrencyLookups.forEach((release) => release())")
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "$" }
    assert_selector "input[name='transfer[amount]']:valid"
    assert_equal "1.23", find_field("transfer[amount]").value
    assert_equal "1.23", page.evaluate_script(submitted)
  end

  test "a transfer's exchange rate reads a comma decimal" do
    eur_account = @user.family.accounts.create!(name: "EUR Savings", balance: 1000, currency: "EUR", accountable: Depository.new)

    visit new_transfer_url
    select_ds("From", accounts(:depository))
    select_ds("To", eur_account)
    fill_in "transfer[amount]", with: "100"

    rate_field = find_field("transfer[exchange_rate]", visible: true)
    rate_field.fill_in(with: "1,1")

    assert_selector "[data-transfer-form-target='convertDestinationDisplay']", text: "110.00 EUR"
    submitted = 'new FormData(document.querySelector("input[name=\'transfer[exchange_rate]\']").form).get("transfer[exchange_rate]")'
    assert_equal "1.1", page.evaluate_script(submitted)
  end

  test "a transfer's exchange rate takes a dropped number as typed, as a pasted one" do
    eur_account = @user.family.accounts.create!(name: "EUR Savings", balance: 1000, currency: "EUR", accountable: Depository.new)

    visit new_transfer_url
    select_ds("From", accounts(:depository))
    select_ds("To", eur_account)
    fill_in "transfer[amount]", with: "100"
    rate_field = find_field("transfer[exchange_rate]", visible: true)
    submitted = 'new FormData(document.querySelector("input[name=\'transfer[exchange_rate]\']").form).get("transfer[exchange_rate]")'

    # A rate has no currency to tell "0,925" apart from grouping: it is
    # read as typed, the decimal 0.925, whether pasted or dropped.
    %w[paste drop].each do |how|
      rate_field.fill_in(with: "")
      page.execute_script(<<~JS, rate_field, how)
        const [input, how] = arguments
        input.focus()
        const data = new DataTransfer()
        data.setData("text/plain", "0,925")
        const event = how === "paste"
          ? Object.defineProperty(new ClipboardEvent("paste", { bubbles: true, cancelable: true }), "clipboardData", { value: data })
          : new InputEvent("beforeinput", { inputType: "insertFromDrop", dataTransfer: data, bubbles: true, cancelable: true })
        if (input.dispatchEvent(event)) {
          input.setRangeText("0,925", input.value.length, input.value.length, "select")
          input.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: how === "paste" ? "insertFromPaste" : "insertFromDrop" }))
        }
      JS
      assert_equal "0,925", rate_field.value, how
      assert_equal "0.925", page.evaluate_script(submitted), how
    end
  end

  test "a calculated rate survives a date without a market rate" do
    eur_account = @user.family.accounts.create!(name: "EUR Savings", balance: 1000, currency: "EUR", accountable: Depository.new)

    visit new_transfer_url
    select_ds("From", accounts(:depository))
    select_ds("To", eur_account)
    fill_in "transfer[amount]", with: "100"
    find("button[data-id='calculateRate']").click
    find("[data-transfer-form-target='destinationAmount']").fill_in(with: "92")
    assert_selector "[data-transfer-form-target='calculateRateDisplay']", text: "0.92"

    # A placeholder the lookup for the new date must replace, so the check
    # below only passes once that lookup has landed (blanked without the fix).
    rate = 'document.querySelector("[data-transfer-form-target=\'exchangeRateField\']")'
    page.execute_script("#{rate}.value = '7'")

    # Record which rate lookups have landed, so the check waits for the
    # lookup of the new date itself, not for any other lookup (a pending
    # currency reformat also recalculates the rate from 100 and 92).
    page.execute_script(<<~JS)
      window.rateLookupsLanded = [];
      const fetchRate = window.fetch;
      window.fetch = (...args) => fetchRate(...args).then((response) => {
        const url = new URL(args[0], window.location.origin);
        if (url.pathname.endsWith("/exchange_rate")) {
          response.clone().text().finally(() => window.rateLookupsLanded.push(url.searchParams.get("date")));
        }
        return response;
      });
    JS
    date = 3.days.ago.to_date
    fill_in "Date", with: date

    page.document.synchronize do
      landed = page.evaluate_script("window.rateLookupsLanded").include?(date.iso8601)
      raise Capybara::ExpectationNotMet unless landed && page.evaluate_script("#{rate}.value").start_with?("0.92")
    end
    assert_selector "[data-transfer-form-target='calculateRateDisplay']", text: "0.92"
  end

  test "text typed between two pending currency switches keeps the new reading" do
    jpy_account = @user.family.accounts.create!(name: "JPY Savings", balance: 100_000, currency: "JPY", accountable: Depository.new)
    eur_account = @user.family.accounts.create!(name: "EUR Savings", balance: 1_000, currency: "EUR", accountable: Depository.new)

    visit new_transfer_url
    amount_field = find_field("transfer[amount]").ancestor("[data-controller='money-field']")
    select_ds("From", jpy_account)
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "¥" }

    page.execute_script(<<~JS)
      const originalFetch = window.fetch;
      window.heldCurrencyLookups = [];
      window.fetch = (url, ...rest) => {
        if (!String(url).includes("/currencies/")) return originalFetch(url, ...rest);
        return new Promise((resolve) => window.heldCurrencyLookups.push(() => resolve(originalFetch(url, ...rest))));
      };
    JS

    select_ds("From", eur_account)
    fill_in "transfer[amount]", with: "1.234"
    # A second switch before the first lookup lands.
    select_ds("From", accounts(:depository))

    page.execute_script("window.heldCurrencyLookups.forEach((release) => release())")
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "$" }
    # Read as USD's 1.234, not JPY's grouping (1234).
    assert_equal "1.23", find_field("transfer[amount]").value
  end

  test "a paste made while a currency switch loads is read with the new separator" do
    eur_account = @user.family.accounts.create!(name: "EUR Savings", balance: 1_000, currency: "EUR", accountable: Depository.new)

    visit new_transfer_url
    amount_field = find_field("transfer[amount]").ancestor("[data-controller='money-field']")
    select_ds("From", eur_account)
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "€" }

    page.execute_script(<<~JS)
      const originalFetch = window.fetch;
      window.heldCurrencyLookups = [];
      window.fetch = (url, ...rest) => {
        if (!String(url).includes("/currencies/")) return originalFetch(url, ...rest);
        return new Promise((resolve) => window.heldCurrencyLookups.push(() => resolve(originalFetch(url, ...rest))));
      };
    JS

    select_ds("From", accounts(:depository))
    page.execute_script(<<~JS, find_field("transfer[amount]"))
      const [input] = arguments
      const data = new DataTransfer()
      data.setData("text/plain", "1,234")
      input.focus()
      input.dispatchEvent(Object.defineProperty(new ClipboardEvent("paste", { bubbles: true, cancelable: true }), "clipboardData", { value: data }))
    JS

    # Its reading depends on the currency, so the form waits for the lookup.
    validity = 'document.querySelector("input[name=\'transfer[amount]\']").validity.valid'
    assert_equal false, page.evaluate_script(validity)

    page.execute_script("window.heldCurrencyLookups.forEach((release) => release())")
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "$" }
    # A USD statement's "1,234" is a thousands amount, not 1.234.
    assert_equal "1234.00", find_field("transfer[amount]").value
    assert_equal true, page.evaluate_script(validity)
  end

  test "a paste kept for a lookup into a whole-number currency is read as that currency's paste" do
    eur_account = @user.family.accounts.create!(name: "EUR Savings", balance: 1_000, currency: "EUR", accountable: Depository.new)
    clp_account = @user.family.accounts.create!(name: "CLP Savings", balance: 100_000, currency: "CLP", accountable: Depository.new)

    visit new_transfer_url
    amount_field = find_field("transfer[amount]").ancestor("[data-controller='money-field']")
    select_ds("From", eur_account)
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "€" }

    hold_currency_lookups
    select_ds("From", clp_account)
    paste_into_amount("1,234")
    page.execute_script("window.heldCurrencyLookups.forEach((release) => release())")

    # The same reading as a paste after the lookup: CLP has no decimals, so
    # "1,234" is grouping (1234), not 1.234 rounded to 1.
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "$" }
    assert_equal "1234", find_field("transfer[amount]").value
  end

  test "the bounds are checked on the amount the pending switch will submit" do
    jpy_account = @user.family.accounts.create!(name: "JPY Savings", balance: 100_000, currency: "JPY", accountable: Depository.new)

    visit new_transfer_url
    amount_field = find_field("transfer[amount]").ancestor("[data-controller='money-field']")
    select_ds("From", jpy_account)
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "¥" }

    # USD's lookup fails, so the typed text is read without its rules.
    fail_currency_lookups
    select_ds("From", accounts(:depository))
    page.document.synchronize do
      raise Capybara::ExpectationNotMet, "lookup not failed yet" unless page.evaluate_script("window.lookupsFailed === true")
    end
    fill_in "transfer[amount]", with: "-0.1"

    # Submitted unrounded (-0.1), as USD's rules never landed, so min 0
    # rejects it; at JPY's precision it would have been checked as 0.
    validity = 'document.querySelector("input[name=\'transfer[amount]\']").validity.valid'
    assert_equal false, page.evaluate_script(validity)
  end

  test "a submit refused while typed text waits for the currency lookup is sent once it lands" do
    amount_field = transfer_waiting_for_usd_lookup
    attempt_submit
    assert_equal [], page.evaluate_script("window.submits")

    page.execute_script("window.heldCurrencyLookups.forEach((release) => release())")
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "$" }
    assert_selector "input[name='transfer[amount]']:valid"
    # Sent once, and only after "reformatted", so derived numbers (a rate) are current.
    assert_equal [ [ true, "12.00" ] ], page.evaluate_script("window.submits")
  end

  test "text edited after a refused submit is not sent when the lookup lands" do
    amount_field = transfer_waiting_for_usd_lookup
    attempt_submit
    # Still editing after the refused submit: the form waits for the user.
    find_field("transfer[amount]").send_keys "5"
    page.execute_script("window.heldCurrencyLookups.forEach((release) => release())")
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "$" }
    assert_selector "input[name='transfer[amount]']:valid"
    assert_equal [], page.evaluate_script("window.submits")
  end

  test "a refused submit is not sent for an account chosen after it" do
    amount_field = transfer_waiting_for_usd_lookup
    attempt_submit
    # Another destination (same currency, no new lookup): that form was never submitted.
    select_ds("To", accounts(:investment))
    page.execute_script("window.heldCurrencyLookups.forEach((release) => release())")
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "$" }
    assert_equal [], page.evaluate_script("window.submits")
  end

  test "a validity check while the lookup loads is not sent as a submit" do
    amount_field = transfer_waiting_for_usd_lookup
    # "invalid" without a submit attempt: a script checking the form.
    page.execute_script(<<~JS)
      const input = document.querySelector("input[name='transfer[amount]']")
      input.reportValidity()
      input.form.checkValidity()
    JS
    page.execute_script("window.heldCurrencyLookups.forEach((release) => release())")
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "$" }
    assert_selector "input[name='transfer[amount]']:valid"
    assert_equal [], page.evaluate_script("window.submits")

    # A real attempt (Enter in the field) still waits for the lookup and is
    # sent once it lands.
    amount_field = transfer_waiting_for_usd_lookup
    find_field("transfer[amount]").send_keys :enter
    assert_equal [], page.evaluate_script("window.submits")
    page.execute_script("window.heldCurrencyLookups.forEach((release) => release())")
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "$" }
    Timeout.timeout(Capybara.default_max_wait_time) { sleep 0.05 until page.evaluate_script("window.submits.length") > 0 }
    assert_equal [ [ true, "12.00" ] ], page.evaluate_script("window.submits")
  end

  test "a refused submit is not sent for tags chosen after it" do
    amount_field = transfer_waiting_for_usd_lookup
    attempt_submit
    # The tag picker rebuilds its hidden inputs without an input event.
    find("[data-controller='tag-select'] [data-tag-select-target='button']").click
    find("[data-tag-select-target='option'][data-tag-id='#{tags(:two).id}']").click
    page.execute_script("window.heldCurrencyLookups.forEach((release) => release())")
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "$" }
    assert_lookups_handled 1
    assert_equal [], page.evaluate_script("window.submits")
  end

  test "an amount dropped after a refused submit is not sent when the lookup lands" do
    amount_field = transfer_waiting_for_usd_lookup
    attempt_submit
    # Dropped while the lookup loads: kept for it, and an edit all the same.
    page.execute_script(<<~JS, find_field("transfer[amount]"))
      const [input] = arguments
      input.focus()
      const data = new DataTransfer()
      data.setData("text/plain", "1,234")
      if (input.dispatchEvent(new InputEvent("beforeinput", { inputType: "insertFromDrop", dataTransfer: data, bubbles: true, cancelable: true }))) {
        input.setRangeText("1,234", input.value.length, input.value.length, "select")
        input.dispatchEvent(new InputEvent("input", { bubbles: true, inputType: "insertFromDrop" }))
      }
    JS
    page.execute_script("window.heldCurrencyLookups.forEach((release) => release())")
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "$" }
    assert_selector "input[name='transfer[amount]']:valid"
    assert_equal [], page.evaluate_script("window.submits")
  end

  test "a refused submit is sent with the rate the landed amount works out" do
    jpy_account = @user.family.accounts.create!(name: "JPY Savings", balance: 100_000, currency: "JPY", accountable: Depository.new)
    eur_account = @user.family.accounts.create!(name: "EUR Savings", balance: 1_000, currency: "EUR", accountable: Depository.new)
    visit new_transfer_url
    amount_field = find_field("transfer[amount]").ancestor("[data-controller='money-field']")
    select_ds("From", jpy_account)
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "¥" }
    select_ds("To", eur_account)

    hold_currency_lookups
    select_ds("From", accounts(:depository))
    fill_in "transfer[amount]", with: "1.234"
    find("button[data-id='calculateRate']").click
    find("[data-transfer-form-target='destinationAmount']").fill_in(with: "123")
    capture_submits
    attempt_submit
    assert_equal [], page.evaluate_script("window.submits")

    # The amount lands as 1.23, so the worked-out rate becomes 100: that is
    # the form following the amount, not an edit, so the submit is sent.
    page.execute_script("window.heldCurrencyLookups.forEach((release) => release())")
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "$" }
    Timeout.timeout(Capybara.default_max_wait_time) { sleep 0.05 until page.evaluate_script("window.submits.length") > 0 }
    assert_equal [ [ true, "1.23" ] ], page.evaluate_script("window.submits")
    rates = page.evaluate_script("window.submittedRates")
    assert_equal 1, rates.size
    assert_equal 100, BigDecimal(rates.first).round(6)
  end

  test "an exchange-rate quote arriving while a submit waits does not cancel it" do
    eur_account = @user.family.accounts.create!(name: "EUR Savings", balance: 1_000, currency: "EUR", accountable: Depository.new)
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", rate: 0.92, date: Date.current)
    amount_field = transfer_waiting_for_usd_lookup
    # Hold the next quote too, then pick a EUR destination: its quote fills
    # the rate field while the amount still waits for USD's rules.
    page.execute_script(<<~JS)
      const fetchBefore = window.fetch
      window.heldQuotes = []
      window.fetch = (url, ...rest) => {
        if (!String(url).includes("/exchange_rate")) return fetchBefore(url, ...rest)
        return new Promise((resolve) => window.heldQuotes.push(() => resolve(fetchBefore(url, ...rest))))
      }
    JS
    select_ds("To", eur_account)
    rate = find_field("transfer[exchange_rate]", visible: :all)
    rate.execute_script("this.value = '0.9'")
    attempt_submit
    assert_equal [], page.evaluate_script("window.submits")

    # The quote lands first: the form fills in the rate, the user did not.
    page.execute_script("window.heldQuotes.forEach((release) => release())")
    Timeout.timeout(Capybara.default_max_wait_time) { sleep 0.05 until rate.value != "0.9" && rate.value.present? }
    page.execute_script("window.heldCurrencyLookups.forEach((release) => release())")
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "$" }
    Timeout.timeout(Capybara.default_max_wait_time) { sleep 0.05 until page.evaluate_script("window.submits.length") > 0 }
    assert_equal [ [ true, "12.00" ] ], page.evaluate_script("window.submits")
  end

  test "a refused submit is dropped when another currency switch supersedes its lookup" do
    amount_field = transfer_waiting_for_usd_lookup
    attempt_submit
    select_ds("From", @jpy_account)
    # ¥ already shows (the USD lookup never landed), so it tells nothing:
    # wait until the stale USD response and the superseding JPY one have
    # both been handled.
    held = page.evaluate_script("window.heldCurrencyLookups.length")
    assert_operator held, :>=, 2
    page.execute_script("window.heldCurrencyLookups.forEach((release) => release())")
    assert_lookups_handled held
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "¥" }
    assert_equal [], page.evaluate_script("window.submits")
  end

  test "text typed after a failed lookup keeps its reading through the next switch" do
    jpy_account = @user.family.accounts.create!(name: "JPY Savings", balance: 100_000, currency: "JPY", accountable: Depository.new)
    eur_account = @user.family.accounts.create!(name: "EUR Savings", balance: 1_000, currency: "EUR", accountable: Depository.new)
    visit new_transfer_url
    amount_field = find_field("transfer[amount]").ancestor("[data-controller='money-field']")
    select_ds("From", jpy_account)
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "¥" }

    page.execute_script("window.realFetch = window.fetch")
    fail_currency_lookups
    select_ds("From", accounts(:depository))
    page.document.synchronize do
      raise Capybara::ExpectationNotMet, "lookup not failed yet" unless page.evaluate_script("window.lookupsFailed === true")
    end
    # Typed after USD failed: read with the unhinted rules, a decimal 1.234.
    fill_in "transfer[amount]", with: "1.234"

    # The next switch reads that text the way it was read, not with JPY's
    # still-installed grouping (which would make it 1234).
    page.execute_script("window.fetch = window.realFetch")
    select_ds("From", eur_account)
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "€" }
    assert_equal "1.23", find_field("transfer[amount]").value
  end

  test "after a failed currency lookup Enter submits the unrounded amount the preview shows" do
    jpy_account = @user.family.accounts.create!(name: "JPY Savings", balance: 100_000, currency: "JPY", accountable: Depository.new)
    visit new_transfer_url
    amount_field = find_field("transfer[amount]").ancestor("[data-controller='money-field']")
    select_ds("From", jpy_account)
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "¥" }
    select_ds("To", accounts(:credit_card))

    fail_currency_lookups
    select_ds("From", accounts(:depository))
    page.document.synchronize do
      raise Capybara::ExpectationNotMet, "lookup not failed yet" unless page.evaluate_script("window.lookupsFailed === true")
    end
    capture_submits
    find_field("transfer[amount]").send_keys "12.345+1"
    # USD's precision never landed: the amount is sent unrounded, and the
    # preview shows that amount rather than a rounded 13.35.
    within(amount_field) { assert_selector "[data-money-field-target='preview']", exact_text: "= 13.345" }
    find_field("transfer[amount]").send_keys :enter
    page.document.synchronize do
      raise Capybara::ExpectationNotMet, "not submitted yet" if page.evaluate_script("window.submits.length") == 0
    end
    assert_equal [ [ false, "13.345" ] ], page.evaluate_script("window.submits")
  end

  test "text typed during a lookup that never lands is read without it after a while" do
    jpy_account = @user.family.accounts.create!(name: "JPY Savings", balance: 100_000, currency: "JPY", accountable: Depository.new)

    visit new_transfer_url
    amount_field = find_field("transfer[amount]").ancestor("[data-controller='money-field']")
    select_ds("From", jpy_account)
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "¥" }

    hold_currency_lookups
    select_ds("From", accounts(:depository))
    fill_in "transfer[amount]", with: "12"
    assert_selector "input[name='transfer[amount]']:invalid"
    # Never released: after five seconds the field stops waiting.
    assert_selector "input[name='transfer[amount]']:valid", wait: 8
  end

  test "a paste kept for a currency lookup that fails stays invalid until edited" do
    eur_account = @user.family.accounts.create!(name: "EUR Savings", balance: 1_000, currency: "EUR", accountable: Depository.new)

    visit new_transfer_url
    amount_field = find_field("transfer[amount]").ancestor("[data-controller='money-field']")
    select_ds("From", eur_account)
    within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "€" }

    page.execute_script(<<~JS)
      const originalFetch = window.fetch;
      window.heldCurrencyLookups = [];
      window.fetch = (url, ...rest) => {
        if (!String(url).includes("/currencies/")) return originalFetch(url, ...rest);
        return new Promise((_resolve, reject) => window.heldCurrencyLookups.push(() => {
          reject(new TypeError("offline"));
          // After the rejection's handlers have run.
          setTimeout(() => { window.lookupsFailed = true; }, 0);
        }));
      };
    JS

    select_ds("From", accounts(:depository))
    page.execute_script(<<~JS, find_field("transfer[amount]"))
      const [input] = arguments
      const data = new DataTransfer()
      data.setData("text/plain", "1,234")
      input.focus()
      input.dispatchEvent(Object.defineProperty(new ClipboardEvent("paste", { bubbles: true, cancelable: true }), "clipboardData", { value: data }))
    JS

    validity = 'document.querySelector("input[name=\'transfer[amount]\']").validity.valid'
    page.execute_script("window.heldCurrencyLookups.forEach((fail) => fail())")
    Timeout.timeout(Capybara.default_max_wait_time) { sleep 0.05 until page.evaluate_script("window.lookupsFailed") }
    # The lookup failed, so "1,234" still has no reading.
    assert_equal false, page.evaluate_script(validity)

    fill_in "transfer[amount]", with: "1234"
    assert_equal true, page.evaluate_script(validity)
  end

  test "split rows add up typed comma amounts" do
    entry = create_transaction(amount: 100, name: "Split me", account: accounts(:depository))

    visit new_transaction_split_path(entry)

    within "dialog" do
      find("[data-split-transaction-target='amountInput']").fill_in(with: "-60,50")
      click_on I18n.t("splits.new.add_row")
      rows = all("[data-split-transaction-target='row']", count: 2)
      within(rows.last) do
        find("[data-split-transaction-target='nameInput']").fill_in(with: "Rest")
        find("[data-split-transaction-target='amountInput']").fill_in(with: "-39,50")
      end

      assert_selector "[data-split-transaction-target='remaining']", exact_text: "0.00"
    end
  end

  test "split rows are summed as they are submitted, rounded to the row" do
    entry = create_transaction(amount: 100, name: "Split three ways", account: accounts(:depository))

    visit new_transaction_split_path(entry)

    within "dialog" do
      find("[data-split-transaction-target='amountInput']").fill_in(with: "-100/3")
      2.times { click_on I18n.t("splits.new.add_row") }
      rows = all("[data-split-transaction-target='row']", count: 3)
      rows.drop(1).each_with_index do |row, index|
        within(row) do
          find("[data-split-transaction-target='nameInput']").fill_in(with: "Part #{index + 2}")
          find("[data-split-transaction-target='amountInput']").fill_in(with: "-100/3")
        end
      end

      # Each row submits -33.33, which leaves 0.01 that Entry#split! rejects.
      assert_selector "[data-split-transaction-target='remaining']", exact_text: "-0.01"
      assert_selector "[data-split-transaction-target='submitButton']:disabled"
    end
  end

  test "split rows balance a fractional total in a whole-number currency" do
    entry = create_transaction(amount: 80.4, currency: "JPY", name: "Imported", account: accounts(:depository))

    visit new_transaction_split_path(entry)

    within "dialog" do
      find("[data-split-transaction-target='amountInput']").fill_in(with: "-40")
      click_on I18n.t("splits.new.add_row")
      rows = all("[data-split-transaction-target='row']", count: 2)
      within(rows.last) do
        find("[data-split-transaction-target='nameInput']").fill_in(with: "Rest")
        find("[data-split-transaction-target='amountInput']").fill_in(with: "-40")
      end

      # 0.4 short: Entry#split! would reject it, so it must not read as balanced.
      assert_selector "[data-split-transaction-target='remaining']", exact_text: "-0.4"
      assert_selector "[data-split-transaction-target='submitButton']:disabled"

      within(rows.last) do
        find("[data-split-transaction-target='amountInput']").fill_in(with: "-40,4")
      end

      assert_selector "[data-split-transaction-target='remaining']", exact_text: "0.0"
      assert_selector "[data-split-transaction-target='submitButton']:not(:disabled)"
    end
  end

  test "a rule condition switched to amount gets the money field" do
    visit new_rule_url(resource_type: "transaction")

    within "dialog" do
      click_on "Add condition"
      condition = find("[data-rules-target='conditionsList'] li[data-controller='rule--conditions']", match: :first)
      within(condition) do
        find("select[name$='[condition_type]']").find("option[value='transaction_amount']").select_option

        assert_selector "[data-controller='money-field'] input[name$='[value]']"
        find("input[name$='[value]']").fill_in(with: "12,50")
        assert_equal "", find("input[name$='[value]']")[:validationMessage].to_s
      end
    end
  end

  # A budget amount is 144 px wide: five padded operator buttons did not fit
  # and "=" was cut off at the field's right edge.
  test "the operator row fits inside a narrow budget amount field" do
    visit budget_budget_categories_path(budgets(:one))

    input = find("input[id^='budgeted_spending_budget_category']", match: :first)
    field = input.ancestor("[data-controller='money-field']")
    input.click
    field.find("[data-money-field-target='toggle']").click
    assert field.has_selector?("[data-money-field-target='operators'][data-expanded]")

    outside = page.evaluate_script(<<~JS, field)
      (function (field) {
        const edge = field.getBoundingClientRect().right
        return Array.from(field.querySelectorAll("[data-money-field-target='operators'] button"))
          .filter((button) => button.getBoundingClientRect().right > edge + 0.5)
          .map((button) => button.getAttribute("aria-label"))
      })(arguments[0])
    JS
    assert_empty outside, "operator buttons past the field's edge"
  end

  test "a budget allocation saves a typed comma expression when the field is left" do
    budget = budgets(:one)
    category = Category.create!(name: "Money field dining", family: @user.family, color: "#4da568", lucide_icon: "utensils")
    budget_category = BudgetCategory.create!(budget: budget, category: category, budgeted_spending: 50, currency: "USD")

    visit budget_budget_categories_path(budget)

    field = find_field(id: dom_id(budget_category, :budgeted_spending))
    field.fill_in(with: "60+15,5")
    field.send_keys(:tab)

    wait_until { budget_category.reload.budgeted_spending == 75.5.to_d }
    assert_equal 75.5.to_d, budget_category.budgeted_spending
  end

  private

    # Holds every currency lookup until the test releases them.
    # A valid transfer (from a JPY account to a card) whose source is then
    # switched to a USD account with that lookup held, and "12" typed for it.
    def transfer_waiting_for_usd_lookup
      @jpy_account = @user.family.accounts.create!(name: "JPY Savings", balance: 100_000, currency: "JPY", accountable: Depository.new)
      visit new_transfer_url
      amount_field = find_field("transfer[amount]").ancestor("[data-controller='money-field']")
      select_ds("From", @jpy_account)
      within(amount_field) { assert_selector "[data-money-field-target='symbol']", text: "¥" }
      select_ds("To", accounts(:credit_card))

      hold_currency_lookups
      select_ds("From", accounts(:depository))
      fill_in "transfer[amount]", with: "12"
      assert_selector "input[name='transfer[amount]']:invalid"
      capture_submits
      amount_field
    end

    # Records every submit the form sends ([whether the amount had been
    # reformatted, the amount sent]) and keeps the page from navigating.
    def capture_submits
      page.execute_script(<<~JS)
        const input = document.querySelector("input[name='transfer[amount]']")
        window.submits = []
        window.reformatted = false
        input.closest("[data-controller~='money-field']").addEventListener("money-field:reformatted", () => { window.reformatted = true })
        input.form.addEventListener("submit", (event) => {
          event.preventDefault()
          event.stopImmediatePropagation()
          const data = new FormData(input.form)
          window.submits.push([ window.reformatted, data.get("transfer[amount]") ])
          // The rate sent with it, from the same FormData.
          window.submittedRates = [ ...(window.submittedRates || []), data.get("transfer[exchange_rate]") ]
        }, true)
      JS
    end

    # A real submit attempt, which the browser's validation may refuse.
    def attempt_submit
      page.execute_script("document.querySelector(\"input[name='transfer[amount]']\").form.requestSubmit()")
    end

    def fail_currency_lookups
      page.execute_script(<<~JS)
        const originalFetch = window.fetch;
        window.fetch = (url, ...rest) => {
          if (!String(url).includes("/currencies/")) return originalFetch(url, ...rest);
          return Promise.reject(new TypeError("offline")).finally(() => {
            setTimeout(() => { window.lookupsFailed = true; }, 0);
          });
        };
      JS
    end

    def hold_currency_lookups
      page.execute_script(<<~JS)
        const originalFetch = window.fetch;
        window.heldCurrencyLookups = [];
        window.handledCurrencyLookups = 0;
        window.fetch = (url, ...rest) => {
          if (!String(url).includes("/currencies/")) return originalFetch(url, ...rest);
          return new Promise((resolve) => window.heldCurrencyLookups.push(() => {
            const response = originalFetch(url, ...rest);
            resolve(response);
            // Counted once the field's own handler of this response has run:
            // it is chained on the same response, and this waits a task more.
            response.then((r) => r.clone().json()).catch(() => {}).then(() => {
              setTimeout(() => { window.handledCurrencyLookups += 1 }, 0);
            });
          }));
        };
      JS
    end

    # Waits until `count` released lookups have been handled by the field.
    def assert_lookups_handled(count)
      Timeout.timeout(Capybara.default_max_wait_time) do
        sleep 0.05 until page.evaluate_script("window.handledCurrencyLookups") >= count
      end
    end

    def paste_into_amount(text)
      page.execute_script(<<~JS, find_field("transfer[amount]"), text)
        const [input, text] = arguments
        const data = new DataTransfer()
        data.setData("text/plain", text)
        input.focus()
        input.dispatchEvent(Object.defineProperty(new ClipboardEvent("paste", { bubbles: true, cancelable: true }), "clipboardData", { value: data }))
      JS
    end
end
