require "test_helper"

class MoneyMoneyImport::RuleParserTest < ActiveSupport::TestCase
  test "a bare literal matches the payee or the purpose" do
    conditions = MoneyMoneyImport::RuleParser.conditions('"IKEA"')

    assert_equal 1, conditions.size
    assert_equal "compound", conditions.first["condition_type"]
    assert_equal "or", conditions.first["operator"]

    types = conditions.first["sub_conditions"].map { |condition| condition["condition_type"] }
    # transaction_details searches transactions.extra, which this importer never
    # writes; the purpose lives in entries.notes, so notes is the right field.
    assert_equal %w[transaction_name transaction_notes], types
    assert(conditions.first["sub_conditions"].all? { |c| c["operator"] == "=" })
  end

  test "a name field becomes a transaction_name condition" do
    conditions = MoneyMoneyImport::RuleParser.conditions('name:"Hetzner"')

    assert_equal "transaction_name", conditions.first["condition_type"]
    assert_equal "Hetzner", conditions.first["value"]
  end

  test "a comment field becomes a notes condition" do
    conditions = MoneyMoneyImport::RuleParser.conditions('comment:"Rechnung"')

    assert_equal "transaction_notes", conditions.first["condition_type"]
  end

  # transaction_account is a select filter holding a Sure account id, so an
  # account-number pattern cannot be expressed; the operand is dropped (and
  # counted) rather than emitted with an operator that would raise.
  test "a local_account operand is dropped as unsupported" do
    # Nothing expressible is left, so the rule yields no conditions and the
    # converter skips it.
    assert_empty MoneyMoneyImport::RuleParser.conditions('local_account:"DE*"')

    combined = MoneyMoneyImport::RuleParser.conditions('local_account:"DE*" AND name:"Miete"')
    assert_equal "transaction_name", combined.first["condition_type"]
    assert_equal [ "local_account" ], MoneyMoneyImport::RuleParser.unsupported_fields('local_account:"DE*"')
  end

  # Sure's "like" escapes wildcards and wraps the value in %...%, so a glob has
  # to become a prefix/suffix operator or a regex instead.
  test "a trailing wildcard becomes starts_with" do
    conditions = MoneyMoneyImport::RuleParser.conditions('name:"Hetzner*"')

    assert_equal "starts_with", conditions.first["operator"]
    assert_equal "Hetzner", conditions.first["value"]
  end

  test "a leading wildcard becomes ends_with" do
    conditions = MoneyMoneyImport::RuleParser.conditions('name:"*GmbH"')

    assert_equal "ends_with", conditions.first["operator"]
  end

  test "wildcards on both ends become a substring match" do
    conditions = MoneyMoneyImport::RuleParser.conditions('name:"*Hetzner*"')

    assert_equal "like", conditions.first["operator"]
  end

  test "an inner wildcard becomes a regex" do
    conditions = MoneyMoneyImport::RuleParser.conditions('name:"Het*ner"')

    assert_equal "matches_regex", conditions.first["operator"]
  end

  test "AND nests into a compound and condition" do
    conditions = MoneyMoneyImport::RuleParser.conditions('name:"Miete" AND comment:"Nebenkosten"')

    assert_equal "compound", conditions.first["condition_type"]
    assert_equal "and", conditions.first["operator"]
    assert_equal 2, conditions.first["sub_conditions"].size
  end

  test "OR nests into a compound or condition" do
    conditions = MoneyMoneyImport::RuleParser.conditions('"bunq Payday" OR "Kontofuehrung"')

    assert_equal "compound", conditions.first["condition_type"]
    assert_equal "or", conditions.first["operator"]
  end

  # The parser understands the grouping, but Sure forbids a compound inside a
  # compound, so the emitted tree is flattened to one level and the loss is
  # reported through nested_compound?.
  test "parentheses are parsed, then flattened to a single level" do
    expression = 'name:"A" AND (name:"B" OR name:"C")'
    conditions = MoneyMoneyImport::RuleParser.conditions(expression)

    assert MoneyMoneyImport::RuleParser.nested_compound?(expression),
      "the parser must see the grouping"
    assert_equal "and", conditions.first["operator"]
    assert(conditions.first["sub_conditions"].none? { |sub| sub["condition_type"] == "compound" })
    assert_equal 3, conditions.first["sub_conditions"].size
  end

  test "AND binds tighter than OR" do
    expression = 'name:"A" OR name:"B" AND name:"C"'
    conditions = MoneyMoneyImport::RuleParser.conditions(expression)

    # Precedence is visible in the parsed shape ...
    assert MoneyMoneyImport::RuleParser.nested_compound?(expression)
    # ... and the emitted condition is the flattened single level.
    assert_equal "or", conditions.first["operator"]
    assert(conditions.first["sub_conditions"].none? { |sub| sub["condition_type"] == "compound" })
  end

  test "a negated operand uses the opposite operator" do
    conditions = MoneyMoneyImport::RuleParser.conditions("!name:\"A\"")

    assert_equal "transaction_name", conditions.first["condition_type"]
    assert_equal "!=", conditions.first["operator"]
  end

  test "an unterminated literal is a syntax error" do
    assert_raises(MoneyMoneyImport::RuleParser::SyntaxError) do
      MoneyMoneyImport::RuleParser.conditions('name:"unterminated')
    end
  end

  test "an empty expression is a syntax error" do
    assert_raises(MoneyMoneyImport::RuleParser::SyntaxError) do
      MoneyMoneyImport::RuleParser.conditions("   ")
    end
  end

  test "an unbalanced group is a syntax error" do
    assert_raises(MoneyMoneyImport::RuleParser::SyntaxError) do
      MoneyMoneyImport::RuleParser.conditions('("a" OR "b"')
    end
  end

  # A single condition must stay a Hash. Wrapping a Hash in Array() would
  # explode it into [key, value] pairs and produce a malformed rule record.
  test "a single condition is returned as a one-element array of hashes" do
    conditions = MoneyMoneyImport::RuleParser.conditions('name:"Hetzner"')

    assert_instance_of Array, conditions
    assert_instance_of Hash, conditions.first
    assert_equal "transaction_name", conditions.first["condition_type"]
  end

  # MoneyMoney stores a disabled rule as a "#" comment.
  test "a commented-out rule is recognised as disabled" do
    assert MoneyMoneyImport::RuleParser.disabled?('# "WWK Lebensversicherung" OR "SWISS LIFE AG"')
    assert_not MoneyMoneyImport::RuleParser.disabled?('"bunq Payday"')
  end

  test "comments are stripped before parsing" do
    assert_equal "", MoneyMoneyImport::RuleParser.strip_comments('# "IKEA"').strip
    # The text before the comment is kept as-is, including its trailing space;
    # the tokenizer ignores whitespace.
    assert_equal ' "IKEA"', MoneyMoneyImport::RuleParser.strip_comments(' "IKEA" # note').rstrip
  end

  test "a rule commented out end to end has no body left" do
    # Comments are stripped before tokenizing, so nothing remains to match and
    # the converter skips the rule rather than importing an empty one.
    assert_raises(MoneyMoneyImport::RuleParser::SyntaxError) do
      MoneyMoneyImport::RuleParser.conditions('# "IKEA" OR "ALDI"')
    end
    assert_empty MoneyMoneyImport::RuleParser.strip_comments('# "IKEA" OR "ALDI"').strip
  end

  test "a partly commented rule keeps its body" do
    conditions = MoneyMoneyImport::RuleParser.conditions("name:\"IKEA\" # like the shop")

    assert_equal "transaction_name", conditions.first["condition_type"]
    assert_equal "IKEA", conditions.first["value"]
  end
end
