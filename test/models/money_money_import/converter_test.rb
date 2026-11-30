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
    @source = FakeSource.new(self.class.fixture_rows)
    @converter = MoneyMoneyImport::Converter.new(@source)
    @records = @converter.records
    @by_type = @records.group_by { |record| record["type"] }
  end

  test "emits every supported record type" do
    assert_equal 2, @by_type["Account"].size
    assert_equal 4, @by_type["Category"].size, "1 group + 3 categories"
    assert_equal 2, @by_type["Transaction"].size
    assert_equal 3, @by_type["Rule"].size, "the wildcard-only rule cannot be expressed"
    assert_equal 1, @by_type["Budget"].size
    assert_equal 1, @by_type["BudgetCategory"].size, "only the non-zero budget"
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

  test "a group becomes the parent category and keeps its colour" do
    living = @by_type["Category"].find { |r| r["data"]["name"] == "Living" }
    groceries = @by_type["Category"].find { |r| r["data"]["name"] == "Groceries" }

    assert_equal "mm-group-1", groceries["data"]["parent_id"]
    assert_equal "#123456", living["data"]["color"]
  end

  test "purpose and comment land in notes" do
    shop = @by_type["Transaction"].find { |r| r["data"]["name"] == "Shop" }

    assert_equal "Weekly shop", shop["data"]["notes"]
    assert_equal "mm-category-1", shop["data"]["category_id"]
    assert_equal "mm-account-1", shop["data"]["account_id"]
  end

  test "a split parent carries its children" do
    parent = @by_type["Transaction"].find { |r| r["data"]["name"] == "Split host" }

    assert_equal 2, parent["data"]["split_lines"].size
    assert_equal %w[mm-transaction-12 mm-transaction-13],
      parent["data"]["split_lines"].map { |line| line["id"] }
    assert_not parent["data"].key?("split_key")
  end

  # transaction_details searches transactions.extra, which this importer does
  # not write; notes is a real column entries.purpose lands in.
  test "a bare literal matches payee or notes, never transaction_details" do
    rule = @by_type["Rule"].find { |r| r["data"]["name"].include?("Rent") }
    condition = rule["data"]["conditions"].first
    types = condition["sub_conditions"].map { |sub| sub["condition_type"] }

    assert_equal %w[transaction_name transaction_notes], types
    assert_not_includes types, "transaction_details"
  end

  # transaction_account is a select filter holding a Sure account id; a prefix
  # operator would raise when the rule ran, so the operand is dropped.
  test "an account-pattern operand is dropped and counted" do
    rule = @by_type["Rule"].find { |r| r["data"]["name"].include?("Groceries") }

    assert_equal "transaction_name", rule["data"]["conditions"].first["condition_type"]
    assert_equal "REWE", rule["data"]["conditions"].first["value"]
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
    records = MoneyMoneyImport::Converter.new(source).records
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
    # entries (-12.50 and -30.00 host), so nothing is counted twice.
    assert_equal BigDecimal("-50.25"), opening
    assert_equal BigDecimal("-42.5"), bookings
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

    shop = @family.entries.find_by!(name: "Shop")

    assert_equal BigDecimal("-12.5"), shop.amount.to_d
    assert_equal "Weekly shop", shop.notes
    assert_equal "Groceries", shop.entryable.category.name
    assert_equal @import.id, shop.import_id
    # Family::DataImporter only assigns external_id when an ImportSession is
    # present, so this path leaves it nil; the source id is carried in the
    # converted record instead.
    assert_nil shop.external_id
  end

  test "imports the split as a parent with children" do
    @import.import!

    parent = @family.entries.find_by!(name: "Split host")
    children = parent.child_entries.order(:name)

    assert_equal %w[Part\ A Part\ B], children.map(&:name)
    assert_equal BigDecimal("-30"), parent.amount.to_d
    assert_equal [ BigDecimal("-20"), BigDecimal("-10") ], children.map { |c| c.amount.to_d }
  end

  test "imports rules with their condition tree and category action" do
    @import.import!

    rule = @family.rules.find_by!(name: "MoneyMoney: Rent")
    condition = rule.conditions.first

    assert rule.active?
    assert_equal "compound", condition.condition_type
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
end
