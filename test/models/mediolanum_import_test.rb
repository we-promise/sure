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

  private
    def mediolanum_import(csv)
      @family.imports.create!(type: "MediolanumImport", raw_file_str: csv)
    end
end
