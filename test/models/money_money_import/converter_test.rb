require "test_helper"

# A source stand-in that answers the converter's queries from fixture rows, so
# the converter can be tested without a MoneyMoney database or sqlcipher.
class MoneyMoneyImport::ConverterTest < ActiveSupport::TestCase
  class FakeSource
    attr_reader :recurring_calls

    def initialize(rows)
      @rows = rows
      @recurring_calls = 0
    end

    def rows(sql)
      case sql
      when /FROM accounts/ then @rows[:accounts]
      when /FROM category_groups/ then @rows[:groups]
      when /group_name/ then @rows[:rules]
      when /c\.userdata IS NOT NULL/ then @rows[:budgets]
      when /FROM payments/ then @recurring_calls += 1; @rows[:payments]
      when /splitted = 2/ then @rows[:split_children]
      when /splitted <> 2/ then @rows[:transactions]
      when /c\.color/ then @rows[:categories]
      else raise "unexpected query: #{sql[0, 60]}"
      end
    end
  end

  def self.fixture_rows
    {
      accounts: [
        { "rowid" => 1, "name" => "Checking", "currency" => "EUR", "type" => 1,
          "portfolio" => 0, "iban" => "DE111", "bic" => "BANKDEFF", "account" => "111",
          "owner" => "Ada", "bank_name" => "Bank", "opening_balance" => "-50.25",
          "initial_balance" => "0.0" },
        { "rowid" => 2, "name" => "Depot", "currency" => "EUR", "type" => 7,
          "portfolio" => 1, "iban" => nil, "bic" => nil, "account" => nil,
          "owner" => nil, "bank_name" => nil, "opening_balance" => nil,
          "initial_balance" => "1000.0" }
      ],
      groups: [ { "rowid" => 1, "name" => "Living", "color" => "#123456" } ],
      categories: [
        { "rowid" => 1, "name" => "Groceries", "color" => "#1e7199", "type" => 1,
          "group_key" => 1, "rules" => "", "userdata" => nil },
        { "rowid" => 2, "name" => "Rent", "color" => "#997b1e", "type" => 1,
          "group_key" => 1, "rules" => '"IKEA"', "userdata" => nil },
        # A real database has a category with no name at all, referenced by
        # hundreds of bookings.
        { "rowid" => 3, "name" => "", "color" => nil, "type" => 1,
          "group_key" => 0, "rules" => "", "userdata" => nil }
      ],
      transactions: [
        { "rowid" => 10, "local_account_key" => 1, "amount" => -12.5, "currency" => "EUR",
          "timestamp" => 1_700_000_000, "name" => "Shop", "purpose" => "Weekly shop",
          "comment" => nil, "category_key" => 1, "splitted" => 0, "split_key" => 99 },
        { "rowid" => 11, "local_account_key" => 1, "amount" => -30.0, "currency" => "EUR",
          "timestamp" => 1_700_100_000, "name" => "Split host", "purpose" => "Mixed",
          "comment" => "note", "category_key" => 1, "splitted" => 1, "split_key" => 42 }
      ],
      split_children: [
        { "rowid" => 12, "local_account_key" => 1, "amount" => -20.0, "currency" => "EUR",
          "timestamp" => 1_700_100_000, "name" => "Part A", "purpose" => nil,
          "comment" => nil, "category_key" => 1, "splitted" => 2, "split_key" => 42 },
        { "rowid" => 13, "local_account_key" => 1, "amount" => -10.0, "currency" => "EUR",
          "timestamp" => 1_700_100_000, "name" => "Part B", "purpose" => nil,
          "comment" => nil, "category_key" => 2, "splitted" => 2, "split_key" => 42 }
      ],
      rules: [
        { "rowid" => 2, "name" => "Rent", "rules" => '"IKEA"', "sort" => 1, "group_name" => "Living" },
        { "rowid" => 3, "name" => "Groceries", "rules" => 'local_account:"DE*" AND name:"REWE"',
          "sort" => 2, "group_name" => "Living" },
        # Nested compound: Sure forbids it, so the converter must flatten it.
        { "rowid" => 4, "name" => "Nested",
          "rules" => 'name:"A" AND (name:"B" OR name:"C")', "sort" => 3, "group_name" => "Living" },
        # Wildcard-only: matches everything and has no value Sure can accept.
        { "rowid" => 5, "name" => "Everything", "rules" => '"*"', "sort" => 4, "group_name" => "Living" }
      ],
      budgets: [
        # userdata travels as hex, because CSV cannot carry the raw bytes.
        { "rowid" => 1, "name" => "Groceries", "userdata_hex" => "363a6275646765742c383a3430302e303030302c31343a627564676574496e74657276616c2c313a302c" },
        { "rowid" => 2, "name" => "Rent", "userdata_hex" => "363a6275646765742c383a302e3030303030302c" }
      ],
      payments: [ { "rowid" => 5 }, { "rowid" => 6 } ]
    }
  end

  setup do
    @family = families(:empty)
    @source = FakeSource.new(self.class.fixture_rows)
    @converter = MoneyMoneyImport::Converter.new(@source, family: @family)
    @records = @converter.records
    @by_type = @records.group_by { |record| record["type"] }
  end

  # A converter whose bookings are exactly the rows given, so a naming case can
  # be stated without editing the shared fixture.
  def transaction_row(attributes)
    converter_for(
      transactions: [ booking(90, 0).merge(attributes) ]
    ).find { |record| record["data"]["id"] == "mm-transaction-90" }["data"]
  end

  def split_child_line(attributes)
    converter_for(
      transactions: [ booking(90, 1).merge("name" => "Host", "purpose" => nil, "split_key" => 7) ],
      split_children: [ booking(91, 2).merge("split_key" => 7).merge(attributes) ]
    ).find { |record| record["data"]["id"] == "mm-transaction-90" }
      .dig("data", "split_lines").first
  end

  def booking(rowid, splitted)
    { "rowid" => rowid, "local_account_key" => 1, "amount" => -1.0, "currency" => "EUR",
      "timestamp" => 1_700_000_000, "name" => "Shop", "purpose" => nil,
      "comment" => nil, "category_key" => 1, "splitted" => splitted, "split_key" => nil,
      "counterpart_account" => nil }
  end

  def converter_for(transactions:, split_children: [], accounts: nil)
    rows = self.class.fixture_rows.deep_dup
    rows[:transactions] = transactions
    rows[:split_children] = split_children
    rows[:accounts] = accounts if accounts

    MoneyMoneyImport::Converter.new(FakeSource.new(rows), family: @family).records
  end

  # The date the one booking with this timestamp books on for a family in the
  # given zone. local_date only reads the zone off the family, so this needs no
  # saved record.
  def booked_on(timestamp, timezone)
    rows = self.class.fixture_rows.deep_dup
    rows[:transactions] = [ booking(90, 0).merge("timestamp" => timestamp) ]
    rows[:split_children] = []

    records = MoneyMoneyImport::Converter.new(
      FakeSource.new(rows), family: Family.new(timezone: timezone)
    ).records

    records.find { |record| record["type"] == "Transaction" }["data"]["date"]
  end

  test "emits every supported record type" do
    assert_equal 2, @by_type["Account"].size
    assert_equal 4, @by_type["Category"].size, "1 group + 3 categories"
    assert_equal 4, @by_type["Merchant"].size, "one per distinct payee"
    assert_equal 2, @by_type["Transaction"].size
    assert_equal 3, @by_type["Rule"].size, "the wildcard-only rule cannot be expressed"
    assert_equal 1, @by_type["Budget"].size
    assert_equal 1, @by_type["BudgetCategory"].size, "only the non-zero budget"
  end

  # A MoneyMoney timestamp is an absolute instant, so the day it books on is the
  # family's calendar day -- the same one a provider sync books the bank's row
  # on. Reading it as a UTC date put every late-evening booking a day early for
  # a family east of UTC, which is why the matching bank row was never found.
  test "a booking books on the family's local date, not the UTC one" do
    # 2023-11-14 23:53:20 UTC is 2023-11-15 00:53 in Berlin.
    assert_equal "2023-11-15", booked_on(1_700_006_000, "Europe/Berlin")
    # 2023-11-15 02:00 UTC is still 2023-11-14 21:00 in New York.
    assert_equal "2023-11-14", booked_on(1_700_013_600, "America/New_York")
  end

  # The latest balance would be counted twice: Sure turns this value into an
  # opening anchor and then adds the imported entries on top.
  test "the account balance is the one before the first booking" do
    checking = @by_type["Account"].find { |r| r["data"]["name"] == "Checking" }

    assert_equal "-50.25", checking["data"]["balance"]
  end

  test "falls back to MoneyMoney's opening value without balance history" do
    depot = @by_type["Account"].find { |r| r["data"]["name"] == "Depot" }

    assert_equal "1000.0", depot["data"]["balance"]
    assert_equal "Investment", depot["data"]["accountable_type"]
  end

  # The IBAN is the only identity a MoneyMoney account shares with a
  # bank-synced one: the names differ (`Savings` vs `Sparkonto`), so matching on
  # the name is what created duplicate accounts. `accounts` has no column for
  # it, so it travels in the record instead of only in the free-text notes.
  test "an account record carries the iban, account number and bic" do
    checking = @by_type["Account"].find { |r| r["data"]["name"] == "Checking" }

    assert_equal "DE111", checking["data"]["iban"]
    assert_equal "111", checking["data"]["account_number"]
    assert_equal "BANKDEFF", checking["data"]["bic"]
    assert_equal "IBAN DE111 · BIC BANKDEFF · Konto 111 · Inhaber Ada",
      checking["data"]["notes"]
  end

  test "an account without an iban carries the keys without a value" do
    depot = @by_type["Account"].find { |r| r["data"]["name"] == "Depot" }

    assert_nil depot["data"]["iban"]
    assert_nil depot["data"]["account_number"]
    assert_nil depot["data"]["bic"]
    assert_nil depot["data"]["notes"]
  end

  # The records cross the job boundary as ndjson; a symbolised key or a lost
  # value would make the IBAN unreadable when the wizard suggests a target.
  test "the iban survives the ndjson round trip as a string key" do
    checking = @by_type["Account"].find { |r| r["data"]["name"] == "Checking" }
    round_tripped = JSON.parse(JSON.generate(checking))

    assert_equal "DE111", round_tripped.dig("data", "iban")
    assert_equal "111", round_tripped.dig("data", "account_number")
    assert(round_tripped["data"].keys.none? { |key| key.is_a?(Symbol) })
  end

  test "a group becomes the parent category and keeps its colour" do
    living = @by_type["Category"].find { |r| r["data"]["name"] == "Living" }
    groceries = @by_type["Category"].find { |r| r["data"]["name"] == "Groceries" }

    assert_equal "mm-group-1", groceries["data"]["parent_id"]
    assert_equal "#123456", living["data"]["color"]
  end

  # The name is the payee and the purpose joined, the way a synced payment is
  # named: the purpose alone is bookkeeping, the payee alone collapses every
  # invoice of one issuer into one row title.
  test "the payee and the purpose make one name" do
    shop = @by_type["Transaction"].find { |r| r["data"]["id"] == "mm-transaction-10" }

    assert_equal "Shop - Weekly shop", shop["data"]["name"]
    assert_nil shop["data"]["notes"], "the purpose is in the name, not twice"
    assert_equal "mm-category-1", shop["data"]["category_id"]
    assert_equal "mm-account-1", shop["data"]["account_id"]
  end

  test "a missing half uses the one that is there" do
    assert_equal "Nur Haendler", transaction_row("name" => "Nur Haendler", "purpose" => "")["name"]
    assert_equal "Rechnung 42", transaction_row("name" => "", "purpose" => "Rechnung 42")["name"]
    assert_equal "Rechnung 42", transaction_row("name" => nil, "purpose" => "Rechnung 42")["name"]
  end

  test "a booking with neither half still gets the unnamed fallback" do
    assert_equal "(ohne Namen)", transaction_row("name" => "", "purpose" => nil)["name"]
  end

  test "equal halves are named once" do
    row = transaction_row("name" => "Hetzner", "purpose" => "HETZNER")

    assert_equal "Hetzner", row["name"], "the payee's casing wins over the bank's caps"
    assert_nil row["notes"]
  end

  # The cut part is exactly the invoice number a person looks for, so it moves
  # into the notes whole instead of disappearing with the truncated name.
  test "a purpose that does not fit is cut and kept in the notes" do
    purpose = "Kundennummer: #{'9' * 300}"
    row = transaction_row("name" => "Hetzner Online GmbH", "purpose" => purpose)

    assert_equal 255, row["name"].length
    assert row["name"].start_with?("Hetzner Online GmbH - Kundennummer: 9")
    assert row["name"].end_with?("…")
    assert_equal purpose, row["notes"]
  end

  test "the notes keep the reference fields beside the cut purpose" do
    purpose = "Kundennummer: #{'9' * 300}"
    row = transaction_row(
      "name" => "Hetzner Online GmbH", "purpose" => purpose,
      "comment" => "paid late", "eref" => "E1", "mref" => "M1"
    )

    assert_equal [ purpose, "Kommentar: paid late", "Referenz: E1", "Mandat: M1" ],
      row["notes"].split("\n")
  end

  test "a short purpose is not repeated in the notes" do
    row = transaction_row(
      "name" => "Hetzner", "purpose" => "Rechnung 42",
      "comment" => "paid late", "eref" => "E1", "mref" => "M1"
    )

    assert_equal "Hetzner - Rechnung 42", row["name"]
    assert_equal "Kommentar: paid late\nReferenz: E1\nMandat: M1", row["notes"]
  end

  # A move between the family's own accounts is a transfer. The export names
  # the counterparty's account on the booking itself, which is the counterparty IBAN
  # guard: the payee there is us, and the entry's account column says which
  # side it is.
  #
  # Which disposition the wizard ends up choosing for that account is irrelevant
  # here: conversion runs over the whole export before any account is linked or
  # ignored, so an account the person leaves out still identifies its bookings
  # as transfers.
  test "a counterparty account of our own drops the payee" do
    row = transaction_row(
      "name" => "B.O. Lorenzen", "purpose" => "Transfer to Depot",
      "counterpart_account" => "DE111"
    )

    assert_equal "Transfer to Depot", row["name"]
    assert_nil row["merchant_id"], "a transfer is not a purchase"
  end

  test "both legs of an internal transfer are recognised" do
    accounts = self.class.fixture_rows[:accounts].map(&:dup)
    accounts[1] = accounts[1].merge("iban" => "DE222", "account" => "222")

    records = converter_for(
      accounts: accounts,
      transactions: [
        booking(90, 0).merge("name" => "Benjamin", "purpose" => "-> Depot", "counterpart_account" => "DE222"),
        booking(91, 0).merge("name" => "Benjamin", "purpose" => "-> Checking", "counterpart_account" => "DE111")
      ]
    )

    names = records.select { |record| record["type"] == "Transaction" }.map { |record| record["data"]["name"] }
    assert_equal [ "-> Depot", "-> Checking" ], names
    assert_nil records.find { |record| record["type"] == "Merchant" }
  end

  # Dropping the own payee leaves nothing to name the row when the booking has
  # no purpose either, so the payee is the only label there is.
  test "an own-account booking without a purpose keeps its payee" do
    row = transaction_row(
      "name" => "B.O. Lorenzen", "purpose" => nil,
      "counterpart_account" => "DE111"
    )

    assert_equal "B.O. Lorenzen", row["name"]
    assert_nil row["merchant_id"], "a transfer is not a purchase"
  end

  # Not every booking carries a counterparty number (MoneyMoney puts an email
  # there for a wallet), so the own account names remain the fallback.
  test "an own-account payee without a counterparty still does not name the entry" do
    row = transaction_row("name" => "CHECKING", "purpose" => "Transfer to Depot")

    assert_equal "Transfer to Depot", row["name"]
    assert_nil row["merchant_id"], "a transfer is not a purchase"
  end

  test "a counterparty wallet handle is not an own account" do
    row = transaction_row(
      "name" => "PayPal Europe", "purpose" => "Einkauf",
      "counterpart_account" => "paypal@example.com"
    )

    assert_equal "PayPal Europe - Einkauf", row["name"]
    assert_equal "mm-merchant-paypal europe", row["merchant_id"]
  end

  # A number the bank did give decides the case on its own. A payee that happens
  # to match one of our account names must not turn a foreign payment into a
  # transfer — that is the whole point of deciding from account data.
  test "a foreign counterparty keeps the payee even when it names an own account" do
    row = transaction_row(
      "name" => "CHECKING", "purpose" => "Weekly shop",
      "counterpart_account" => "DE99900000000000000000"
    )

    assert_equal "CHECKING - Weekly shop", row["name"]
    assert_equal "mm-merchant-checking", row["merchant_id"], "a purchase keeps its merchant"
  end

  test "a split line is named and categorized like its parent" do
    line = split_child_line("name" => "Hetzner", "purpose" => "Rechnung 42")
    parent = @by_type["Transaction"].find { |r| r["data"]["id"] == "mm-transaction-11" }
    fixture_line = parent["data"]["split_lines"].find { |r| r["id"] == "mm-transaction-13" }

    assert_equal "Hetzner - Rechnung 42", line["name"]
    assert_equal "mm-category-1", line["category_id"]
    refute fixture_line["name"].include?(" - "), "Part B has no purpose to join"
  end

  test "a split line joins a payee without a merchant of its own" do
    parent = @by_type["Transaction"].find { |r| r["data"]["id"] == "mm-transaction-11" }
    line = parent["data"]["split_lines"].first

    assert_equal "mm-merchant-part a", line["merchant_id"]
  end

  test "a split parent carries its children" do
    parent = @by_type["Transaction"].find { |r| r["data"]["name"] == "Split host - Mixed" }

    assert_equal 2, parent["data"]["split_lines"].size
    assert_equal %w[mm-transaction-12 mm-transaction-13],
      parent["data"]["split_lines"].map { |line| line["id"] }
    assert_not parent["data"].key?("split_key")
  end

  # One merchant per distinct payee, the way a provider sync gives each payee
  # one. Case does not make a second merchant, and neither own-account payees
  # nor blank payees make any.
  test "a merchant per distinct payee, deduplicated by case" do
    rows = @by_type["Merchant"].to_h { |r| [ r["data"]["id"], r["data"]["name"] ] }

    assert_equal "Shop", rows["mm-merchant-shop"]
    assert_equal "Part A", rows["mm-merchant-part a"]
    assert_equal 4, rows.size
  end

  test "a booking points at its merchant" do
    shop = @by_type["Transaction"].find { |r| r["data"]["id"] == "mm-transaction-10" }

    assert_equal "mm-merchant-shop", shop["data"]["merchant_id"]
  end

  test "a blank payee makes no merchant" do
    rows = self.class.fixture_rows.deep_dup
    rows[:transactions] = [
      { "rowid" => 90, "local_account_key" => 1, "amount" => -1.0, "currency" => "EUR",
        "timestamp" => 1_700_000_000, "name" => "", "purpose" => "Rechnung 42",
        "comment" => nil, "category_key" => 1, "splitted" => 0, "split_key" => nil }
    ]
    rows[:split_children] = []

    records = MoneyMoneyImport::Converter.new(FakeSource.new(rows), family: @family).records

    assert_nil records.find { |r| r["type"] == "Transaction" }["data"]["merchant_id"]
    assert_nil records.find { |r| r["type"] == "Merchant" }
  end

  # MoneyMoney matches words, so a bare literal becomes one word-boundary regex
  # on the payee — not the old "exact name OR exact notes" pair, and never
  # transaction_details (that searches transactions.extra, which is not written).
  test "a bare literal is one word-boundary condition on the payee" do
    rule = @by_type["Rule"].find { |r| r["data"]["name"].include?("Rent") }
    condition = rule["data"]["conditions"].first

    assert_equal "transaction_name", condition["condition_type"]
    assert_equal "matches_regex", condition["operator"]
    assert_equal "(^|[[:space:]])IKEA($|[[:space:]])", condition["value"]
    assert_equal [ "transaction_name" ], rule["data"]["conditions"].map { |c| c["condition_type"] }
  end

  # transaction_account is a select filter holding a Sure account id; a prefix
  # operator would raise when the rule ran, so the operand is dropped.
  test "an account-pattern operand is dropped and counted" do
    rule = @by_type["Rule"].find { |r| r["data"]["name"].include?("Groceries") }

    assert_equal "transaction_name", rule["data"]["conditions"].first["condition_type"]
    assert_equal "^REWE($|[[:space:]])", rule["data"]["conditions"].first["value"],
      "name: is the payee, which the entry name starts with"
    assert_equal 1, @converter.summary["rules_skipped_fields"]
  end

  test "the rule action assigns the MoneyMoney category by name" do
    rule = @by_type["Rule"].first["data"]

    assert_equal "set_transaction_category", rule["actions"].first["action_type"]
    assert_equal rule["name"].delete_prefix("MoneyMoney: "), rule["actions"].first["value"]
  end

  test "budgets are amounts with a monthly interval" do
    line = @by_type["BudgetCategory"].first["data"]

    assert_equal "400.00", line["budgeted_spending"]
    assert_equal "mm-category-1", line["category_id"]
    assert_equal false, line["rollover_enabled"]
  end

  test "planned payments are counted as skipped, not silently ignored" do
    assert_equal 2, @converter.summary["recurring_skipped"]
  end

  test "source ids are namespaced so they cannot collide with other importers" do
    ids = @records.map { |record| record["data"]["id"] }

    assert(ids.all? { |id| id.to_s.start_with?("mm-") })
  end

  # A rule whose category has no name: the action used to keep the blank source
  # name, which Sure resolves to no category at all.
  test "a rule for an unnamed category assigns the category the import creates" do
    rows = MoneyMoneyImport::ConverterTest.fixture_rows.deep_dup
    rows[:rules] = [
      { "rowid" => 9, "name" => "", "rules" => '"Shop"', "sort" => 1, "group_name" => "Living" }
    ]
    records = MoneyMoneyImport::Converter.new(
      MoneyMoneyImport::ConverterTest::FakeSource.new(rows), family: @family
    ).records
    rule = records.find { |record| record["type"] == "Rule" }

    assert_equal "(ohne Kategorie)", rule["data"]["actions"].first["value"]
  end

  # A wallet is keyed by an email; "user123@example.com" is not an account number,
  # so the payee/account-name check has to decide whether it is our own account.
  test "a wallet email is not mistaken for an account number" do
    converter = @converter

    assert_not converter.send(:account_identifier?, "user123@example.com")
    assert converter.send(:account_identifier?, "DE75500105175417674467")
    assert converter.send(:account_identifier?, "111")
  end

  test "a category with no name still gets one Sure will accept" do
    unnamed = @by_type["Category"].find { |r| r["data"]["id"] == "mm-category-3" }

    assert_equal "(ohne Kategorie)", unnamed["data"]["name"]
  end

  # Sure's Rule#no_nested_compound_conditions rejects a compound inside a
  # compound, so MoneyMoney's nesting is flattened to a single level.
  test "a nested compound is flattened to one level and counted" do
    rule = @by_type["Rule"].find { |r| r["data"]["name"].include?("Nested") }
    condition = rule["data"]["conditions"].first

    assert_equal "compound", condition["condition_type"]
    assert(condition["sub_conditions"].none? { |sub| sub["condition_type"] == "compound" })
    assert_equal 1, @converter.summary["rules_flattened"]
  end

  test "a wildcard-only rule is dropped and counted, since Sure needs a value" do
    assert_nil @by_type["Rule"].find { |r| r["data"]["name"].include?("Everything") }
    assert_equal 1, @converter.summary["rules_dropped"]
  end

  # A condition Sure cannot express exactly must not run broadened: the rule is
  # imported inactive and counted instead of categorising bookings the source
  # never meant.
  test "a rule whose condition lost a required operand is imported inactive" do
    groceries = @by_type["Rule"].find { |r| r["data"]["name"].include?("Groceries") }
    nested = @by_type["Rule"].find { |r| r["data"]["name"].include?("Nested") }

    refute groceries["data"]["active"],
      "local_account was dropped, so the rule would match a REWE payee on every account"
    refute nested["data"]["active"], "A AND (B OR C) is not A AND B AND C"
    assert_equal 2, @converter.summary["rules_inactive"]
  end

  test "the summary counts the rules actually emitted" do
    assert_equal @by_type["Rule"].size, @converter.summary["rules"]
  end
end

# Proves the converted records actually become Sure rows through
# Family::DataImporter, which the record-generation harness could not show.
class MoneyMoneyImport::PersistenceTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @import = @family.imports.create!(type: "MoneyMoneyImport")
    source = MoneyMoneyImport::ConverterTest::FakeSource.new(
      MoneyMoneyImport::ConverterTest.fixture_rows
    )
    records = MoneyMoneyImport::Converter.new(source, family: @family).records
    @import.update!(raw_file_str: records.map(&:to_json).join("\n"))
  end

  test "imports accounts with their accountable type" do
    @import.import!

    accounts = @family.accounts.reload.order(:name)
    assert_equal %w[Checking Depot], accounts.map(&:name)
    assert_equal %w[Depository Investment], accounts.map(&:accountable_type)
    assert_equal [ @import.id ], accounts.map(&:import_id).uniq
  end

  test "the opening balance is the starting point, not the total" do
    @import.import!

    checking = @family.accounts.find_by!(name: "Checking")
    opening = checking.entries.valuations.find_by!(entryable: Valuation.opening_anchor).amount.to_d
    # excluding_split_parents is Sure's own scope for "count this money once":
    # the split parent holds the charge and its children are the parts.
    bookings = checking.entries.excluding_split_parents
                      .where(entryable_type: "Transaction").sum(:amount).to_d

    # -50.25 is the balance before the first booking; the bookings are separate
    # entries (12.50 and 30.00 out), so nothing is counted twice. Sure signs an
    # outflow positive, which is why the sum is positive here.
    assert_equal BigDecimal("-50.25"), opening
    assert_equal BigDecimal("42.5"), bookings
  end

  test "imports categories under their group" do
    @import.import!

    living = @family.categories.find_by!(name: "Living")
    groceries = @family.categories.find_by!(name: "Groceries")

    assert_equal living.id, groceries.parent_id
    # Sure overwrites a subcategory's colour with its parent's, so the group's
    # colour is the one that survives.
    assert_equal living.color, groceries.color
  end

  test "imports transactions with category, notes and source ids" do
    @import.import!

    shop = @family.entries.find_by!(name: "Shop - Weekly shop")

    assert_equal BigDecimal("12.5"), shop.amount.to_d
    assert_equal "expense", shop.classification
    assert_nil shop.notes, "the purpose is in the name"
    assert_equal "Groceries", shop.entryable.category.name
    assert_equal "Shop", shop.entryable.merchant.name
    assert_equal @import.id, shop.import_id
    # Family::DataImporter only assigns external_id when an ImportSession is
    # present, so this path leaves it nil; the source id is carried in the
    # converted record instead.
    assert_nil shop.external_id
    # The MoneyMoney rowid travels in extra, so a later import can recognise
    # this booking without claiming it from provider sync.
    assert_equal "10", shop.entryable.extra.dig("moneymoney", "transaction_id")
    assert shop.import_locked
  end

  test "imports the split as a parent with children" do
    @import.import!

    parent = @family.entries.find_by!(name: "Split host - Mixed")
    children = parent.child_entries.order(:name)

    assert_equal %w[Part\ A Part\ B], children.map(&:name)
    assert_equal BigDecimal("30"), parent.amount.to_d
    assert_equal [ BigDecimal("20"), BigDecimal("10") ], children.map { |c| c.amount.to_d }
  end

  test "gives each payee one family merchant" do
    @import.import!

    names = @family.merchants.order(:name).pluck(:name)
    assert_equal [ "Part A", "Part B", "Shop", "Split host" ], names
    assert_equal "Shop", @family.entries.find_by!(name: "Shop - Weekly shop").entryable.merchant.name
  end

  # Rule#assign_next_position treats 0 as "unset" and appends, and several
  # MoneyMoney categories share one sort, so the exported sort is only the insert
  # order: what has to survive is the precedence between the rules, not the
  # numbers (a Sure position is global, a MoneyMoney sort is per category).
  test "rules keep the exported precedence, including duplicates and zero" do
    records = [
      rule_record("mm-rule-a", "A", 0),
      rule_record("mm-rule-b", "B", 0),
      rule_record("mm-rule-c", "C", 5)
    ]
    @import.update!(raw_file_str: records.map(&:to_json).join("\n"))

    @import.import!

    names = @family.rules.where(name: [ "MoneyMoney: A", "MoneyMoney: B", "MoneyMoney: C" ])
                     .ordered.pluck(:name)
    assert_equal [ "MoneyMoney: A", "MoneyMoney: B", "MoneyMoney: C" ], names
  end

  # A newer export can put a new rule above an already imported one. Appending it
  # left the older rule in front, and since imported rules stop after the first
  # match, the older one still won.
  test "a later upload puts an earlier rule below a new, higher-priority one" do
    first = [ rule_record("mm-rule-old", "Zuerst", 0) ]
    @import.update!(raw_file_str: first.map(&:to_json).join("\n"))
    @import.import!

    second = @family.imports.create!(type: "MoneyMoneyImport")
    records = [ rule_record("mm-rule-new", "Davor", 0), rule_record("mm-rule-old", "Zuerst", 1) ]
    second.update!(raw_file_str: records.map(&:to_json).join("\n"))
    second.import!

    names = @family.rules.where(name: [ "MoneyMoney: Davor", "MoneyMoney: Zuerst" ])
                     .ordered.pluck(:name)
    assert_equal [ "MoneyMoney: Davor", "MoneyMoney: Zuerst" ], names,
      "the export's precedence, not the order the rows happened to arrive in"
  end

  test "imports a rule with its word-boundary condition, stop flag and action" do
    @import.import!

    rule = @family.rules.find_by!(name: "MoneyMoney: Rent")
    condition = rule.conditions.first

    assert rule.active?
    assert_equal "transaction_name", condition.condition_type
    assert_equal "matches_regex", condition.operator, "MoneyMoney matches words, not substrings"
    assert_equal "(^|[[:space:]])IKEA($|[[:space:]])", condition.value
    assert rule.stop_processing, "MoneyMoney stops after the first matching rule"
    # The exported sort is MoneyMoney's precedence order, so the rules run in it
    # (Rent sort 1, Groceries 2, Nested 3 in the fixture) even though Sure assigns
    # the positions itself.
    assert_operator rule.position, :<, @family.rules.find_by!(name: "MoneyMoney: Groceries").position
    assert_equal 2, @family.rules.find_by!(name: "MoneyMoney: Groceries").position
    assert_equal 3, @family.rules.find_by!(name: "MoneyMoney: Nested").position
    assert rule.actions.any? { |action| action.action_type == "set_transaction_category" }
  end

  test "imports the current budget with its category allocation" do
    @import.import!

    budget = @family.budgets.find_by!(start_date: Date.current.beginning_of_month)
    line = budget.budget_categories.find_by!(category_id: @family.categories.find_by!(name: "Groceries").id)

    assert_equal BigDecimal("400"), line.budgeted_spending.to_d
  end

  test "reports what it imported in the summary" do
    @import.import!

    summary = @import.reload.summary.dig("records")
    assert_equal 2, summary.dig("accounts", "created")
    assert_operator summary.dig("transactions", "created"), :>=, 2
  end

  # Where each account went has to be answerable from the import record, not only
  # from the form the person saw.
  test "the summary says how the accounts were decided" do
    sparkonto = @family.accounts.create!(
      name: "Sparkonto", currency: "EUR", balance: 0,
      notes: "IBAN NL58BUNQ2070945626", accountable: Depository.new
    )
    records = [
      money_money_account("mm-account-1", "Savings", "NL58BUNQ2070945626"),
      money_money_account("mm-account-2", "Girokonto ING", "DE75500105175417674467"),
      money_money_account("mm-account-3", "Bargeld", nil)
    ]
    @import.update!(raw_file_str: records.map(&:to_json).join("\n"))
    @import.prepare_account_mappings!

    # Keyed by mapping id, which is what the controller submits and the model reads.
    choices = @import.account_mappings.each_with_object({}) do |mapping, hash|
      hash[mapping.id] =
        case mapping.account_name
        when "Savings" then { disposition: "link", target_id: sparkonto.id.to_s }
        when "Girokonto ING" then { disposition: "new", target_id: "" }
        else { include: "0" }
        end
    end
    @import.apply_account_choices!(
      choices, target_accounts: @family.accounts, require_disposition: true
    )
    @import.import!

    summary = @import.reload.summary
    assert_equal 1, summary["accounts_matched_by_iban"], "the IBAN matched one account"
    assert_equal 1, summary["accounts_created"], "one account was created on request"
    assert_equal 1, summary["accounts_skipped"], "one account was left out"
    assert_empty summary["iban_conflicts"]
  end

  # `notes` keeps the IBAN exactly as MoneyMoney printed it ("AT61 1904 …"), while
  # the lookup searched for the ungrouped form. It missed the account, so a
  # second upload could create a duplicate for an IBAN the family already had.
  test "an iban grouped in the account notes still identifies the account" do
    existing = @family.accounts.create!(
      name: "Sparkonto", currency: "EUR", balance: 0,
      notes: "IBAN AT61 1904 3002 3457 3201 · BIC BKAUATWW · Inhaber Ada",
      accountable: Depository.new
    )
    records = [ money_money_account("mm-account-1", "Savings", "AT611904300234573201") ]
    @import.update!(raw_file_str: records.map(&:to_json).join("\n"))
    @import.prepare_account_mappings!

    mapping = @import.account_mappings.find_by!(key: "mm-account-1")

    assert_equal [ existing ], mapping.iban_owners
    assert_equal existing, mapping.iban_target, "one owner is still a suggestion"
  end

  # Two accounts already carrying one IBAN are as undecidable as none for a
  # suggestion, but creating a third is a duplicate just the same: the validator
  # used the nil suggestion as permission to create.
  test "two owners of an iban still refuse a third account" do
    owners = [ "Alt", "Neu" ].map do |name|
      @family.accounts.create!(
        name: name, currency: "EUR", balance: 0,
        notes: "IBAN DE75 5001 0517 5417 6744 67", accountable: Depository.new
      )
    end
    records = [ money_money_account("mm-account-1", "Girokonto ING", "DE75500105175417674467") ]
    @import.update!(raw_file_str: records.map(&:to_json).join("\n"))
    @import.prepare_account_mappings!
    mapping = @import.account_mappings.find_by!(key: "mm-account-1")

    assert_nil mapping.iban_target, "two owners are no suggestion"
    assert_equal owners.map(&:id).sort, mapping.iban_owners.map(&:id).sort
    assert_includes owners, mapping.iban_conflict, "and still a conflict"
    assert_equal 1, @import.reload.iban_conflicts.size

    error = assert_raises(ActiveRecord::RecordInvalid) do
      @import.apply_account_choices!(
        { mapping.id => { disposition: "new", target_id: "" } },
        target_accounts: @family.accounts, require_disposition: true
      )
    end
    assert_match(/already exists/, error.message)
  end

  # Deleting a linked account destroys its mapping (`dependent: :destroy`), so the
  # source account had no decision left at all — and the publish went through,
  # after which the importer fell back to a name match.
  test "publishing refuses when a source account lost its decision" do
    sparkonto = @family.accounts.create!(
      name: "Sparkonto", currency: "EUR", balance: 0,
      notes: "IBAN NL58BUNQ2070945626", accountable: Depository.new
    )
    records = [ money_money_account("mm-account-1", "Savings", "NL58BUNQ2070945626") ]
    @import.update!(raw_file_str: records.map(&:to_json).join("\n"))
    @import.prepare_account_mappings!
    mapping = @import.account_mappings.find_by!(key: "mm-account-1")
    @import.apply_account_choices!(
      { mapping.id => { disposition: "link", target_id: sparkonto.id.to_s } },
      target_accounts: @family.accounts, require_disposition: true
    )
    assert @import.publishable?

    sparkonto.destroy!

    assert_empty @import.account_mappings.where(key: "mm-account-1")
    refute @import.reload.publishable?,
      "a source account without a mapping must be decided again before publishing"
  end

  # The MoneyMoney export carries no top-level income or spending figure, and
  # assigning those blanks cleared the plan of a budget the import matched for
  # its period.
  test "importing a budget leaves a plan it says nothing about alone" do
    budget = @family.budgets.create!(
      start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month,
      currency: @family.currency, budgeted_spending: 1_200, expected_income: 3_000
    )

    @import.import!

    budget.reload
    assert_equal BigDecimal("1200"), budget.budgeted_spending.to_d
    assert_equal BigDecimal("3000"), budget.expected_income.to_d
    assert_equal 1, @family.budgets.where(start_date: Date.current.beginning_of_month).count,
      "the period's budget is reused, not duplicated"
  end

  # The IBAN is proof of identity; a prior upload's target for the same row id is
  # only a memory. The wizard preselected the older target even when an account
  # owned the IBAN.
  test "an iban owner is preselected before an earlier target of the same row" do
    owner = @family.accounts.create!(
      name: "Sparkonto", currency: "EUR", balance: 0,
      notes: "IBAN NL58BUNQ2070945626", accountable: Depository.new
    )
    other = @family.accounts.create!(
      name: "Old destination", currency: "EUR", balance: 0, accountable: Depository.new
    )
    records = [ money_money_account("mm-account-1", "Savings", "NL58BUNQ2070945626") ]

    @import.update!(raw_file_str: records.map(&:to_json).join("\n"))
    @import.prepare_account_mappings!
    mapping = @import.account_mappings.find_by!(key: "mm-account-1")
    mapping.update!(mappable: other)

    second = @family.imports.create!(type: "MoneyMoneyImport")
    second.update!(raw_file_str: records.map(&:to_json).join("\n"))
    second.prepare_account_mappings!

    assert_equal owner, second.account_mappings.find_by!(key: "mm-account-1").mappable
  end

  # A replacement database can put another account under the same MoneyMoney row
  # id; the decision and target made for the old one must not carry over.
  test "a replacement upload that changes an account's iban drops its decision" do
    old_account = @family.accounts.create!(
      name: "Old", currency: "EUR", balance: 0,
      notes: "IBAN NL58BUNQ2070945626", accountable: Depository.new
    )
    @import.update!(raw_file_str: [ money_money_account("mm-account-1", "Savings", "NL58BUNQ2070945626") ]
      .map(&:to_json).join("\n"))
    @import.prepare_account_mappings!
    mapping = @import.account_mappings.find_by!(key: "mm-account-1")
    @import.apply_account_choices!(
      { mapping.id => { disposition: "link", target_id: old_account.id.to_s } },
      target_accounts: @family.accounts, require_disposition: true
    )
    assert @import.publishable?

    new_account = @family.accounts.create!(
      name: "New", currency: "EUR", balance: 0,
      notes: "IBAN DE75500105175417674467", accountable: Depository.new
    )
    replacement = @family.imports.create!(type: "MoneyMoneyImport")
    replacement.update!(raw_file_str: [ money_money_account("mm-account-1", "Savings", "DE75500105175417674467") ]
      .map(&:to_json).join("\n"))
    replacement.prepare_account_mappings!

    replaced = replacement.account_mappings.find_by!(key: "mm-account-1")
    assert_equal new_account, replaced.mappable, "the new IBAN owner is suggested"
    assert_nil replaced.choices["disposition"], "the old decision is not reused"
    refute replacement.publishable?, "the person has to decide again"
  end

  # Two MoneyMoney rows with one IBAN that no account owns yet would create it
  # twice, so they are a duplicate among themselves.
  test "two rows chosen as new for one iban are refused" do
    records = [
      money_money_account("mm-account-1", "Savings", "AT611904300234573201"),
      money_money_account("mm-account-2", "Sparen", "AT61 1904 3002 3457 3201")
    ]
    @import.update!(raw_file_str: records.map(&:to_json).join("\n"))
    @import.prepare_account_mappings!

    choices = @import.account_mappings.each_with_object({}) do |mapping, hash|
      hash[mapping.id] = { disposition: "new", target_id: "" }
    end

    error = assert_raises(ActiveRecord::RecordInvalid) do
      @import.apply_account_choices!(
        choices, target_accounts: @family.accounts, require_disposition: true
      )
    end
    assert_match(/already exists/, error.message)
  end

  # The save step can be right and the publish still wrong: another import may
  # have created the account for this IBAN in between.
  test "publishing rechecks the iban against accounts created since" do
    records = [ money_money_account("mm-account-1", "Girokonto ING", "DE75500105175417674467") ]
    @import.update!(raw_file_str: records.map(&:to_json).join("\n"))
    @import.prepare_account_mappings!
    mapping = @import.account_mappings.find_by!(key: "mm-account-1")
    @import.apply_account_choices!(
      { mapping.id => { disposition: "new", target_id: "" } },
      target_accounts: @family.accounts, require_disposition: true
    )
    assert @import.publishable?

    @family.accounts.create!(
      name: "Girokonto", currency: "EUR", balance: 0,
      notes: "IBAN DE75500105175417674467", accountable: Depository.new
    )

    error = assert_raises(ActiveRecord::RecordInvalid) { @import.import! }
    assert_match(/already exists/, error.message)
    assert_empty @family.accounts.where(name: "Girokonto ING"), "nothing was created"
  end

  # The account a "new" decision creates carries the IBAN in its notes, and must
  # not be reported as its own conflict.
  test "the account an import created is not listed as its own iban conflict" do
    record = money_money_account("mm-account-1", "Girokonto", "DE75500105175417674467")
    record["data"]["notes"] = "IBAN DE75 5001 0517 5417 6744 67"
    @import.update!(raw_file_str: [ record ].map(&:to_json).join("\n"))
    @import.prepare_account_mappings!
    mapping = @import.account_mappings.find_by!(key: "mm-account-1")
    @import.apply_account_choices!(
      { mapping.id => { disposition: "new", target_id: "" } },
      target_accounts: @family.accounts, require_disposition: true
    )

    @import.import!

    assert_empty @import.reload.summary["iban_conflicts"]
  end

  # The destinations live on the MoneyMoney mapping rows, not on the generic
  # import mappings, so the publish-time write-access check missed them.
  test "a linked destination is reported as an account the publisher must write to" do
    target = @family.accounts.create!(
      name: "Sparkonto", currency: "EUR", balance: 0,
      notes: "IBAN NL58BUNQ2070945626", accountable: Depository.new
    )
    records = [ money_money_account("mm-account-1", "Savings", "NL58BUNQ2070945626") ]
    @import.update!(raw_file_str: records.map(&:to_json).join("\n"))
    @import.prepare_account_mappings!
    mapping = @import.account_mappings.find_by!(key: "mm-account-1")
    @import.apply_account_choices!(
      { mapping.id => { disposition: "link", target_id: target.id.to_s } },
      target_accounts: @family.accounts, require_disposition: true
    )

    assert_includes @import.preexisting_target_account_ids, target.id
  end

  # A bank can have synced the payment as one entry. Adopting it and splitting it
  # keeps the money counted once; inserting a second parent counts it twice.
  test "a split booking adopts the bank entry the provider already synced" do
    checking = build_target_account
    existing = build_existing_booking(checking, amount: 104, name: "ATM withdrawal")
    map_account_to(checking)
    records = [
      {
        "type" => "Transaction",
        "data" => {
          "id" => "mm-split-parent", "account_id" => "mm-account-1", "date" => existing.date.iso8601,
          "amount" => "104.0", "currency" => "EUR", "name" => "ATM withdrawal",
          "notes" => nil, "category_id" => nil, "kind" => "standard", "extra" => {},
          "split_lines" => [
            { "id" => "leg-1", "amount" => "100.0", "name" => "Cash movement" },
            { "id" => "leg-2", "amount" => "4.0", "name" => "ATM fee" }
          ]
        }
      }
    ]
    @import.update!(raw_file_str: records.map(&:to_json).join("\n"))

    @import.import!

    existing.reload
    assert existing.split_parent?, "the bank's entry became the split parent"
    assert_equal [ "ATM fee", "Cash movement" ], existing.child_entries.order(:name).pluck(:name)
    assert_equal 1, checking.entries.where(entryable_type: "Transaction", parent_entry_id: nil).count,
      "the payment is counted once"
  end

  test "a liability balance flips sign, an asset balance does not" do
    rows = MoneyMoneyImport::ConverterTest.fixture_rows.deep_dup
    rows[:accounts] = [
      { "rowid" => 9, "name" => "Card", "currency" => "EUR", "type" => 5,
        "portfolio" => 0, "iban" => nil, "bic" => nil, "account" => nil,
        "owner" => nil, "bank_name" => nil, "opening_balance" => "-250.0",
        "initial_balance" => "0.0" },
      { "rowid" => 10, "name" => "Cash", "currency" => "EUR", "type" => 1,
        "portfolio" => 0, "iban" => nil, "bic" => nil, "account" => nil,
        "owner" => nil, "bank_name" => nil, "opening_balance" => "-50.25",
        "initial_balance" => "0.0" }
    ]
    rows[:transactions] = []
    rows[:split_children] = []

    records = MoneyMoneyImport::Converter.new(
      MoneyMoneyImport::ConverterTest::FakeSource.new(rows), family: @family
    ).records
    balances = records.select { |r| r["type"] == "Account" }.to_h { |r| [ r["data"]["name"], r["data"]["balance"] ] }

    assert_equal "250.0", balances["Card"], "MoneyMoney stores what a card owes negative"
    assert_equal "-50.25", balances["Cash"]
  end

  test "a second import of the same database adds no accounts and no bookings" do
    @import.import!
    account_count = @family.accounts.count
    entry_count = @family.entries.count

    second = @family.imports.create!(type: "MoneyMoneyImport")
    second.update!(raw_file_str: @import.raw_file_str)
    second.import!

    assert_equal account_count, @family.accounts.count
    assert_equal entry_count, @family.entries.count
  end

  # The scratch import of the real database caught this: PayPal, Baudarlehen,
  # Bausparvertrag and Amazon have no IBAN, so nothing identified them on a second
  # upload and four duplicate accounts (1 344 rows) appeared. The mapping now
  # remembers the account an import created.
  test "the account an import created is remembered even without an IBAN" do
    @import.prepare_account_mappings!
    depot = @import.account_mappings.find_by!(key: "mm-account-2") # no iban in the fixture
    @import.apply_account_choices!({ depot.id => { disposition: "new", target_id: "" } },
                                   target_accounts: @family.accounts, require_disposition: true)
    @import.import!
    created = @family.accounts.find_by!(name: "Depot")
    assert_equal @import.id, created.import_id

    second = @family.imports.create!(type: "MoneyMoneyImport")
    second.update!(raw_file_str: @import.raw_file_str)
    second.prepare_account_mappings!

    mapping = second.account_mappings.find_by!(key: "mm-account-2")
    assert_equal created, mapping.mappable, "the created account is the mapping's identity"
    assert_equal "link", mapping.disposition

    account_count = @family.accounts.count
    entry_count = @family.entries.count
    choices = second.account_mappings.each_with_object({}) do |m, hash|
      hash[m.id] = if m.mappable
        { disposition: "link", target_id: m.mappable_id.to_s }
      else
        { disposition: "new", target_id: "" }
      end
    end
    second.apply_account_choices!(choices, target_accounts: @family.accounts, require_disposition: true)
    second.import!

    assert_equal account_count, @family.accounts.count, "no second Depot"
    assert_equal entry_count, @family.entries.count, "no second set of bookings"
  end

  test "a booking the family already has is updated instead of duplicated" do
    checking = build_target_account
    existing = build_existing_booking(checking, amount: 12.5, name: "Shop")
    map_account_to(checking)

    @import.import!

    assert_equal 1, checking.entries.where(name: "Shop").count
    existing.reload
    assert_equal "bunq", existing.source
    assert_equal "42", existing.external_id
    assert_equal "10", existing.entryable.extra.dig("moneymoney", "transaction_id")
    # The importer adopts a row the family already has and deliberately leaves
    # the provider's name in place — provider sync owns it and would rewrite it
    # anyway. That is exactly why the one-off backfill only touches
    # `entries.source = "moneymoney"`: the rows an import created, never the ones
    # it adopted.
    assert_equal "Shop", existing.name, "an adopted booking keeps the provider's name"
    assert_nil existing.notes, "the purpose names the row now; the import leaves an adopted name alone"
    # The provider still owns the row: an authorization matched while pending has
    # to be allowed to settle when the bank posts it, so the import does not lock
    # the entry against provider updates.
    assert_not existing.import_locked, "a merged entry stays the provider's to update"
    assert_equal 1, @import.reload.summary.dig("records", "transactions", "matched")
    # An adopted row keeps its own owner: stamping this import's id on it made a
    # later revert delete a row an earlier import (or the bank) created. Which
    # rows were adopted is answerable from the summary instead.
    assert_nil existing.reload.import_id
    assert_equal [ existing.id ], @import.summary["matched_entry_ids"]
    assert_equal false, @import.summary["matched_entry_ids_truncated"]
  end

  # The bank's row exists on the day the family's timezone puts the booking on.
  # Reading the MoneyMoney timestamp as a UTC date looked for it a day early and
  # imported a duplicate instead of adopting it.
  test "a booking is matched on the day it books on in the family's timezone" do
    @family.update!(timezone: "Europe/Berlin")
    rows = MoneyMoneyImport::ConverterTest.fixture_rows.deep_dup
    # 2023-11-14 23:53:20 UTC is 2023-11-15 00:53 in Berlin.
    rows[:transactions].first["timestamp"] = 1_700_006_000
    records = MoneyMoneyImport::Converter.new(
      MoneyMoneyImport::ConverterTest::FakeSource.new(rows), family: @family
    ).records
    @import.update!(raw_file_str: records.map(&:to_json).join("\n"))

    checking = build_target_account
    existing = build_existing_booking(checking, amount: 12.5, name: "Shop",
      date: Date.new(2023, 11, 15))
    map_account_to(checking)

    @import.import!

    assert_equal 1, checking.entries.where(name: "Shop").count, "the bank's row is adopted, not duplicated"
    assert_equal existing.id, @import.reload.summary["matched_entry_ids"].first
    assert_equal 1, @import.summary.dig("records", "transactions", "matched")
  end

  test "two equal existing bookings are ambiguous, so nothing is adopted" do
    checking = build_target_account
    existing = [
      build_existing_booking(checking, amount: 12.5, name: "Shop", external_id: "1"),
      build_existing_booking(checking, amount: 12.5, name: "Shop", external_id: "2")
    ]
    map_account_to(checking)

    @import.import!

    # The two existing entries stay untouched and a third one is imported.
    assert_equal 3, checking.entries.where(entryable_type: "Transaction", amount: 12.5).count
    existing.each do |entry|
      assert_nil entry.reload.import_id
      assert_not entry.import_locked
    end
  end

  test "reverting the import keeps an adopted booking and removes what it created" do
    checking = build_target_account
    existing = build_existing_booking(checking, amount: 12.5, name: "Shop")
    map_account_to(checking)

    @import.import!
    assert @family.entries.where(import_id: @import.id).exists?, "the import created rows to remove"

    @import.update!(status: :complete)
    @import.revert

    assert Entry.exists?(existing.id), "a provider entry must survive the revert"
    assert Account.exists?(checking.id), "a pre-existing account must survive the revert"
    # The adopted row was never this import's to delete: it does not carry the
    # import id at all, and the import only removes the rows it created.
    assert_nil existing.reload.import_id
    assert_empty @family.entries.where(import_id: @import.id, source: MoneyMoneyImport::ENTRY_SOURCE)
    assert_nil @family.accounts.find_by(name: "Depot"), "the import's own account goes"
  end

  test "an ambiguous booking is counted, reported and tagged for review" do
    checking = build_target_account
    build_existing_booking(checking, amount: 12.5, name: "Shop", external_id: "1")
    build_existing_booking(checking, amount: 12.5, name: "Shop", external_id: "2")
    map_account_to(checking)

    @import.import!

    records = @import.reload.summary.dig("records", "transactions")
    assert_equal 1, records["ambiguous"], "the import must say that it could not decide"
    reported = @import.summary["ambiguous_matches"]
    assert_equal 1, reported.size
    assert_equal "Checking", reported.first["account"]
    assert_equal "12.5", reported.first["amount"]
    assert_equal %w[1 2], reported.first["candidates"].sort

    # The wizard only says "review them in the account", so the row itself has
    # to be findable: one tag per import, plus the candidates it was choosing
    # between.
    imported = @family.entries.find_by!(name: "Shop - Weekly shop", import_id: @import.id)
    tag = imported.entryable.tags.sole
    assert_equal "import-match-failure-#{@import.id}", tag.name
    assert_equal @family.id, tag.family_id
    assert_equal %w[1 2], imported.entryable.extra.dig("import_match_failure", "candidates").sort
    assert_equal @import.id,
      imported.entryable.extra.dig("import_match_failure", "import_id")
  end

  test "every row the import created says where it came from" do
    @import.import!

    created = @family.entries.where(import_id: @import.id, entryable_type: "Transaction")

    assert created.exists?, "the import created bookings"
    assert_equal [ "moneymoney" ], created.distinct.pluck(:source)
  end

  # A loan is money owed: Sure keeps it as a positive figure on a liability
  # account. MoneyMoney books the disbursement negative, the converter flips it,
  # so the debt has to come out positive — including in the cached balance the
  # balance sheet reads, or it reports no debt at all.
  test "an imported loan reads as a positive liability" do
    import_loan

    loan = @family.accounts.find_by!(name: "Baudarlehen")

    assert_equal "Loan", loan.accountable_type
    assert_equal "liability", loan.classification
    assert_equal BigDecimal("56000"), loan.entries.excluding_split_parents.sum(:amount).to_d
    assert_equal BigDecimal("56000"), loan.balance
  end

  test "the balance sheet counts an imported loan as debt" do
    # The family's own currency, so the figure is compared rather than converted
    # through a rate these tests do not provide.
    @family.update!(currency: "EUR")
    import_loan

    sheet = BalanceSheet.new(@family.reload)

    assert_equal BigDecimal("56000"), sheet.liabilities.total
    assert_equal BigDecimal("-56000"), sheet.net_worth
  end

  # The cache is what `assets.current` / `liabilities.current` read, while the
  # same account's history comes from its entries. Leaving the cache at the
  # opening anchor is what made the production balance sheet contradict its own
  # monthly history (3 197.46 current against 473 197.46 in the series).
  test "an imported account's cached balance agrees with its history" do
    @import.import!

    @family.accounts.reload.each do |account|
      next unless account.import_id == @import.id

      expected = account.entries.excluding_split_parents.sum do |entry|
        # Sure counts a positive amount on an asset as a decrease; the anchor
        # already states the balance.
        if entry.entryable.is_a?(Valuation) || account.classification != "asset"
          entry.amount
        else
          -entry.amount
        end
      end

      assert_equal expected.to_d, account.balance,
        "#{account.name}: cached balance must match the history Sure reports"
    end
  end

  # Sure treats a positive entry on an asset as a decrease. The cached balance
  # used to add it, so a 50 € expense on a 1 000 € account read as 1 050.
  test "an imported asset's cached balance moves the way its history does" do
    records = [
      {
        "type" => "Account",
        "data" => {
          "id" => "mm-account-30", "name" => "Giro", "currency" => "EUR",
          "balance" => "1000.0", "cash_balance" => "1000.0",
          "accountable_type" => "Depository", "accountable" => {},
          "iban" => nil, "account_number" => nil, "bic" => nil,
          "institution_name" => nil, "notes" => nil, "status" => "active"
        }
      },
      {
        "type" => "Transaction",
        "data" => {
          "id" => "mm-transaction-30", "account_id" => "mm-account-30",
          "date" => "2026-08-26", "amount" => "50.0", "currency" => "EUR",
          "name" => "Einkauf", "notes" => nil, "category_id" => nil,
          "kind" => "standard", "extra" => {}, "import_locked" => true
        }
      }
    ]
    @import.update!(raw_file_str: records.map(&:to_json).join("\n"))
    @import.import!

    account = @family.accounts.find_by!(name: "Giro")

    assert_equal BigDecimal("950"), account.balance
    assert_equal BigDecimal("950"), account.cash_balance
  end

  test "an account the person marked as new is created even when one shares its name" do
    existing_account = build_target_account
    @import.prepare_account_mappings!
    mapping = @import.account_mappings.find_by!(key: "mm-account-1")
    @import.apply_account_choices!(
      { mapping.id => { target_id: "", include: "1" } },
      target_accounts: Account.where(family_id: @family.id)
    )

    @import.import!

    created = @family.accounts.where(name: "Checking")
    assert_equal 2, created.count, "the explicit choice wins over the matching name"
    assert_equal 1, created.where(id: existing_account.id).count, "the existing account is untouched"
    assert_empty existing_account.entries, "its bookings went to the new account, not this one"
  end

  # The "no target account" case: nothing is mapped and no account shares the
  # name, so the import has to create the account and keep its bookings.
  test "an unmapped account with no namesake is created with its bookings" do
    @import.import!

    checking = @family.accounts.find_by!(name: "Checking")
    assert_equal @import.id, checking.import_id
    assert_equal 1, checking.entries.where(name: "Shop - Weekly shop").count
    assert @family.accounts.exists?(name: "Depot"), "the second account is created too"
    assert_empty @family.entries.where(source: "bunq"), "nothing was adopted"
  end

  test "an adopted booking gains the source's tags and id without losing its own metadata" do
    checking = build_target_account
    existing = build_existing_booking(checking, amount: 12.5, name: "Shop")
    existing.entryable.update!(extra: { "bunq" => { "payment_id" => "42" } })
    add_tag_to_converted_record(@import, "mm-transaction-10", "mm-tag-1")
    map_account_to(checking)

    @import.import!

    entry = existing.reload
    assert_equal "Imported tag", entry.entryable.tags.sole.name
    assert_equal "42", entry.entryable.extra.dig("bunq", "payment_id"), "the other source keeps its data"
    assert_equal "10", entry.entryable.extra.dig("moneymoney", "transaction_id")
  end

  # The wizard's decision cannot change how a booking is named: conversion runs
  # over the whole export at upload time, so an account the person leaves out
  # still identifies its bookings as transfers.
  test "an account the person ignores still identifies its own bookings" do
    rows = MoneyMoneyImport::ConverterTest.fixture_rows.deep_dup
    rows[:accounts][1] = rows[:accounts][1].merge("iban" => "DE222", "account" => "222")
    rows[:transactions] = [
      { "rowid" => 90, "local_account_key" => 1, "amount" => -30.0, "currency" => "EUR",
        "timestamp" => 1_700_000_000, "name" => "B.O. Lorenzen", "purpose" => "Transfer to Depot",
        "comment" => nil, "category_key" => 1, "splitted" => 0, "split_key" => nil,
        "counterpart_account" => "DE222" }
    ]
    rows[:split_children] = []
    records = MoneyMoneyImport::Converter.new(
      MoneyMoneyImport::ConverterTest::FakeSource.new(rows), family: @family
    ).records
    @import.update!(raw_file_str: records.map(&:to_json).join("\n"))

    @import.prepare_account_mappings!
    depot = @import.account_mappings.find_by!(key: "mm-account-2")
    @import.apply_account_choices!(
      { depot.id => { include: "false" } },
      target_accounts: Account.where(family_id: @family.id)
    )

    @import.import!

    entry = @family.entries.find_by!(name: "Transfer to Depot")
    assert_nil entry.entryable.merchant_id, "a transfer is not a purchase"
    assert_nil @family.accounts.find_by(name: "Depot"), "the ignored account is not imported"
  end

  private

    def money_money_account(id, name, iban)
      {
        "type" => "Account",
        "data" => {
          "id" => id, "name" => name, "currency" => "EUR",
          "balance" => "0.0", "cash_balance" => "0.0",
          "accountable_type" => "Depository", "accountable" => {},
          "iban" => iban, "account_number" => nil, "bic" => nil,
          "institution_name" => nil, "notes" => nil, "status" => "active"
        }
      }
    end

    # A loan account the way MoneyMoney holds one: no balance history, only the
    # disbursements, booked negative from the account's point of view.
    def import_loan
      records = [
        {
          "type" => "Account",
          "data" => {
            "id" => "mm-account-20", "name" => "Baudarlehen", "currency" => "EUR",
            "balance" => "", "cash_balance" => "", "accountable_type" => "Loan",
            "accountable" => {}, "iban" => nil, "account_number" => nil, "bic" => nil,
            "institution_name" => nil, "notes" => nil, "status" => "active"
          }
        },
        loan_booking("mm-transaction-1", "36000.0", "2026-08-26"),
        loan_booking("mm-transaction-2", "20000.0", "2026-09-01")
      ]
      @import.update!(raw_file_str: records.map(&:to_json).join("\n"))
      @import.import!
    end

    # What the converter emits: the sign already flipped to Sure's convention.
    def loan_booking(id, amount, date)
      {
        "type" => "Transaction",
        "data" => {
          "id" => id, "account_id" => "mm-account-20", "date" => date,
          "amount" => amount, "currency" => "EUR", "name" => "Darlehensauszahlung",
          "notes" => nil, "category_id" => nil, "kind" => "standard",
          "extra" => { "moneymoney" => { "transaction_id" => id } },
          "import_locked" => true
        }
      }
    end

    # Appends a tag record and tags one booking with it, so the merge path that
    # only other sources can exercise (MoneyMoney has no tags) is covered.
    def add_tag_to_converted_record(import, transaction_source_id, tag_source_id)
      records = import.raw_file_str.lines.filter_map do |line|
        record = JSON.parse(line)
        if record["data"]["id"] == transaction_source_id
          record["data"]["tag_ids"] = [ tag_source_id ]
        end
        record.to_json
      end
      records << { type: "Tag", data: { id: tag_source_id, name: "Imported tag" } }.to_json
      import.update!(raw_file_str: records.join("\n"))
    end

    def build_target_account
      @family.accounts.create!(
        name: "Checking", currency: "EUR", balance: 0, accountable: Depository.new
      )
    end

    # Stands in for what a bank sync would have imported: a provider-owned
    # entry with its own source and external id, on the same day and for the
    # same amount as the MoneyMoney booking in the fixture.
    def build_existing_booking(account, amount:, name:, external_id: "42", date: nil)
      account.entries.create!(
        entryable: Transaction.new,
        date: date || Time.at(1_700_000_000).utc.to_date,
        amount: amount,
        currency: "EUR",
        name: name,
        source: "bunq",
        external_id: external_id
      )
    end

    def map_account_to(account)
      @import.prepare_account_mappings!
      mapping = @import.account_mappings.find_by!(key: "mm-account-1")
      @import.apply_account_choices!(
        { mapping.id => { target_id: account.id.to_s, include: "1" } },
        target_accounts: Account.where(family_id: @family.id)
      )
    end

    def rule_record(id, name, sort)
      {
        "type" => "Rule",
        "data" => {
          "id" => id,
          "name" => "MoneyMoney: #{name}",
          "resource_type" => "transaction",
          "active" => true,
          "effective_date" => nil,
          "position" => sort,
          "stop_processing" => true,
          "conditions" => [
            { "condition_type" => "transaction_name", "operator" => "matches_regex",
              "value" => "(^|[[:space:]])#{name}($|[[:space:]])" }
          ],
          "actions" => [
            { "action_type" => "set_transaction_category", "value" => "mm-category-1" }
          ]
        }
      }
    end
end
