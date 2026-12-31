require "test_helper"

class VestsControllerTest < ActionDispatch::IntegrationTest
  include ActionView::RecordIdentifier

  setup do
    sign_in @user = users(:family_admin)
    @account = accounts(:investment)
    @federal = @account.family.categories.create!(name: "Federal tax")
  end

  test "choosing a vest on the trade form opens the vest form" do
    get new_trade_url(account_id: @account.id, type: "vest")

    assert_redirected_to new_vest_url(account_id: @account.id)
  end

  test "the trade form offers a vest only on an investment account" do
    get new_trade_url(account_id: @account.id)
    assert_select "option[value=vest]"

    get new_trade_url(account_id: accounts(:crypto).id)
    assert_select "option[value=vest]", count: 0
  end

  test "the vest form takes the shares, the withheld shares, the income category, and the tax lines" do
    get new_vest_url(account_id: @account.id)

    assert_response :success
    %w[vested_qty units_withheld price income_category_id].each { |field| assert_select "[name='vest[#{field}]']" }
    assert_select "[name='vest[tax_lines][0][name]']"
    assert_select "[name='vest[tax_lines][0][category_id]']"
    assert_select "[name='vest[tax_lines][0][amount]']"
  end

  test "creates a vest with its income and taxes" do
    assert_difference -> { @account.entries.count }, 3 do
      post vests_url(account_id: @account.id), params: { vest: vest_params }
    end

    vest = @account.entries.joins("JOIN trades ON trades.id = entries.entryable_id")
                   .where(entryable_type: "Trade", trades: { investment_activity_label: Trade::VEST_LABEL }).last
    assert_equal 70, vest.trade.qty
    assert_equal [ -1000, 300 ], vest.vest_parts.map(&:amount).sort
    assert_redirected_to account_url(@account)
  end

  test "a new vest's currency is picked with its price, and a saved vest's is shown but fixed" do
    get new_vest_url(account_id: @account.id)
    assert_select "select[name='vest[currency]']:not([disabled])"

    post vests_url(account_id: @account.id), params: { vest: vest_params.merge(currency: "EUR") }
    vest = @account.entries.order(:created_at).last.vest
    assert_equal [ "EUR" ], [ vest, *vest.vest_parts ].map(&:currency).uniq

    get vest_url(vest)
    assert_select "select[name='vest[currency]'][disabled] option[selected][value=EUR]"
  end

  test "a vest sent with an amount that isn't a number comes back with its errors and the amount as typed" do
    post vests_url(account_id: @account.id), params: { vest: vest_params.merge(price: "abc") }

    assert_response :unprocessable_entity
    assert_select "[name='vest[price]'][value='abc']"
  end

  test "a tax amount that isn't a number comes back as typed" do
    post vests_url(account_id: @account.id), params: { vest: vest_params.merge(tax_lines: { "0" => { name: "Federal", amount: "300oops" } }) }

    assert_response :unprocessable_entity
    assert_select "[name='vest[tax_lines][0][amount]'][value='300oops']"
  end

  test "opening the vest, its income, or a tax opens the vest screen" do
    vest = create_vest

    get trade_url(vest)
    assert_redirected_to vest_url(vest)

    vest.vest_parts.each do |part|
      get transaction_url(part)
      assert_redirected_to vest_url(vest)
    end

    get vest_url(vest)
    assert_response :success
    assert_select "[name='vest[vested_qty]'][value='100']"
  end

  test "the vest screen shows the saved shares, price, and taxes without the columns' padding" do
    vest = create_vest

    get vest_url(vest)
    assert_select "[name='vest[vested_qty]'][value='100']"
    assert_select "[name='vest[units_withheld]'][value='30']"
    assert_select "[name='vest[price]'][value='10.00']"
    assert_select "[name='vest[tax_lines][0][amount]'][value='300.00']"
  end

  test "the vest screen carries a generated tax's entry, so a save from it edits that entry" do
    form = Trade::VestForm.new(account: @account, manual_ticker: "AAPL", date: Date.current, vested_qty: 100, units_withheld: 30, price: 10)
    assert form.save, form.errors.full_messages.to_sentence

    get vest_url(form.entry)
    assert_select "input[type=hidden][name='vest[generated_tax_id]'][value='#{Trade::VestForm.parts_of(form.entry).second.first.id}']"
  end

  test "the vest screen shows a tax to the places it's stored, so saving it unchanged keeps it" do
    vest = create_vest(tax_amount: BigDecimal("300.1234"))

    get vest_url(vest)
    assert_select "[name='vest[tax_lines][0][amount]'][value='300.1234']"
  end

  test "the vest screen shows the sale's fee to the places it's stored" do
    form = Trade::VestForm.new(account: @account, manual_ticker: "AAPL", date: Date.current, vested_qty: 100, price: 10,
                               sold_qty: 30, sold_fee: BigDecimal("1.2345"))
    assert form.save, form.errors.full_messages.to_sentence

    get vest_url(form.entry)
    assert_select "[name='vest[sold_fee]'][value='1.2345']"
  end

  test "the vest screen shows the saved sale without the columns' padding" do
    form = Trade::VestForm.new(account: @account, manual_ticker: "AAPL", date: Date.current, vested_qty: 100, price: 10,
                               sold_qty: 30, sold_price: 11, sold_fee: 5)
    assert form.save, form.errors.full_messages.to_sentence

    get vest_url(form.entry)
    assert_select "[name='vest[sold_qty]'][value='30']"
    assert_select "[name='vest[sold_price]'][value='11.00']"
    assert_select "[name='vest[sold_fee]'][value='5.00']"
  end

  test "opening a vest's sale for taxes opens the vest screen" do
    form = Trade::VestForm.new(account: @account, manual_ticker: "AAPL", date: Date.current, vested_qty: 100, price: 10, sold_qty: 30)
    assert form.save, form.errors.full_messages.to_sentence
    sale = Trade::VestForm.parts_of(form.entry).last

    get trade_url(sale)
    assert_redirected_to vest_url(form.entry)
  end

  test "saving the vest screen updates the shares, the income, and the taxes together" do
    vest = create_vest
    part_ids = vest.vest_parts.pluck(:id).sort
    tax_id = Trade::VestForm.parts_of(vest).second.first.id

    patch vest_url(vest), params: { vest: vest_params(units_withheld: 40, tax_amount: 400, tax_id: tax_id) }

    vest.reload
    assert_equal 60, vest.trade.qty
    assert_equal [ -1000, 400 ], vest.vest_parts.map(&:amount).sort
    assert_equal part_ids, vest.vest_parts.pluck(:id).sort, "the same entries, updated in place"
  end

  test "a save from a vest screen opened before another save is refused and changes nothing" do
    vest = create_vest(tax_amount: 220)
    tax_id = Trade::VestForm.parts_of(vest).second.first.id
    federal = vest_params(tax_amount: 220, tax_id: tax_id)[:tax_lines]
    opened = vest_version(vest)

    patch vest_url(vest), params: { vest: vest_params.merge(version: opened, tax_lines: federal.merge("1" => { name: "State", amount: 80 })) }
    assert_equal [ -1000, 80, 220 ], vest.vest_parts.reload.map(&:amount).sort

    # The first page again, with only the income's category changed.
    patch vest_url(vest), params: { vest: vest_params.merge(version: opened, tax_lines: federal, income_category_id: @federal.id) }
    assert_equal [ -1000, 80, 220 ], vest.vest_parts.reload.map(&:amount).sort
    assert_response :unprocessable_entity
    assert_select "*", text: I18n.t("vests.form.changed_since_opened")
    assert_nil Trade::VestForm.parts_of(vest).first.transaction.category_id
  end

  test "a save from a vest screen opened before a sale for taxes was added is refused and keeps the sale" do
    vest = create_vest(units_withheld: 0)
    params = vest_params(units_withheld: 0, tax_id: Trade::VestForm.parts_of(vest).second.first.id)
    opened = vest_version(vest)

    patch vest_url(vest), params: { vest: params.merge(version: opened, sold_qty: 30, sold_price: 10) }
    patch vest_url(vest), params: { vest: params.merge(version: opened, income_category_id: @federal.id) }

    assert_response :unprocessable_entity
    assert_equal(-30, Trade::VestForm.parts_of(vest.reload).third.trade.qty)
  end

  test "notes added on the vest screen don't stop it from being saved" do
    vest = create_vest
    opened = vest_version(vest)

    patch transaction_url(Trade::VestForm.parts_of(vest).first), params: { entry: { notes: "Paystub 2026-11" } }
    patch vest_url(vest), params: { vest: vest_params(tax_amount: 250).merge(version: opened) }

    assert_redirected_to account_url(@account)
    assert_equal [ -1000, 250 ], vest.vest_parts.reload.map(&:amount).sort
  end

  test "saving the vest screen with every tax line removed saves the withheld shares' value as the one tax" do
    vest = create_vest(units_withheld: 30, tax_amount: 250)

    patch vest_url(vest), params: { vest: vest_params(units_withheld: 30).except(:tax_lines) }

    assert_equal [ 300 ], Trade::VestForm.parts_of(vest.reload).second.map(&:amount)
  end

  test "the vest screen's exclude switch keeps the income and taxes out of the cash flow" do
    vest = create_vest

    patch vest_url(vest), params: { vest: vest_params.merge(excluded: "1") }
    assert vest.reload.vest_parts.all?(&:excluded?)

    get vest_url(vest)
    assert_select "input[type=checkbox][name='vest[excluded]'][checked]"
  end

  test "deleting the vest deletes its income and taxes" do
    vest = create_vest

    assert_difference -> { @account.entries.count }, -3 do
      delete vest_url(vest)
    end
  end

  test "deleting a vest deletes its sale for taxes too" do
    form = Trade::VestForm.new(account: @account, manual_ticker: "AAPL", date: Date.current, vested_qty: 100, price: 10, sold_qty: 30)
    assert form.save, form.errors.full_messages.to_sentence
    sale = Trade::VestForm.parts_of(form.entry).last

    delete vest_url(form.entry)
    assert_not Entry.exists?(sale.id)
  end

  test "notes saved on the vest screen redraw the income's row as the list it was opened from shows it" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true, "transactions_compact" => true, "transactions_group_by_date" => false))
    vest = create_vest
    income = Trade::VestForm.parts_of(vest).first

    get transaction_url(income, view_ctx: "account", is_filtered: "0")
    follow_redirect!
    context = css_select("form[action='#{transaction_path(income)}'] input[type=hidden]").to_h { |field| [ field["name"], field["value"] ] }.slice("view_ctx", "is_filtered")
    assert_equal({ "view_ctx" => "account", "is_filtered" => "0" }, context)

    patch transaction_url(income), params: { entry: { notes: "Paystub" }, **context }, as: :turbo_stream
    assert_select "turbo-stream[target='#{dom_id(income)}']" do |row|
      assert_match(/w-30 shrink-0 justify-end/, row.to_s, "the row should keep its running balance")
    end

    # A refused save shows the screen again, still opened from the account's page.
    patch vest_url(vest), params: { vest: vest_params.merge(vested_qty: 0) }, headers: { "Referer" => account_url(@account) }
    assert_response :unprocessable_entity
    assert_select "form[action='#{transaction_path(income)}'] input[name=view_ctx][value=account]"
  end

  test "the vest screen keeps the paystub's notes and attachments on the vest's income" do
    vest = create_vest
    income = Trade::VestForm.parts_of(vest).first

    get vest_url(vest)
    assert_select "form[action='#{transaction_path(income)}'] textarea[name='entry[notes]']"
    assert_select "form[action='#{transaction_attachments_path(income.transaction)}'] input[type=file]"

    patch transaction_url(income), params: { entry: { notes: "Paystub 2026-11" } }
    assert_equal "Paystub 2026-11", income.reload.notes

    assert_difference -> { income.transaction.attachments.count }, 1 do
      post transaction_attachments_url(income.transaction), params: { attachment: fixture_file_upload("profile_image.png", "image/png") }
    end
  end

  test "a user who can only read the account sees the vest read-only, with no Save or Delete" do
    vest = create_vest
    AccountShare.create!(account: @account, user: users(:family_member), permission: "read_only", include_in_finances: true)
    sign_in users(:family_member)

    get vest_url(vest)

    assert_response :success
    assert_select "form[action='#{vest_path(vest)}'] fieldset[disabled]"
    assert_select "form[action='#{vest_path(vest)}'] fieldset button[type=submit]", count: 0
    assert_select "form[action='#{vest_path(vest)}'] input[name=_method][value=delete]", count: 0
  end

  test "an owner sees the vest's fields, Save, and Delete" do
    vest = create_vest

    get vest_url(vest)

    assert_select "form[action='#{vest_path(vest)}'] fieldset:not([disabled])"
    assert_select "form[action='#{vest_path(vest)}'] fieldset button[type=submit]", count: 1
    assert_select "form[action='#{vest_path(vest)}'] input[name=_method][value=delete]", count: 1
  end

  test "the form looks up the vest-day close, without saving a typed ticker as a security" do
    day = 3.days.ago.to_date
    security = Security.create!(ticker: "VCLOSE", name: "Vest close")
    Security::Price.create!(security: security, date: day, price: BigDecimal("12.34"), currency: "USD")

    get close_vests_url(account_id: @account.id, date: day, manual_ticker: "vclose")
    assert_equal "12.34", response.parsed_body["price"]

    assert_no_difference -> { Security.count } do
      get close_vests_url(account_id: @account.id, date: day, manual_ticker: "TYPO")
    end
    assert_nil response.parsed_body["price"]
  end

  test "the close lookup for a picked ticker reads what Sure has and writes nothing" do
    day = 3.days.ago.to_date
    security = Security.create!(ticker: "VPICK", name: "Vest pick", exchange_operating_mic: "XNAS")
    Security::Price.create!(security: security, date: day, price: BigDecimal("8.5"), currency: "USD")

    assert_no_difference [ "Security.count", "Security::Price.count" ] do
      get close_vests_url(account_id: @account.id, date: day, ticker: "VPICK|XNAS")
      assert_equal "8.5", response.parsed_body["price"]

      get close_vests_url(account_id: @account.id, date: day, ticker: "NOTYET|XNAS")
      assert_nil response.parsed_body["price"]
    end
  end

  test "a new vest with no date and no price is refused with a message, and the close lookup without a date finds none" do
    get close_vests_url(account_id: @account.id, manual_ticker: "AAPL")
    assert_response :success
    assert_nil response.parsed_body["price"]

    assert_no_difference "Entry.count" do
      post vests_url(account_id: @account.id), params: { vest: { manual_ticker: "AAPL", date: "", vested_qty: 100, price: "" } }
    end
    assert_response :unprocessable_entity
  end

  test "the close lookup only reads the user's own accounts" do
    day = Date.current
    foreign = families(:empty).accounts.create!(name: "Foreign", currency: "USD", balance: 0, accountable: Investment.new, owner: users(:empty))

    get close_vests_url(account_id: foreign.id, date: day, manual_ticker: "AAPL")
    assert_response :not_found
  end

  test "the close lookup reads the close in the currency picked for the vest" do
    day = 3.days.ago.to_date
    security = Security.create!(ticker: "VCUR", name: "Vest currency")
    Security::Price.create!(security: security, date: day, price: BigDecimal("20"), currency: "EUR")

    get close_vests_url(account_id: @account.id, date: day, manual_ticker: "VCUR")
    assert_nil response.parsed_body["price"]

    get close_vests_url(account_id: @account.id, date: day, manual_ticker: "VCUR", currency: "EUR")
    assert_equal "20.0", response.parsed_body["price"]
  end

  test "a trade that is not a vest has no vest screen" do
    get vest_url(entries(:trade))

    assert_response :not_found
  end

  test "a vest's tax isn't offered as a transfer, and matching it anyway is refused with the reason" do
    tax = create_vest.vest_parts.find { |part| part.amount.positive? }

    get category_dropdown_url(transaction_id: tax.entryable_id)
    assert_response :success
    assert_select "a[href=?]", new_transaction_transfer_match_path(tax), count: 0

    assert_no_difference [ "Transfer.count", "Entry.count" ] do
      post transaction_transfer_match_url(tax), params: { transfer_match: { method: "new", target_account_id: accounts(:depository).id } }
    end
    assert_redirected_to transactions_url
    assert_equal I18n.t("activerecord.errors.models.transfer.vest_part"), flash[:alert]
  end

  test "the exclude switch is named and described for screen readers" do
    get new_vest_url(account_id: @account.id)

    switch = css_select("input[role=switch][name='vest[excluded]']").first
    assert_select "##{switch["aria-labelledby"]}", text: I18n.t("vests.form.exclude")
    assert_select "##{switch["aria-describedby"]}", text: I18n.t("vests.form.exclude_description")
  end

  private
    def vest_params(units_withheld: 30, tax_amount: 300, tax_id: nil)
      {
        manual_ticker: "AAPL", date: Date.current, vested_qty: 100, units_withheld: units_withheld, price: 10,
        tax_lines: { "0" => { id: tax_id, name: "Federal", category_id: @federal.id, amount: tax_amount } }
      }
    end

    # The version the vest's screen sends back with a save.
    def vest_version(vest)
      get vest_url(vest)
      css_select("input[type=hidden][name='vest[version]']").first&.[]("value")
    end

    def create_vest(**overrides)
      params = vest_params(**overrides)
      form = Trade::VestForm.new(account: @account, **params.merge(tax_lines: params[:tax_lines].values))
      assert form.save, form.errors.full_messages.to_sentence
      form.entry
    end
end
