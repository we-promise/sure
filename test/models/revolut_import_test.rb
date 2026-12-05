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

  private
    def revolut_import(csv)
      @family.imports.create!(type: "RevolutImport", raw_file_str: csv)
    end
end
