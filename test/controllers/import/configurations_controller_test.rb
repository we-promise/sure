require "test_helper"

class Import::ConfigurationsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
    @import = imports(:transaction)
  end

  test "show" do
    get import_configuration_url(@import)
    assert_response :success
  end

  # The assistant can choose a two-digit-year format for a trade CSV; the trade
  # form must offer it, or saving the form to fix another column replaces it.
  test "the trade form keeps a two-digit-year date format" do
    import = imports(:trade)
    import.update!(date_format: "%d/%m/%y")

    get import_configuration_url(import)

    assert_response :success
    assert_select "select[name='import[date_format]'] option[selected][value=?]", "%d/%m/%y"
  end

  test "template suggestion renders German copy and preserves action destinations" do
    ensure_tailwind_build
    @user.update!(locale: "de")
    %w[template_found template_description manually_configure apply_template sample_caption].each do |key|
      assert I18n.exists?("import.configurations.show.#{key}", :de, fallback: false)
    end
    @user.family.imports.create!(type: "TransactionImport", status: "complete")

    get import_configuration_url(@import, template_hint: true)

    assert_response :success
    assert_select "h3", text: "Importvorlage gefunden"
    assert_select "p", text: "Wir haben eine Konfiguration aus einem früheren Import für dieses Konto gefunden. Möchtest du sie für diesen Import übernehmen?"
    assert_select "a[href=?]", import_configuration_path(@import), text: "Manuell konfigurieren"
    assert_select "form[action=?][method=post]", apply_template_import_path(@import) do
      assert_select "input[name=_method][value=put]"
      assert_select "button", text: "Vorlage übernehmen"
    end
  end

  test "template suggestion preserves English copy" do
    ensure_tailwind_build
    @user.update!(locale: "en")
    @user.family.imports.create!(type: "TransactionImport", status: "complete")

    get import_configuration_url(@import, template_hint: true)

    assert_response :success
    assert_select "h3", text: "Template configuration found"
    assert_select "p", text: "We found a configuration from a previous import for this account. Would you like to apply it to this import?"
    assert_select "a", text: "Manually configure"
    assert_select "button", text: "Apply template"
    get import_configuration_url(@import)
    assert_select "h2", text: "Sample data from your uploaded CSV"
  end

  test "manual configuration localizes the sample caption without translating CSV data" do
    ensure_tailwind_build
    @user.update!(locale: "de")
    @import.update!(raw_file_str: "Date,Name,Amount\n2026-01-02,Synthetic Sample,12.34\n", col_sep: ",")

    get import_configuration_url(@import, template_hint: true)

    assert_response :success
    assert_select "h2", text: "Beispieldaten aus deiner hochgeladenen CSV-Datei"
    assert_includes response.body, "Synthetic Sample"
    assert_select "h3", text: "Importvorlage gefunden", count: 0
  end

  test "show renders the YNAB configuration partial" do
    ynab = @user.family.imports.create!(
      type: "YnabImport",
      raw_file_str: file_fixture("imports/ynab.csv").read,
      col_sep: ","
    )

    get import_configuration_url(ynab)

    assert_response :success
  end

  test "the MoneyMoney wizard names the account an IBAN would duplicate" do
    sparkonto = accounts(:depository)
    sparkonto.update!(name: "Sparkonto", notes: "IBAN NL58BUNQ2070945626")
    money_money = money_money_import_with_iban("NL58BUNQ2070945626")
    money_money.prepare_account_mappings!
    mapping = money_money.account_mappings.sole

    patch import_configuration_url(money_money), params: {
      accounts: { mapping.id => { disposition: "new", target_id: "" } }
    }

    assert_redirected_to import_configuration_url(money_money)
    assert_match "Sparkonto", flash[:alert]
    assert_match "NL58BUNQ2070945626", flash[:alert]
    assert_equal "link", mapping.reload.disposition
    assert_equal sparkonto, mapping.mappable
  end

  test "the MoneyMoney wizard renders the IBAN match and the summary" do
    accounts(:depository).update!(name: "Sparkonto", notes: "IBAN NL58BUNQ2070945626")
    money_money = money_money_import_with_iban("NL58BUNQ2070945626")

    get import_configuration_url(money_money)

    assert_response :success
    assert_select "p", text: /matched by IBAN to Sparkonto/
    assert_select "p", text: /1 matched \(1 by IBAN\)/
  end

  test "the wizard asks for an explicit decision on every account" do
    money_money = money_money_import_with_iban(nil)
    money_money.prepare_account_mappings!
    mapping = money_money.account_mappings.sole

    get import_configuration_url(money_money)

    assert_response :success
    # The switch this wizard has always had is the ignore control...
    assert_select "input[name=?]", "accounts[#{mapping.id}][include]"
    # ...and link/create are explicit, with nothing pre-checked when no IBAN
    # match decided it for the person.
    %w[link new].each do |value|
      assert_select "input[type=radio][name=?][value=?]",
        "accounts[#{mapping.id}][disposition]", value
    end
    assert_select "input[type=radio][checked]", count: 0,
      message: "nothing may be decided by silence"
  end

  test "submitting the wizard without a decision creates nothing" do
    money_money = money_money_import_with_iban(nil)
    money_money.prepare_account_mappings!
    mapping = money_money.account_mappings.sole
    account_count = @user.family.accounts.count

    patch import_configuration_url(money_money), params: {
      accounts: { mapping.id => { target_id: "" } }
    }

    assert_redirected_to import_configuration_url(money_money)
    assert_match "Savings", flash[:alert]
    assert_equal account_count, @user.family.accounts.count
    assert_equal "new", mapping.reload.disposition
  end

  test "updating a valid configuration regenerates rows" do
    TransactionImport.any_instance.expects(:generate_rows_from_csv).once

    patch import_configuration_url(@import), params: {
      import: {
        date_col_label: "Date",
        date_format: "%Y-%m-%d",
        name_col_label: "Name",
        category_col_label: "Category",
        tags_col_label: "Tags",
        amount_col_label: "Amount",
        signage_convention: "inflows_positive",
        account_col_label: "Account",
        number_format: "1.234,56"
      }
    }

    assert_redirected_to import_clean_url(@import)
    assert_equal "Import configured successfully.", flash[:notice]

    # Verify configurations were saved
    @import.reload
    assert_equal "Date", @import.date_col_label
    assert_equal "%Y-%m-%d", @import.date_format
    assert_equal "Name", @import.name_col_label
    assert_equal "Category", @import.category_col_label
    assert_equal "Tags", @import.tags_col_label
    assert_equal "Amount", @import.amount_col_label
    assert_equal "inflows_positive", @import.signage_convention
    assert_equal "Account", @import.account_col_label
    assert_equal "1.234,56", @import.number_format
  end

  test "the trade configuration form offers the amount and activity columns" do
    import = imports(:trade)
    import.update!(account: accounts(:investment), raw_file_str: "date,ticker,qty,price,amount,activity\n2024-03-01,AAPL,0,0,12.34,Dividend\n", col_sep: ",")

    get import_configuration_url(import)

    assert_response :success
    assert_select "select[name='import[amount_col_label]'] option[value='amount']"
    assert_select "select[name='import[entity_type_col_label]'] option[value='activity']"

    patch import_configuration_url(import), params: {
      import: {
        date_col_label: "date", date_format: "%Y-%m-%d", ticker_col_label: "ticker",
        qty_col_label: "qty", price_col_label: "price", signage_convention: "inflows_positive",
        number_format: "1,234.56", amount_col_label: "amount", entity_type_col_label: "activity"
      }
    }

    assert_redirected_to import_clean_url(import)
    assert_equal [ "amount", "activity" ], import.reload.values_at(:amount_col_label, :entity_type_col_label)
    assert_equal [ "12.34", "Dividend" ], import.rows.sole.values_at(:amount, :entity_type)
  end
  private

    def money_money_import_with_iban(iban)
      record = {
        type: "Account",
        data: {
          id: "mm-account-1", name: "Savings", currency: "EUR",
          balance: "0.0", cash_balance: "0.0", accountable_type: "Depository",
          accountable: {}, iban: iban, account_number: nil, bic: nil,
          institution_name: nil, notes: nil, status: "active"
        }
      }

      @user.family.imports.create!(
        type: "MoneyMoneyImport", status: "pending", raw_file_str: record.to_json
      )
    end
end
