require "application_system_test_case"

class VestsTest < ApplicationSystemTestCase
  setup do
    sign_in @user = users(:family_admin)
    @user.update!(show_sidebar: false, show_ai_sidebar: false)
    @account = accounts(:investment)

    # The offline ticker field, as on the trade form's tests.
    Security.stubs(:provider).returns(nil)
    Security.stubs(:providers).returns([])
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

  private
    def tax_rows
      all("[data-vest-form-target='row']")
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
