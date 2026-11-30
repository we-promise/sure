require "test_helper"

class MoneyMoneyImportTest < ActiveSupport::TestCase
  PASS = "correct horse battery staple"

  setup do
    @family = families(:empty)
    @import = @family.imports.create!(type: "MoneyMoneyImport")
  end

  test "is registered as an import type" do
    assert_includes Import::TYPES, "MoneyMoneyImport"
  end

  # It writes categories, rules and budgets, so a guest must not run it.
  test "is a family configuration import" do
    assert_includes Import::FAMILY_CONFIG_TYPES, "MoneyMoneyImport"
  end

  test "the passphrase is not a column" do
    assert_not @import.has_attribute?(:password)
    assert_not_includes @import.attributes.keys, "password"
  end

  test "the passphrase is never persisted" do
    @import.password = PASS
    @import.save!

    reloaded = Import.find(@import.id)

    assert_not reloaded.has_attribute?(:password)
    assert_not_includes reloaded.attributes.values.map(&:to_s), PASS
  end

  test "the passphrase is not in the record's inspect output" do
    @import.password = PASS

    assert_not_includes @import.inspect, PASS
  end

  test "an import that has not been read yet is not publishable" do
    assert_not @import.publishable?
    assert @import.conversion_missing?
  end

  test "an import with converted records is publishable" do
    @import.update!(raw_file_str: { type: "Category", data: { id: "mm-category-1", name: "Essen" } }.to_json)

    assert @import.publishable?
    assert @import.uploaded?
    assert @import.inspected?
  end

  test "the dry run counts each record type" do
    records = [
      { type: "Category", data: { id: "mm-category-1", name: "Essen" } },
      { type: "Transaction", data: { id: "mm-transaction-1" } },
      { type: "Transaction", data: { id: "mm-transaction-2" } }
    ]
    @import.update!(raw_file_str: records.map(&:to_json).join("\n"))

    counts = @import.dry_run

    assert_equal 1, counts[:categories]
    assert_equal 2, counts[:transactions]
    assert_equal 0, counts[:rules]
  end

  test "a conversion without a passphrase fails before touching the file" do
    assert_raises(MoneyMoneyImport::ConversionError) do
      @import.attach_database!(io: StringIO.new("not a database"), password: "")
    end
  end

  test "a wrong passphrase raises a conversion error, not a driver error" do
    source = stub
    source.stubs(:rows).raises(MoneyMoneyImport::Source::WrongPassword, "nope")
    MoneyMoneyImport::Source.stubs(:new).returns(source)

    error = assert_raises(MoneyMoneyImport::ConversionError) do
      @import.attach_database!(io: StringIO.new("x"), password: PASS)
    end
    assert_not_includes error.message, PASS
  end
end
