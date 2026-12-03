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

  # Publishing past the account step imported all 19 accounts once, including one
  # the person had switched off.
  test "an import cannot be published until every account has a decision" do
    @import.update!(raw_file_str: account_record("mm-account-1", "Savings").to_json)
    @import.prepare_account_mappings!

    assert_not @import.publishable?, "a prepared mapping is not a decision"

    mapping = @import.account_mappings.sole
    @import.apply_account_choices!(
      { mapping.id => { disposition: "new", target_id: "" } },
      target_accounts: @family.accounts, require_disposition: true
    )

    assert @import.publishable?
  end

  test "an account the person left out is a decision too" do
    @import.update!(raw_file_str: account_record("mm-account-1", "Savings").to_json)
    @import.prepare_account_mappings!
    mapping = @import.account_mappings.sole

    @import.apply_account_choices!(
      { mapping.id => { include: "0" } },
      target_accounts: @family.accounts, require_disposition: true
    )

    assert @import.publishable?
    assert_equal [ "mm-account-1" ], @import.excluded_account_source_ids
  end

  # The import hands the family's provider account numbers to the converter, so
  # an account that exists at the bank but was never added to Sure still marks
  # its bookings as transfers. Accounts the person excludes from the import are
  # in the set on purpose: their bookings are not imported, but a move to one is
  # still a move of the family's own money.
  test "the conversion is told the family's provider account numbers" do
    @family.bunq_items.create!(
      name: "bunq", api_key: "key", installation_id: "1", installation_token: "t",
      device_server_id: "2", session_token: "s", bunq_user_id: "3",
      private_key: OpenSSL::PKey::RSA.new(2048).to_pem
    ).bunq_accounts.create!(
      bunq_account_id: "9", name: "SEK", currency: "SEK",
      account_number: "GB62TCCL04140473598399", account_status: "CANCELLED",
      account_type: "checking", provider: "bunq"
    )

    assert_includes @import.send(:provider_account_numbers), "GB62TCCL04140473598399"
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

  private

    def account_record(id, name)
      {
        type: "Account",
        data: {
          id: id, name: name, currency: "EUR", balance: "0.0", cash_balance: "0.0",
          accountable_type: "Depository", accountable: {}, iban: nil,
          account_number: nil, bic: nil, institution_name: nil, notes: nil, status: "active"
        }
      }
    end
end
