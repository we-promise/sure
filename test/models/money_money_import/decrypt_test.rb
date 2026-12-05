require "test_helper"

# Exercises the real sqlcipher path against a real encrypted MoneyMoney
# database. It is skipped unless both settings point at one, because the
# database and its passphrase must never be committed:
#
#   MONEY_MONEY_TEST_DB=/path/to/MoneyMoney.sqlite \
#   MONEY_MONEY_TEST_PASSWORD_FILE=/path/to/passphrase \
#   bin/rails test test/models/money_money_import/decrypt_test.rb
#
# sqlcipher must be installed (Dockerfile installs it; `nix shell nixpkgs#sqlcipher`
# locally). This is the test the stubbed SourceTest cannot replace: the "ok"
# preamble bug only appears against the real binary.
#
# The decryption checks pass on any encrypted MoneyMoney database; the end-to-end
# test additionally needs a database with bookings, at least one category that has
# both a rule and budget userdata, a rule that converts, and enough categories
# (40+) to exercise the conversion counters. The everyday database from
# MoneyMoney's own folder has all of that; a hand-made minimal export may not.
class MoneyMoneyImport::DecryptTest < ActiveSupport::TestCase
  def database_path = ENV["MONEY_MONEY_TEST_DB"]
  def password_file = ENV["MONEY_MONEY_TEST_PASSWORD_FILE"]

  setup do
    skip "set MONEY_MONEY_TEST_DB and MONEY_MONEY_TEST_PASSWORD_FILE" if database_path.blank? || password_file.blank?
    # `command -v` is a shell builtin, so it cannot go through backticks.
    skip "sqlcipher is not installed" if sqlcipher_executable.nil?
    skip "database file is missing" unless File.exist?(database_path)
    skip "passphrase file is missing" unless File.exist?(password_file)
  end

  def sqlcipher_executable
    ENV.fetch("PATH", "").split(File::PATH_SEPARATOR).map { |dir| File.join(dir, "sqlcipher") }
       .find { |candidate| File.executable?(candidate) }
  end

  def source(password: File.binread(password_file).strip)
    MoneyMoneyImport::Source.new(path: database_path, password: password)
  end

  test "reads a count from the real encrypted database" do
    rows = source.rows("SELECT count(*) AS n FROM transactions")

    assert_equal 1, rows.size
    assert_operator rows.first["n"].to_i, :>, 0
  end

  test "returns rows keyed by the selected column names" do
    rows = source.rows("SELECT rowid, name FROM accounts ORDER BY rowid LIMIT 2")

    assert_equal %w[rowid name], rows.first.keys
  end

  test "reads the blobs the importer converts, as hex" do
    rows = source.rows(
      "SELECT rules, hex(userdata) AS userdata_hex FROM categories " \
      "WHERE length(rules) > 0 AND userdata IS NOT NULL LIMIT 1"
    )

    assert_not_empty rows
    assert_kind_of String, rows.first["rules"]
    # Selecting the raw blob instead breaks the CSV stream with invalid UTF-8.
    assert_match(/\A[0-9a-fA-F]*\z/, rows.first["userdata_hex"].to_s)
  end


  # `SELECT 1` never touches an encrypted page, so it could succeed with the wrong
  # key and fail for a reason that has nothing to do with the passphrase. Reading
  # a real table proves the key was used.
  test "a wrong passphrase is a WrongPassword, not a CSV crash" do
    assert_operator source.rows("SELECT count(*) AS n FROM transactions").first["n"].to_i, :>, 0,
      "the right passphrase reads encrypted pages"

    assert_raises(MoneyMoneyImport::Source::WrongPassword) do
      source(password: "definitely-not-the-passphrase").rows("SELECT count(*) AS n FROM transactions")
    end
  end

  # The audit's decisive check: the real encrypted database, the real converter,
  # the real Family::DataImporter. Stub fixtures missed three defects that only
  # ordinary MoneyMoney data exposes (a blank category name, nested compound
  # rules, wildcard-only rules).
  test "the real database converts and imports end to end" do
    family = families(:empty)
    import = family.imports.create!(type: "MoneyMoneyImport")

    import.attach_database!(io: File.open(database_path, "rb"),
                            password: File.binread(password_file).strip)
    # `attach_database!` converts the file and prepares the mapping rows; it does
    # not make the person's decision, so a conversion is not yet publishable.
    assert import.inspected?, "the upload should have been converted"
    assert_operator import.account_mappings.count, :>, 0, "one row per MoneyMoney account"

    # The decisions the account step asks for: link where the upload found the
    # account, create where it did not. Only then may the import run.
    choices = import.account_mappings.each_with_object({}) do |mapping, hash|
      hash[mapping.id] = if mapping.target.present?
        { disposition: "link", target_id: mapping.target.id.to_s }
      else
        { disposition: "new", target_id: "" }
      end
    end
    import.apply_account_choices!(
      choices, target_accounts: import.family.accounts, require_disposition: true
    )
    assert import.publishable?, "the upload should be converted and decided"

    # The conversion's counters must survive the job boundary, not live only in
    # memory: they are how the user sees what a MoneyMoney rule could not say.
    source = import.summary["source"]
    assert source.present?, "the conversion counters must be persisted"
    assert_operator source["rules"], :>, 0
    assert source.key?("rules_flattened")
    assert source.key?("rules_dropped")

    import.import!

    assert_operator family.accounts.count, :>, 0, "accounts"
    assert_operator family.categories.count, :>, 0, "categories"
    assert_operator family.entries.count, :>, 0, "transactions"

    # Every rule Sure now holds must be valid: nested compounds and valueless
    # conditions would fail here.
    invalid_rules = family.rules.reject(&:valid?)
    assert_empty invalid_rules, "invalid rules: #{invalid_rules.map { |r| [ r.name, r.errors.full_messages ] }}"

    # A blank MoneyMoney category must have landed with a usable name, because
    # hundreds of bookings reference it.
    assert family.categories.where(name: [ nil, "" ]).none?, "a category imported without a name"
    assert_operator family.categories.count, :>=, 40
  end
end
