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
end
