require "application_system_test_case"

class TradesTest < ApplicationSystemTestCase
  include ActiveJob::TestHelper

  setup do
    sign_in @user = users(:family_admin)

    @user.update!(show_sidebar: false, show_ai_sidebar: false)

    @account = accounts(:investment)

    # Disable provider to focus on form testing
    Security.stubs(:provider).returns(nil)
    Security.stubs(:providers).returns([])

    visit_account_portfolio
  end

  test "a quantity with a comma decimal is read as a fraction" do
    open_new_trade_modal

    fill_in "Ticker symbol", with: "AAPL"
    fill_in "Date", with: Date.current
    fill_in "Quantity", with: "2,5"
    fill_in "model[price]", with: 100

    click_button "Add transaction"

    assert_text "Entry created"
    assert_equal 2.5.to_d, Trade.order(:created_at).last.qty
  end

  # A JS number keeps about 16 significant digits; a pasted plain quantity
  # stays as pasted, so all 18 decimals reach the server.
  test "a pasted quantity keeps every decimal" do
    open_new_trade_modal

    qty = find_field("Quantity")
    page.execute_script(<<~JS, qty)
      const [input] = arguments
      const data = new DataTransfer()
      data.setData("text/plain", "0.123456789012345678")
      input.focus()
      input.dispatchEvent(Object.defineProperty(new ClipboardEvent("paste", { bubbles: true, cancelable: true }), "clipboardData", { value: data }))
    JS

    assert_equal "0.123456789012345678", qty.value
  end

  # A number input read ".5" as 0.5 and rejected "1e3" only by showing it;
  # filtering the e out would save 13 instead.
  test "a quantity reads a leading decimal and keeps an exponent visible as invalid" do
    open_new_trade_modal

    qty = find_field("Quantity")
    qty.send_keys ".5"
    assert_equal "", qty.evaluate_script("this.validationMessage")

    qty.fill_in with: ""
    qty.send_keys "1e3"
    assert_equal "1e3", qty.value
    assert_not_equal "", qty.evaluate_script("this.validationMessage")
  end

  # Saved as 0.5, not 5, which the field check alone would also accept.
  test "a quantity with a leading decimal is saved as a fraction" do
    open_new_trade_modal

    fill_in "Ticker symbol", with: "AAPL"
    fill_in "Date", with: Date.current
    find_field("Quantity").send_keys ".5"
    fill_in "model[price]", with: 100

    click_button "Add transaction"

    assert_text "Entry created"
    assert_equal 0.5.to_d, Trade.order(:created_at).last.qty
  end

  test "can create buy transaction" do
    shares_qty = 25

    open_new_trade_modal

    fill_in "Ticker symbol", with: "AAPL"
    fill_in "Date", with: Date.current
    fill_in "Quantity", with: shares_qty
    fill_in "model[price]", with: 214.23

    click_button "Add transaction"

    assert_text "Entry created"

    visit_trades

    within_trades do
      assert_text "Buy #{shares_qty}.0 shares of AAPL"
    end
  end

  # The fee's currency picker used to be submitted after the price's and
  # override it, saving a 305.6 EUR price as 305.6 in the account's currency.
  test "keeps the currency picked for the price" do
    open_new_trade_modal

    fill_in "Ticker symbol", with: "AAPL"
    fill_in "Date", with: Date.current
    fill_in "Quantity", with: 10
    fill_in "model[price]", with: 305.6
    first("select[name='model[currency]']").select("EUR")

    click_button "Add transaction"

    assert_text "Entry created"
    assert_equal "EUR", @account.entries.order(:created_at).last.currency
  end

  test "can create sell transaction" do
    qty = 10
    aapl = @account.holdings.find { |h| h.security.ticker == "AAPL" }

    open_new_trade_modal

    select "Sell", from: "Type"
    assert_selector "turbo-frame#modal form[data-trade-type='sell']"

    fill_in "Ticker symbol", with: "AAPL"
    fill_in "Date", with: Date.current
    fill_in "Quantity", with: qty
    fill_in "model[price]", with: 215.33

    click_button "Add transaction"

    assert_text "Entry created"

    visit_trades

    within_trades do
      assert_text "Sell #{qty}.0 shares of AAPL"
    end
  end

  test "rejects negative price and fee on an existing trade" do
    entry = entries(:trade)
    trade = entry.trade
    original_price = trade.price
    original_fee = trade.fee

    visit trade_path(entry)

    # The money field is a text input (it accepts expressions), so the
    # min: 0 these fields request must be enforced by money_field_controller
    # instead of the browser. requestSubmit() from auto_submit_form runs
    # constraint validation, so an out-of-range value is never auto-saved.
    # Count auto-submit attempts and the submit events they produce: an
    # invalid form makes requestSubmit() return without dispatching "submit",
    # so once the debounced attempt has happened, zero submit events proves
    # nothing was sent, without guessing how long a request would take.
    page.execute_script(<<~JS, find_field("Cost per Share"))
      const form = arguments[0].form;
      window.tradeFormSubmitAttempts = 0;
      window.tradeFormSubmits = 0;
      const requestSubmit = form.requestSubmit.bind(form);
      form.requestSubmit = (...args) => {
        window.tradeFormSubmitAttempts++;
        return requestSubmit(...args);
      };
      form.addEventListener("submit", () => window.tradeFormSubmits++);
    JS

    within "turbo-frame#drawer" do
      fill_in "Cost per Share", with: "-5"
      find_field("Cost per Share").send_keys(:tab)
      assert_equal "Enter an amount of at least 0.",
        find_field("Cost per Share").evaluate_script("this.validationMessage")

      fill_in "Transaction fee", with: "-10"
      find_field("Transaction fee").send_keys(:tab)
      assert_equal "Enter an amount of at least 0.",
        find_field("Transaction fee").evaluate_script("this.validationMessage")
    end

    assert_eventually { page.evaluate_script("window.tradeFormSubmitAttempts") >= 1 }
    assert_equal 0, page.evaluate_script("window.tradeFormSubmits")

    trade.reload
    assert_equal original_price, trade.price
    assert_equal original_fee, trade.fee
  end

  test "still auto-saves an expression within bounds on an existing trade" do
    entry = entries(:trade)
    trade = entry.trade

    visit trade_path(entry)

    within "turbo-frame#drawer" do
      fill_in "Transaction fee", with: "1,50+1"
      find_field("Transaction fee").send_keys(:tab)
    end

    assert_eventually { trade.reload.fee.to_d == 2.5.to_d }
  end

  # trades.qty holds 18 decimals, more than a JS number keeps, so the drawer
  # submits a plain quantity as shown when another field saves.
  test "an existing trade keeps a quantity with 18 decimals when another field is saved" do
    entry = entries(:trade)
    qty = BigDecimal("0.123456789012345678")
    entry.trade.update!(qty: qty)

    visit trade_path(entry)

    within "turbo-frame#drawer" do
      fill_in "Transaction fee", with: "1"
      find_field("Transaction fee").send_keys(:tab)
    end

    assert_eventually { entry.trade.reload.fee.to_d == 1.to_d }
    assert_equal qty, entry.trade.reload.qty.abs
  end

  private
    def assert_eventually(timeout: Capybara.default_max_wait_time)
      deadline = Time.current + timeout
      until yield
        flunk "condition not met within #{timeout}s" if Time.current > deadline
        sleep 0.1
      end
    end

    def open_new_trade_modal
      click_on "New activity"
    end

    def within_trades(&block)
      within "#" + dom_id(@account, "entries"), &block
    end

    def visit_trades
      visit account_path(@account, tab: "activity")
    end

    def visit_account_portfolio
      visit account_path(@account, tab: "holdings")
    end
end
