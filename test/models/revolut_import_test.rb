require "test_helper"

class RevolutImportTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
  end

  test "default column mappings are applied after create" do
    import = @family.imports.create!(type: "RevolutImport")

    RevolutImport.default_column_mappings.each do |attribute, value|
      assert_equal value, import.public_send(attribute)
    end
  end

  test "imports only completed rows and appends non-current products" do
    import = revolut_import(file_fixture("imports/revolut.csv").read)
    import.generate_rows_from_csv

    rows = import.rows.order(:source_row_number)
    assert_equal 5, rows.size
    assert rows.none? { |row| row.notes.include?("Pending Shop") }

    pocket = rows.find { |row| row.account == "Risparmi" }
    assert_includes pocket.name, "· Risparmi"

    esselunga = rows.find { |row| row.notes == "Esselunga" }
    assert_equal Date.new(2026, 8, 2), Date.iso8601(esselunga.date_iso)
    assert_equal BigDecimal("-45.2"), esselunga.amount.to_d
    assert_equal BigDecimal("45.2"), esselunga.signed_amount
  end

  test "parses english revolut export and treats Current as the main product" do
    import = revolut_import(file_fixture("imports/revolut_en.csv").read)
    import.preset_for_uploaded_csv
    import.save!
    import.generate_rows_from_csv

    rows = import.rows.order(:source_row_number)
    assert_equal 3, rows.size
    assert rows.none? { |row| row.notes.include?("Pending Shop") }

    current = rows.find { |row| row.notes == "Grocery Store" }
    assert_equal "Grocery Store", current.name
    assert_equal BigDecimal("45.2"), current.signed_amount

    savings = rows.find { |row| row.account == "Savings" }
    assert_includes savings.name, "· Savings"
  end

  test "rejects unrecognized csv headers" do
    import = revolut_import(<<~CSV)
      Foo,Bar
      1,2
    CSV

    assert_raises(ActiveRecord::RecordInvalid) { import.generate_rows_from_csv }
  end

  test "preserves an explicitly supplied semicolon separator" do
    import = @family.imports.create!(
      type: "RevolutImport",
      col_sep: ";",
      raw_file_str: <<~CSV
        Type;Product;Completed Date;Description;Amount;Currency;State
        Card;Current;2026-08-01;Coffee;-3.50;EUR;COMPLETED
      CSV
    )

    assert_equal ";", import.col_sep
    import.generate_rows_from_csv
    assert_equal 1, import.rows.count
  end

  test "preset does not overwrite an explicitly supplied separator" do
    csv = [
      "Type;Product;Completed Date;Description;Amount;Currency;State;\"Extra,,,,,,,,\"",
      "Card;Current;2026-08-01;Coffee;-3.50;EUR;COMPLETED;x"
    ].join("\n")

    import = @family.imports.create!(
      type: "RevolutImport",
      col_sep: ";",
      raw_file_str: csv
    )

    import.preset_for_uploaded_csv
    assert_equal ";", import.col_sep
    import.generate_rows_from_csv
    assert_equal 1, import.rows.count
  end

  test "keeps malformed amount rows for clean validation" do
    import = revolut_import(<<~CSV)
      Type,Product,Completed Date,Description,Amount,Currency,State
      Card,Current,2026-08-01,Bad Amount,abc,EUR,COMPLETED
      Card,Current,2026-08-02,Good,-10.00,EUR,COMPLETED
    CSV
    import.generate_rows_from_csv

    rows = import.rows.order(:source_row_number)
    assert_equal 2, rows.size
    assert_not rows.first.valid?
    assert rows.second.valid?
  end

  test "folds Fee into amount when Revolut excludes it from Amount" do
    import = revolut_import(<<~CSV)
      Type,Product,Completed Date,Description,Amount,Fee,Currency,State
      Card,Current,2026-08-01,ATM Withdrawal,-100.00,2.50,EUR,COMPLETED
      Topup,Current,2026-08-02,Salary,1000.00,0,EUR,COMPLETED
    CSV
    import.generate_rows_from_csv

    atm = import.rows.find { |row| row.notes == "ATM Withdrawal" }
    assert_equal BigDecimal("-102.5"), atm.amount.to_d
    assert_equal BigDecimal("102.5"), atm.signed_amount

    salary = import.rows.find { |row| row.notes == "Salary" }
    assert_equal BigDecimal("1000.0"), salary.amount.to_d
  end

  test "keeps malformed Fee rows invalid for clean validation" do
    import = revolut_import(<<~CSV)
      Type,Product,Completed Date,Description,Amount,Fee,Currency,State
      Card,Current,2026-08-01,Bad Fee,-100.00,abc,EUR,COMPLETED
      Card,Current,2026-08-02,Good,-10.00,0,EUR,COMPLETED
    CSV
    import.generate_rows_from_csv

    rows = import.rows.order(:source_row_number)
    assert_equal 2, rows.size
    assert_includes rows.first.amount, "abc"
    assert_not rows.first.valid?
    assert rows.second.valid?
    assert_equal BigDecimal("-10.0"), rows.second.amount.to_d
  end

  test "generates rows for hyphenated Completed-Date header" do
    import = revolut_import(<<~CSV)
      Type,Product,Completed-Date,Description,Amount,Currency,State
      Card,Current,2026-08-01,Coffee,-3.50,EUR,COMPLETED
    CSV
    import.generate_rows_from_csv

    assert_equal 1, import.rows.count
    assert_equal "Coffee", import.rows.first.name
  end

  test "publish currency defers blank cells to the mapped account and keeps explicit cells" do
    account = accounts(:depository)
    account.update!(currency: "EUR")
    assert_equal "USD", @family.currency

    import = revolut_import(<<~CSV)
      Type,Product,Completed Date,Description,Amount,Currency,State
      Card,Current,2026-08-01,Blank,-10.00,,COMPLETED
      Card,Current,2026-08-02,Explicit USD,-20.00,USD,COMPLETED
      Card,Current,2026-08-03,Explicit EUR,-30.00,EUR,COMPLETED
    CSV
    import.generate_rows_from_csv

    rows = import.rows.order(:source_row_number).to_a
    assert_equal 3, rows.size
    assert rows.all?(&:valid?)

    blank, explicit_usd, explicit_eur = rows
    assert_equal "EUR", import.send(:effective_row_currency, blank, account)
    assert_equal "USD", import.send(:effective_row_currency, explicit_usd, account)
    assert_equal "EUR", import.send(:effective_row_currency, explicit_eur, account)

    blank.update_and_sync(currency: "GBP")
    assert_equal "GBP", import.send(:effective_row_currency, blank, account)

    # Editing back to the generation-time placeholder still counts as edited.
    blank.update_and_sync(currency: "USD")
    assert_equal "USD", import.send(:effective_row_currency, blank, account)
  end

  test "publish currency ignores the stale placeholder when the family currency changed after generation" do
    account = accounts(:depository)
    account.update!(currency: "EUR")

    import = revolut_import(<<~CSV)
      Type,Product,Completed Date,Description,Amount,Currency,State
      Card,Current,2026-08-01,Blank,-10.00,,COMPLETED
    CSV
    import.generate_rows_from_csv
    row = import.rows.first
    assert_equal "USD", row.currency

    @family.update!(currency: "GBP")
    assert_equal "EUR", import.send(:effective_row_currency, row, account)
  end

  test "publish preserves existing notes and lock state on a duplicate bank transaction" do
    account = accounts(:depository)
    account.update!(currency: "EUR")

    import = @family.imports.create!(
      type: "RevolutImport",
      account: account,
      raw_file_str: <<~CSV
        Type,Product,Completed Date,Description,Amount,Currency,State
        Card,Current,2026-08-01,Coffee,-3.50,EUR,COMPLETED
      CSV
    )
    import.generate_rows_from_csv

    entry = account.entries.create!(
      name: "Coffee",
      date: Date.new(2026, 8, 1),
      amount: BigDecimal("3.5"),
      currency: "EUR",
      notes: "keep me",
      entryable: Transaction.new
    )

    assert_no_difference("Entry.count") { import.import! }
    assert_equal "keep me", entry.reload.notes
    assert_equal false, entry.reload.import_locked
  end

  test "publish currency honors a Clean edit when the statement has no Currency header" do
    account = accounts(:depository)
    account.update!(currency: "EUR")

    import = revolut_import(<<~CSV)
      Type,Product,Completed Date,Description,Amount,State
      Card,Current,2026-08-01,Coffee,-10.00,COMPLETED
    CSV
    import.generate_rows_from_csv
    row = import.rows.first

    assert_equal "EUR", import.send(:effective_row_currency, row, account)

    row.update_and_sync(currency: "GBP")
    assert_equal "GBP", import.send(:effective_row_currency, row, account)
  end

  test "not publishable without a target account or account mappings" do
    import = revolut_import(<<~CSV)
      Type,Product,Completed Date,Description,Amount,Currency,State
      Card,Current,2026-08-01,Coffee,-3.50,EUR,COMPLETED
    CSV
    import.generate_rows_from_csv

    assert_not import.publishable?
    assert_not import.publishable_from_validation_stats?(invalid_rows_count: 0)

    import.update!(account: accounts(:depository))
    assert import.publishable?
  end

  test "imports rows with blank state when State column is present" do
    import = revolut_import(<<~CSV)
      Type,Product,Completed Date,Description,Amount,Currency,State
      Card,Current,2026-08-01,No State,-12.00,EUR,
      Card,Current,2026-08-02,Pending,-9.00,EUR,PENDING
    CSV
    import.generate_rows_from_csv

    assert_equal 1, import.rows.count
    assert_equal "No State", import.rows.first.notes
  end

  private
    def revolut_import(csv)
      @family.imports.create!(type: "RevolutImport", raw_file_str: csv)
    end
end
