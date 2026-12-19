require "test_helper"

class MediolanumImportTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
  end

  test "default column mappings are applied after create" do
    import = @family.imports.create!(type: "MediolanumImport")

    MediolanumImport.default_column_mappings.each do |attribute, value|
      assert_equal value, import.public_send(attribute)
    end
  end

  test "skips preamble and parses uscite and entrate with finance signage" do
    import = mediolanum_import(file_fixture("imports/mediolanum.csv").read)
    import.generate_rows_from_csv

    rows = import.rows.order(:source_row_number)
    assert_equal 6, rows.size

    assert_equal Date.new(2026, 7, 31), Date.iso8601(rows.first.date_iso)
    assert_equal BigDecimal("400.0"), rows.first.amount.to_d
    assert_equal BigDecimal("-400.0"), rows.first.signed_amount

    assert_equal BigDecimal("-109.6"), rows.second.amount.to_d
    assert_equal BigDecimal("109.6"), rows.second.signed_amount
  end

  test "parses dirty export with eu amounts blank lines and preamble" do
    csv = "\uFEFF" + file_fixture("imports/mediolanum_dirty.csv").read
    import = mediolanum_import(csv)
    import.preset_for_uploaded_csv
    import.save!
    import.generate_rows_from_csv

    rows = import.rows.order(:source_row_number)
    assert_equal 3, rows.size
    assert_equal ";", import.col_sep
    assert_equal BigDecimal("1234.56"), rows.first.amount.to_d
    assert_equal BigDecimal("-1234.56"), rows.first.signed_amount
    assert_equal BigDecimal("109.6"), rows.second.signed_amount
    assert_equal "SKY", rows.third.name
  end

  test "cleans card merchant names from C/O descriptions" do
    import = mediolanum_import(file_fixture("imports/mediolanum.csv").read)
    import.generate_rows_from_csv

    breasy = import.rows.find { |row| row.notes.include?("BREASY") }
    assert_equal "APP BREASY TORINO", breasy.name

    sky = import.rows.find { |row| row.notes.include?("SKY") }
    assert_equal "SKY", sky.name
  end

  test "rejects unrecognized csv headers" do
    import = mediolanum_import(<<~CSV)
      Foo;Bar
      1;2
    CSV

    assert_raises(ActiveRecord::RecordInvalid) { import.generate_rows_from_csv }
  end

  test "discovers preamble headers that use Dare and Avere aliases" do
    csv = <<~CSV
      Report;Account
      Data contabile;Descrizione movimento;Dare;Avere
      31/07/2026;BONIFICO TEST;;400,00
    CSV

    import = mediolanum_import(csv)
    import.generate_rows_from_csv

    assert_equal 1, import.rows.count
    assert_equal BigDecimal("400.0"), import.rows.first.amount.to_d
  end

  test "keeps malformed amount rows for clean validation" do
    csv = <<~CSV
      Operazione;Descrizione;Uscite;Entrate
      31/07/2026;BAD AMOUNT;not-a-number;
      31/07/2026;GOOD;;10,00
    CSV

    import = mediolanum_import(csv)
    import.generate_rows_from_csv

    rows = import.rows.order(:source_row_number)
    assert_equal 2, rows.size
    assert_not rows.first.valid?
    assert rows.second.valid?
  end

  test "keeps malformed debit when the credit cell is numeric zero" do
    csv = <<~CSV
      Operazione;Descrizione;Uscite;Entrate
      31/07/2026;BAD DEBIT;not-a-number;0
      31/07/2026;GOOD;;10,00
    CSV

    import = mediolanum_import(csv)
    import.generate_rows_from_csv

    rows = import.rows.order(:source_row_number)
    assert_equal 2, rows.size
    assert_equal "not-a-number", rows.first.amount
    assert_not rows.first.valid?
    assert rows.second.valid?
  end

  test "publish uses mapped account currency instead of family default" do
    account = accounts(:depository)
    account.update!(currency: "EUR")
    assert_equal "USD", @family.currency

    import = @family.imports.create!(
      type: "MediolanumImport",
      account: account,
      raw_file_str: file_fixture("imports/mediolanum.csv").read
    )
    import.generate_rows_from_csv
    row = import.rows.first

    assert_equal "USD", row.currency
    assert_equal "EUR", import.send(:effective_row_currency, row, account)
  end

  private
    def mediolanum_import(csv)
      @family.imports.create!(type: "MediolanumImport", raw_file_str: csv)
    end
end
