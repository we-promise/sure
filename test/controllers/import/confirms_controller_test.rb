require "test_helper"

class Import::ConfirmsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
    ensure_tailwind_build
  end

  test "shows if cleaned" do
    import = imports(:transaction)

    TransactionImport.any_instance.stubs(:cleaned?).returns(true)

    get import_confirm_path(import)
    assert_response :success
  end

  test "localizes mapping step labels in German" do
    import = imports(:transaction)
    @user.update!(locale: "de")
    TransactionImport.any_instance.stubs(:cleaned?).returns(true)

    get import_confirm_path(import)

    assert_response :success
    assert_select "span.sr-only", text: "Schritt 1", count: 1
    assert_select "span.sr-only", text: "Schritt 2", count: 1
    assert_select "span.sr-only", text: "Schritt 3", count: 1
  end

  test "preserves mapping step labels in English" do
    import = imports(:transaction)
    @user.update!(locale: "en")
    TransactionImport.any_instance.stubs(:cleaned?).returns(true)

    get import_confirm_path(import)

    assert_response :success
    assert_select "span.sr-only", text: "Step 1", count: 1
    assert_select "span.sr-only", text: "Step 2", count: 1
    assert_select "span.sr-only", text: "Step 3", count: 1
  end

  test "renders the security mapping step for a trade import" do
    import = imports(:trade)
    import.update!(
      account: accounts(:depository),
      raw_file_str: "date,ticker,qty,price,currency,name\n01/01/2024,AAPL,10,150.00,USD,Apple Buy\n",
      date_col_label: "date",
      ticker_col_label: "ticker",
      qty_col_label: "qty",
      price_col_label: "price",
      date_format: "%m/%d/%Y",
      signage_convention: "inflows_positive"
    )
    import.generate_rows_from_csv
    import.sync_mappings
    TradeImport.any_instance.stubs(:cleaned?).returns(true)
    Security.stubs(:providers).returns([ :synth ])

    security_step = import.mapping_steps.index(Import::SecurityMapping) + 1

    get import_confirm_path(import, step: security_step)

    assert_response :success
    assert_select "span.sr-only", text: "Step #{security_step}"
  end

  # The combobox routes async search results to the element with its id, so
  # two rows sharing one id would show every search in the first row.
  test "gives each security combobox on the step its own id" do
    import = imports(:trade)
    import.update!(
      account: accounts(:depository),
      raw_file_str: "date,ticker,qty,price\n01/01/2024,VANGUARD TOTAL BOND,10,80.00\n01/02/2024,ISHARES CORE S&P 500,2,500.00\n",
      date_col_label: "date",
      ticker_col_label: "ticker",
      qty_col_label: "qty",
      price_col_label: "price",
      date_format: "%m/%d/%Y",
      signage_convention: "inflows_positive"
    )
    import.generate_rows_from_csv
    import.sync_mappings
    TradeImport.any_instance.stubs(:cleaned?).returns(true)
    Security.stubs(:providers).returns([ :synth ])

    get import_confirm_path(import, step: import.mapping_steps.index(Import::SecurityMapping) + 1)

    assert_response :success
    # Each combobox also renders an input for its mobile dialog.
    ids = css_select("input[role='combobox']").map { |input| input["id"] }
    assert_equal 4, ids.size
    assert_equal ids.uniq, ids
  end

  test "shows a selected security by name rather than its combobox id" do
    import = imports(:trade)
    import.update!(
      account: accounts(:depository),
      raw_file_str: "date,ticker,qty,price\n01/01/2024,MICROSOFT CORP,10,400.00\n",
      date_col_label: "date",
      ticker_col_label: "ticker",
      qty_col_label: "qty",
      price_col_label: "price",
      date_format: "%m/%d/%Y",
      signage_convention: "inflows_positive"
    )
    import.generate_rows_from_csv
    import.sync_mappings
    import.mappings.securities.find_by!(key: "MICROSOFT CORP")
      .update!(value: "MSFT|XNAS|", mappable: securities(:msft))
    TradeImport.any_instance.stubs(:cleaned?).returns(true)
    Security.stubs(:providers).returns([ :synth ])

    get import_confirm_path(import, step: import.mapping_steps.index(Import::SecurityMapping) + 1)

    assert_response :success
    assert_select "[data-hw-combobox-prefilled-display-value='MSFT (NASDAQ) - Microsoft']"
    assert_select "[data-hw-combobox-prefilled-display-value='MSFT|XNAS|']", count: 0
    assert_no_match(/Matched: Microsoft/, response.body)
  end

  test "offers the exchanges of a typed ticker listed on several, keeping what was typed" do
    import = imports(:trade)
    import.update!(
      account: accounts(:depository),
      raw_file_str: "date,ticker,qty,price\n01/01/2024,ABC HOLDINGS,10,400.00\n",
      date_col_label: "date",
      ticker_col_label: "ticker",
      qty_col_label: "qty",
      price_col_label: "price",
      date_format: "%m/%d/%Y",
      signage_convention: "inflows_positive"
    )
    import.generate_rows_from_csv
    import.sync_mappings
    Security.create!(ticker: "ABC", exchange_operating_mic: "XLON", name: "ABC plc")
    Security.create!(ticker: "ABC", exchange_operating_mic: "XNAS", name: "ABC Inc")
    mapping = import.mappings.securities.find_by!(key: "ABC HOLDINGS")
    mapping.update_column(:value, "abc")
    TradeImport.any_instance.stubs(:cleaned?).returns(true)
    Security.stubs(:providers).returns([])

    get import_confirm_path(import, step: import.mapping_steps.index(Import::SecurityMapping) + 1)

    assert_response :success
    assert_select "input[name='import_mapping[value]'][value='abc']"
    assert_select "select[name='import_mapping[exchange_operating_mic]']" do
      assert_select "option[value='XLON']"
      assert_select "option[value='XNAS']"
    end
  end

  test "asks for the exchange of a search result that names none, showing the ticker entered" do
    import = imports(:trade)
    import.update!(
      account: accounts(:depository),
      raw_file_str: "date,ticker,exchange,qty,price\n01/01/2024,TSLA,XNAS,10,400.00\n",
      date_col_label: "date",
      ticker_col_label: "ticker",
      exchange_operating_mic_col_label: "exchange",
      qty_col_label: "qty",
      price_col_label: "price",
      date_format: "%m/%d/%Y",
      signage_convention: "inflows_positive"
    )
    import.generate_rows_from_csv
    import.sync_mappings
    import.mappings.securities.find_by!(key: "TSLA|XNAS").update_column(:value, "TSLA||alpha_vantage")
    TradeImport.any_instance.stubs(:cleaned?).returns(true)
    Security.stubs(:providers).returns([ :synth ])

    get import_confirm_path(import, step: import.mapping_steps.index(Import::SecurityMapping) + 1)

    assert_response :success
    assert_select "[data-hw-combobox-prefilled-display-value='TSLA']"
    assert_select "select[name='import_mapping[exchange_operating_mic]'] option[value]:not([value=''])" do |options|
      assert_equal "XNAS", options.first["value"]
    end
  end

  test "redirects if not cleaned" do
    import = imports(:transaction)

    TransactionImport.any_instance.stubs(:cleaned?).returns(false)

    get import_confirm_path(import)
    assert_redirected_to import_clean_path(import)
    assert_equal "You have invalid data, please edit until all errors are resolved", flash[:alert]
  end
end
