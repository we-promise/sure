require "test_helper"

class Import::PreflightBankCsvTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @account = accounts(:depository)
  end

  test "preflight accepts english Revolut CSV via bank aliases" do
    csv = file_fixture("imports/revolut_en.csv").read
    result = Import::Preflight.new(
      family: @family,
      params: {
        type: "RevolutImport",
        raw_file_content: csv,
        account_id: @account.id
      }
    ).call

    assert_equal :ok, result.status, result.payload.inspect
    data = result.payload.fetch(:data)
    assert_equal true, data[:valid], data[:errors].inspect
    assert_empty data[:missing_required_headers]
  end

  test "preflight accepts Mediolanum CSV with preamble" do
    csv = file_fixture("imports/mediolanum.csv").read
    result = Import::Preflight.new(
      family: @family,
      params: {
        type: "MediolanumImport",
        raw_file_content: csv,
        account_id: @account.id
      }
    ).call

    assert_equal :ok, result.status, result.payload.inspect
    data = result.payload.fetch(:data)
    assert_equal true, data[:valid], data[:errors].inspect
    assert data[:stats][:rows_count].positive?
  end

  test "preflight requires description header for Revolut generation" do
    csv = "Completed Date,Amount\n2026-08-01,-3.50\n"
    result = Import::Preflight.new(
      family: @family,
      params: {
        type: "RevolutImport",
        raw_file_content: csv,
        account_id: @account.id
      }
    ).call

    assert_equal :ok, result.status
    data = result.payload.fetch(:data)
    assert_equal false, data[:valid]
    assert_includes data[:missing_required_headers], "Descrizione"
  end

  test "preflight rejects mapped labels that bank generators ignore" do
    csv = "Custom Date,Description,Custom Amount\n2026-08-01,Coffee,-3.50\n"
    result = Import::Preflight.new(
      family: @family,
      params: {
        type: "RevolutImport",
        raw_file_content: csv,
        account_id: @account.id,
        date_col_label: "Custom Date",
        amount_col_label: "Custom Amount",
        name_col_label: "Description"
      }
    ).call

    assert_equal :ok, result.status
    data = result.payload.fetch(:data)
    assert_equal false, data[:valid]
    assert_includes data[:missing_required_headers], "Custom Date"
  end

  test "preflight accepts BOM-prefixed Revolut headers" do
    csv = "\uFEFFCompleted Date,Description,Amount\n2026-08-01,Coffee,-3.50\n"
    result = Import::Preflight.new(
      family: @family,
      params: {
        type: "RevolutImport",
        raw_file_content: csv,
        account_id: @account.id
      }
    ).call

    assert_equal :ok, result.status, result.payload.inspect
    data = result.payload.fetch(:data)
    assert_equal true, data[:valid], data[:errors].inspect
    assert_empty data[:missing_required_headers]
  end

  test "preflight and generation agree on hyphenated Completed-Date header" do
    csv = "Type,Product,Completed-Date,Description,Amount,Currency,State\n" \
          "Card,Current,2026-08-01,Coffee,-3.50,EUR,COMPLETED\n"

    result = Import::Preflight.new(
      family: @family,
      params: {
        type: "RevolutImport",
        raw_file_content: csv,
        account_id: @account.id
      }
    ).call

    assert_equal :ok, result.status, result.payload.inspect
    data = result.payload.fetch(:data)
    assert_equal true, data[:valid], data[:errors].inspect
    assert_empty data[:missing_required_headers]

    import = @family.imports.create!(type: "RevolutImport", raw_file_str: csv)
    import.generate_rows_from_csv
    assert_equal 1, import.rows.count
  end

  test "preflight keeps an explicit semicolon separator" do
    # More commas than semicolons in a quoted extra header would fool autodetection.
    csv = [
      "Type;Product;Completed Date;Description;Amount;Currency;State;\"Extra,,,,,,,,\"",
      "Card;Current;2026-08-01;Coffee;-3.50;EUR;COMPLETED;x"
    ].join("\n")

    result = Import::Preflight.new(
      family: @family,
      params: {
        type: "RevolutImport",
        raw_file_content: csv,
        account_id: @account.id,
        col_sep: ";"
      }
    ).call

    assert_equal :ok, result.status, result.payload.inspect
    data = result.payload.fetch(:data)
    assert_equal true, data[:valid], data[:errors].inspect
  end
end
