require "application_system_test_case"

class VestsTest < ApplicationSystemTestCase
  setup do
    sign_in @user = users(:family_admin)
    @user.update!(show_sidebar: false, show_ai_sidebar: false)
    @account = accounts(:investment)

    # The offline ticker field, as on the trade form's tests.
    Security.stubs(:provider).returns(nil)
    Security.stubs(:providers).returns([])

    # Read once, so a run that crosses midnight looks up the days it stored.
    @close_day = 3.days.ago.to_date
    @day_before = @close_day - 1
    security = Security.create!(ticker: "VCLOSE", name: "Vest close")
    Security::Price.create!(security: security, date: @close_day, price: BigDecimal("12.34"), currency: "USD")
    Security::Price.create!(security: security, date: @day_before, price: BigDecimal("11.5"), currency: "USD")
  end

  # Picking Vest swaps the trade form for the vest form in the same modal, and
  # the tax amounts follow the currency picked for the price.
  test "a vest picked from the activity types is saved in the price's currency, taxes included" do
    visit account_path(@account, tab: "holdings")
    click_on "New activity"
    select I18n.t("trades.form.type_vest"), from: I18n.t("trades.form.type")

    assert_text I18n.t("vests.form.taxes")
    fill_in I18n.t("vests.form.ticker"), with: "AAPL"
    fill_in I18n.t("vests.form.date"), with: Date.current
    fill_in I18n.t("vests.form.vested_qty"), with: 100
    fill_in I18n.t("vests.form.units_withheld"), with: 30
    fill_in "vest[price]", with: 10
    first("select[name='vest[currency]']").select("EUR")

    tax_amount = find_field("vest[tax_lines][0][amount]")
    within tax_amount.ancestor("[data-controller~='money-field']") do
      assert_selector "[data-money-field-target='symbol']", text: "€"
    end
    fill_in "vest[tax_lines][0][name]", with: "Federal"
    tax_amount.fill_in with: 300

    click_button I18n.t("vests.form.create")

    assert_text I18n.t("vests.create.success")
    vest = @account.entries.where(entryable_type: "Trade").order(:created_at).last
    assert_equal Trade::VEST_LABEL, vest.trade.investment_activity_label
    assert_equal 70, vest.trade.qty
    assert_equal "EUR", vest.currency
    income, taxes = Trade::VestForm.parts_of(vest)
    assert_equal [ "EUR" ], [ income, *taxes ].map(&:currency).uniq
    assert_equal [ 300 ], taxes.map(&:amount)
  end

  # 100 vest at 10 and 31 are withheld, worth 310: taxes of 300 leave 10 in the account.
  test "tax lines are added and removed as needed, and the pay, taxes, and cash left follow what's typed" do
    visit new_vest_path(account_id: @account.id)
    fill_in I18n.t("vests.form.ticker"), with: "AAPL"
    fill_in I18n.t("vests.form.vested_qty"), with: 100
    fill_in I18n.t("vests.form.units_withheld"), with: 31
    fill_in "vest[price]", with: 10
    assert_summary gross_pay: "$1,000.00", taxes_total: "$310.00", cash_left: "$0.00"
    assert_no_text I18n.t("vests.form.cash_left_hint")

    within(tax_rows.first) { fill_tax_line("Federal", 220) }
    click_button I18n.t("vests.form.add_tax_line")
    assert_equal 2, tax_rows.size
    within(tax_rows.last) { fill_tax_line("State", 80) }
    assert_summary gross_pay: "$1,000.00", taxes_total: "$300.00", cash_left: "$10.00"
    assert_text I18n.t("vests.form.cash_left_hint")

    within(tax_rows.first) { find("button[aria-label='#{I18n.t("vests.form.remove_tax_line")}']").click }
    assert_equal 1, tax_rows.size
    assert_summary gross_pay: "$1,000.00", taxes_total: "$80.00", cash_left: "$230.00"

    # A row added after another currency is picked takes it, and the amounts
    # already typed stay as typed.
    first("select[name='vest[currency]']").select("EUR")
    within(find_field("vest[price]").ancestor("[data-controller~='money-field']")) { assert_symbol "€" }
    within(tax_rows.first) do
      assert_symbol "€"
      fill_in I18n.t("vests.form.tax_amount"), with: "80"
    end
    price = find_field("vest[price]").value
    click_button I18n.t("vests.form.add_tax_line")
    within(tax_rows.last) { assert_symbol "€" }
    assert_equal "80", tax_rows.first.find_field(I18n.t("vests.form.tax_amount")).value
    assert_equal price, find_field("vest[price]").value
    within(tax_rows.last) { find("button[aria-label='#{I18n.t("vests.form.remove_tax_line")}']").click }
    first("select[name='vest[currency]']").select("USD")

    click_button I18n.t("vests.form.create")

    assert_text I18n.t("vests.create.success")
    vest = @account.entries.where(entryable_type: "Trade").order(:created_at).last
    assert_equal [ [ "State", 80 ] ], Trade::VestForm.parts_of(vest).second.map { |tax| [ tax.name, tax.amount ] }
  end

  # 30 of 100 sold for taxes at the vest price with a 5 fee bring in 295,
  # the tax a vest with no lines typed gets, as the saved vest has.
  test "the pay, taxes, and cash left count the shares sold for taxes" do
    visit new_vest_path(account_id: @account.id)
    fill_in I18n.t("vests.form.ticker"), with: "AAPL"
    fill_in I18n.t("vests.form.vested_qty"), with: 100
    fill_in "vest[price]", with: 10
    fill_in I18n.t("vests.form.sold_qty"), with: 30
    fill_in "vest[sold_fee]", with: 5
    assert_summary gross_pay: "$1,000.00", taxes_total: "$295.00", cash_left: "$0.00"

    fill_in "vest[sold_price]", with: 11
    assert_summary gross_pay: "$1,000.00", taxes_total: "$325.00", cash_left: "$0.00"

    within(tax_rows.first) { fill_tax_line("Federal", 300) }
    assert_summary gross_pay: "$1,000.00", taxes_total: "$300.00", cash_left: "$25.00"
    assert_text I18n.t("vests.form.cash_left_hint")
  end

  test "a tax line starts at its category, and adding one moves to it" do
    visit new_vest_path(account_id: @account.id)
    assert_equal I18n.t("vests.form.tax_category"), tax_rows.first.first("label").text

    find_button(I18n.t("vests.form.add_tax_line")).send_keys(:enter)

    assert_equal 2, tax_rows.size
    assert_selector "[data-vest-form-target='row']:last-child [data-select-target='button']:focus"
  end

  test "picking a tax's category names it, until the user names it" do
    first_category, second_category = @user.family.categories.alphabetically_by_hierarchy.first(2)
    visit new_vest_path(account_id: @account.id)

    pick_tax_category first_category
    assert_field I18n.t("vests.form.tax_name"), with: first_category.name
    pick_tax_category second_category
    assert_field I18n.t("vests.form.tax_name"), with: second_category.name

    fill_in I18n.t("vests.form.tax_name"), with: "My tax"
    pick_tax_category first_category
    assert_field I18n.t("vests.form.tax_name"), with: "My tax"
  end

  test "changing the category on a saved vest renames a tax named after it" do
    first_category, second_category = @user.family.categories.alphabetically_by_hierarchy.first(2)
    form = Trade::VestForm.new(account: @account, date: Date.current, manual_ticker: "AAPL", vested_qty: 100, units_withheld: 30, price: 10,
                               tax_lines: [ { category_id: first_category.id, amount: "300" } ])
    assert form.save, form.errors.full_messages.to_sentence

    visit vest_path(form.entry)
    assert_field I18n.t("vests.form.tax_name"), with: first_category.name
    pick_tax_category second_category
    assert_field I18n.t("vests.form.tax_name"), with: second_category.name
  end

  test "a filled-in close follows the date once the field has been reformatted" do
    visit new_vest_path(account_id: @account.id)

    fill_in I18n.t("vests.form.ticker"), with: "VCLOSE"
    fill_in I18n.t("vests.form.date"), with: @close_day
    find_field(I18n.t("vests.form.date")).send_keys(:tab)
    assert_field "vest[price]", with: "12.34"

    find_field("vest[price]").click
    find_field("vest[price]").send_keys(:tab)
    fill_in I18n.t("vests.form.date"), with: @day_before
    find_field(I18n.t("vests.form.date")).send_keys(:tab)

    assert_field "vest[price]", with: "11.5"
  end

  test "the vest form shows the vest-day close before the vest is saved, and keeps a typed price" do
    visit new_vest_path(account_id: @account.id)

    fill_in I18n.t("vests.form.vested_qty"), with: 10
    fill_in I18n.t("vests.form.ticker"), with: "VCLOSE"
    fill_in I18n.t("vests.form.date"), with: @close_day
    find_field(I18n.t("vests.form.date")).send_keys(:tab)

    assert_field "vest[price]", with: "12.34"
    assert_text I18n.t("vests.form.price_found")
    # The looked-up close counts in the totals, though nothing was typed after it.
    assert_summary gross_pay: "$123.40"

    fill_in "vest[price]", with: "12.75"
    fill_in I18n.t("vests.form.date"), with: @close_day + 1
    find_field(I18n.t("vests.form.date")).send_keys(:tab)

    assert_field "vest[price]", with: "12.75"
  end

  test "a price typed while the vest-day close is still being looked up is kept" do
    visit new_vest_path(account_id: @account.id)
    hold_close_lookups

    fill_in I18n.t("vests.form.ticker"), with: "VCLOSE"
    fill_in I18n.t("vests.form.date"), with: @close_day
    find_field(I18n.t("vests.form.date")).send_keys(:tab)
    wait_for_held_lookup

    fill_in "vest[price]", with: "12.75"
    answer_held_lookup

    assert_field "vest[price]", with: "12.75"
    assert_no_text I18n.t("vests.form.price_found")
  end

  test "clearing the date while the close is being looked up leaves the price empty" do
    visit new_vest_path(account_id: @account.id)
    hold_close_lookups

    fill_in I18n.t("vests.form.ticker"), with: "VCLOSE"
    fill_in I18n.t("vests.form.date"), with: @close_day
    find_field(I18n.t("vests.form.date")).send_keys(:tab)
    wait_for_held_lookup

    fill_in I18n.t("vests.form.date"), with: ""
    find_field(I18n.t("vests.form.date")).send_keys(:tab)
    answer_held_lookup

    assert_field "vest[price]", with: ""
    assert_no_text I18n.t("vests.form.price_found")
  end

  test "a looked-up close still follows the date after the form comes back with an error" do
    visit new_vest_path(account_id: @account.id)

    fill_in I18n.t("vests.form.ticker"), with: "VCLOSE"
    fill_in I18n.t("vests.form.date"), with: @close_day
    find_field(I18n.t("vests.form.date")).send_keys(:tab)
    assert_field "vest[price]", with: "12.34"
    fill_in I18n.t("vests.form.vested_qty"), with: 10
    fill_in I18n.t("vests.form.units_withheld"), with: 11
    click_button I18n.t("vests.form.create")
    assert_text I18n.t("vests.form.withheld_exceeds_vested")
    assert_text I18n.t("vests.form.price_found")

    fill_in I18n.t("vests.form.date"), with: @day_before
    find_field(I18n.t("vests.form.date")).send_keys(:tab)

    assert_field "vest[price]", with: "11.5"
  end

  test "a pasted price is kept when the date changes" do
    visit new_vest_path(account_id: @account.id)

    fill_in I18n.t("vests.form.ticker"), with: "VCLOSE"
    fill_in I18n.t("vests.form.date"), with: @close_day
    find_field(I18n.t("vests.form.date")).send_keys(:tab)
    assert_field "vest[price]", with: "12.34"

    paste_into "input[name='vest[price]']", "$15.20"
    pasted = find_field("vest[price]").value
    assert_not_equal "12.34", pasted
    fill_in I18n.t("vests.form.date"), with: @day_before
    find_field(I18n.t("vests.form.date")).send_keys(:tab)

    assert_field "vest[price]", with: pasted
    assert_no_text I18n.t("vests.form.price_found")
  end

  test "a pasted price equal to the close shown is kept when the date changes" do
    visit new_vest_path(account_id: @account.id)

    fill_in I18n.t("vests.form.ticker"), with: "VCLOSE"
    fill_in I18n.t("vests.form.date"), with: @close_day
    find_field(I18n.t("vests.form.date")).send_keys(:tab)
    assert_field "vest[price]", with: "12.34"

    paste_into "input[name='vest[price]']", "$12.34"
    assert_no_text I18n.t("vests.form.price_found")
    fill_in I18n.t("vests.form.date"), with: @day_before
    find_field(I18n.t("vests.form.date")).send_keys(:tab)

    assert_field "vest[price]", with: "12.34"
  end

  test "a vest saved while the close for a new date is being looked up gets that date's close" do
    visit new_vest_path(account_id: @account.id)

    fill_in I18n.t("vests.form.vested_qty"), with: 10
    fill_in I18n.t("vests.form.ticker"), with: "VCLOSE"
    fill_in I18n.t("vests.form.date"), with: @close_day
    find_field(I18n.t("vests.form.date")).send_keys(:tab)
    assert_field "vest[price]", with: "12.34"

    hold_close_lookups
    fill_in I18n.t("vests.form.date"), with: @day_before
    find_field(I18n.t("vests.form.date")).send_keys(:tab)
    wait_for_held_lookup
    assert_field "vest[price]", with: ""

    click_button I18n.t("vests.form.create")

    assert_text I18n.t("vests.create.success")
    vest = @account.entries.where(entryable_type: "Trade").order(:created_at).last
    assert_equal BigDecimal("11.5"), vest.trade.price
  end

  test "a price typed and then cleared lets the looked-up close follow the date again" do
    visit new_vest_path(account_id: @account.id)

    fill_in I18n.t("vests.form.ticker"), with: "VCLOSE"
    fill_in "vest[price]", with: "13"
    fill_in "vest[price]", with: ""
    fill_in I18n.t("vests.form.date"), with: @close_day
    find_field(I18n.t("vests.form.date")).send_keys(:tab)
    assert_field "vest[price]", with: "12.34"

    fill_in I18n.t("vests.form.date"), with: @day_before
    find_field(I18n.t("vests.form.date")).send_keys(:tab)

    assert_field "vest[price]", with: "11.5"
  end

  test "a lookup for the old date doesn't fill a price typed, then cleared, after the date changed" do
    visit new_vest_path(account_id: @account.id)
    hold_close_lookups

    fill_in I18n.t("vests.form.ticker"), with: "VCLOSE"
    fill_in I18n.t("vests.form.date"), with: @close_day
    find_field(I18n.t("vests.form.date")).send_keys(:tab)
    wait_for_held_lookup

    fill_in "vest[price]", with: "13"
    fill_in I18n.t("vests.form.date"), with: @day_before
    find_field(I18n.t("vests.form.date")).send_keys(:tab)
    fill_in "vest[price]", with: ""
    answer_held_lookup

    assert_field "vest[price]", with: ""
  end

  test "a keystroke the money field refuses leaves the looked-up close following the date" do
    visit new_vest_path(account_id: @account.id)

    fill_in I18n.t("vests.form.ticker"), with: "VCLOSE"
    fill_in I18n.t("vests.form.date"), with: @close_day
    find_field(I18n.t("vests.form.date")).send_keys(:tab)
    assert_field "vest[price]", with: "12.34"

    # A second decimal point is refused, so the field keeps the close.
    find_field("vest[price]").send_keys(:end, ".")
    assert_field "vest[price]", with: "12.34"
    fill_in I18n.t("vests.form.date"), with: @day_before
    find_field(I18n.t("vests.form.date")).send_keys(:tab)

    assert_field "vest[price]", with: "11.5"
  end

  test "a keystroke the money field converts makes the price the user's" do
    visit new_vest_path(account_id: @account.id)

    fill_in I18n.t("vests.form.ticker"), with: "VCLOSE"
    fill_in I18n.t("vests.form.date"), with: @close_day
    find_field(I18n.t("vests.form.date")).send_keys(:tab)
    assert_field "vest[price]", with: "12.34"

    # The money field enters an "x" as the "*" it means, itself.
    find_field("vest[price]").send_keys(:end, "x", :tab)
    typed = find_field("vest[price]").value
    assert_equal "12.34*", typed
    fill_in I18n.t("vests.form.date"), with: @day_before
    find_field(I18n.t("vests.form.date")).send_keys(:tab)

    assert_field "vest[price]", with: typed
    assert_no_text I18n.t("vests.form.price_found")
  end

  test "a price pasted while the close is being looked up is kept when the close comes first" do
    visit new_vest_path(account_id: @account.id)

    fill_in I18n.t("vests.form.ticker"), with: "VCLOSE"
    fill_in I18n.t("vests.form.date"), with: @close_day
    find_field(I18n.t("vests.form.date")).send_keys(:tab)
    assert_field "vest[price]", with: "12.34"

    hold_close_lookups
    fill_in I18n.t("vests.form.date"), with: @day_before
    find_field(I18n.t("vests.form.date")).send_keys(:tab)
    wait_for_held_lookup

    # The close answers after the paste but before the paste is marked as typed.
    hold_timers
    paste_into "input[name='vest[price]']", "$15.20"
    pasted = find_field("vest[price]").value
    assert_not_equal "", pasted
    answer_held_lookup(wait: "setTimeoutNow")
    release_timers

    assert_field "vest[price]", with: pasted
    assert_no_text I18n.t("vests.form.price_found")

    release_close_lookups
    fill_in I18n.t("vests.form.date"), with: @close_day
    find_field(I18n.t("vests.form.date")).send_keys(:tab)
    assert_field "vest[price]", with: pasted
  end

  test "a vest sent and refused while its close was being looked up looks the close up again" do
    visit new_vest_path(account_id: @account.id)
    hold_close_lookups

    fill_in I18n.t("vests.form.vested_qty"), with: 10
    fill_in I18n.t("vests.form.units_withheld"), with: 11
    fill_in I18n.t("vests.form.ticker"), with: "VCLOSE"
    fill_in I18n.t("vests.form.date"), with: @close_day
    find_field(I18n.t("vests.form.date")).send_keys(:tab)
    wait_for_held_lookup
    release_close_lookups

    click_button I18n.t("vests.form.create")
    assert_text I18n.t("vests.form.withheld_exceeds_vested")

    assert_field "vest[price]", with: "12.34"
    assert_text I18n.t("vests.form.price_found")
  end

  test "picking another currency for the vest looks up the close in that currency" do
    euro = Security.create!(ticker: "VEURO", name: "Vest euro")
    Security::Price.create!(security: euro, date: @close_day, price: BigDecimal("10.2"), currency: "EUR")
    visit new_vest_path(account_id: @account.id)

    fill_in I18n.t("vests.form.ticker"), with: "VEURO"
    fill_in I18n.t("vests.form.date"), with: @close_day
    find_field(I18n.t("vests.form.date")).send_keys(:tab)
    assert_text I18n.t("vests.form.price_missing")

    find("select[name='vest[currency]']").find("option[value='EUR']").select_option

    assert_field "vest[price]", with: "10.2"
  end

  private
    # Holds the close lookup's answer until answer_held_lookup.
    def hold_close_lookups
      page.execute_script(<<~JS)
        const fetchNow = window.fetch;
        window.fetchNow = fetchNow;
        window.fetch = (url, options) => {
          if (!String(url).includes("/vests/close")) return fetchNow(url, options);
          return new Promise((resolve) => {
            window.answerClose = () => {
              const answer = fetchNow(url, options);
              // Cloned before the form reads it, however fast it comes.
              window.closeAnswer = answer.then((response) => response.clone());
              resolve(answer);
            };
          });
        };
      JS
    end

    # Lookups from here on are answered; one already held stays held.
    def release_close_lookups
      page.execute_script("window.fetch = window.fetchNow")
    end

    def wait_for_held_lookup
      Timeout.timeout(Capybara.default_max_wait_time) do
        sleep 0.1 until page.evaluate_script("typeof window.answerClose === 'function'")
      end
    end

    def answer_held_lookup(wait: "setTimeout")
      page.execute_script("window.answerClose()")
      page.evaluate_async_script(<<~JS)
        const done = arguments[0];
        window.closeAnswer.then((response) => response.json()).then(() => window.#{wait}(done, 100));
      JS
    end

    # Holds the page's timers, so what was put off runs only on release_timers.
    def hold_timers
      page.execute_script(<<~JS)
        window.heldTimers = [];
        window.setTimeoutNow = window.setTimeout;
        window.setTimeout = (callback) => window.heldTimers.push(callback);
      JS
    end

    def release_timers
      page.execute_script(<<~JS)
        window.setTimeout = window.setTimeoutNow;
        window.heldTimers.forEach((callback) => callback());
      JS
    end

    # As a paste from a statement: the money field cancels it and enters the amount itself.
    def paste_into(selector, text)
      page.execute_script(<<~JS, find(selector), text)
        const [input, text] = arguments
        const data = new DataTransfer()
        data.setData("text/plain", text)
        input.focus()
        input.dispatchEvent(new ClipboardEvent("paste", { clipboardData: data, bubbles: true, cancelable: true }))
      JS
    end

    def tax_rows
      all("[data-vest-form-target='row']")
    end

    def pick_tax_category(category)
      within(tax_rows.first) do
        find("[data-select-target='button']").click
        find("[role='option'][data-value='#{category.id}']").click
      end
    end

    def fill_tax_line(name, amount)
      fill_in I18n.t("vests.form.tax_name"), with: name
      fill_in I18n.t("vests.form.tax_amount"), with: amount
    end

    def assert_symbol(symbol)
      assert_selector "[data-money-field-target='symbol']", text: symbol
    end

    def assert_summary(**figures)
      figures.each do |key, text|
        assert_selector "[data-vest-form-target='#{key.to_s.camelize(:lower)}']", exact_text: text
      end
    end
end
