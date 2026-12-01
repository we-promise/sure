require "test_helper"

# The behaviour under test is documented by MoneyMoney itself:
#   https://moneymoney.app/categorization/
#
# The examples below are taken from that page (in its German wording), plus the
# tips it gives:
#
#   "Lohn" OR "Gehalt"                     any of the words
#   "Lohn" AND "Gehalt"                    all of the words
#   "Blumen*"                              word starts (Blumenerde, Blumentopf)
#   "Bahn AG"                              a word group, in that order
#   /GA NR[0-9]{8}/                        a regular expression
#   "Bücher" OR "eBooks" OR ("Waren" AND "Versand")
#   "EC-Karte" AND (NOT "Barauszahlung")   operators AND/OR/NOT, parentheses
#   name:"Bahn AG" AND remote_account:"…" AND NOT purpose:"Abrechnung"
#   "Kundennummer 67890*"                  `*` when a punctuation mark follows
#   Tips: matching is case-insensitive; `field:` takes no space after the colon;
#   AND/OR/NOT must be uppercase; `*` and `?` are the two placeholders.
#
# MoneyMoney matches *words*, not arbitrary substrings, which is the whole point
# of compiling a term to `(^|[[:space:]])term($|[[:space:]])` instead of Sure's
# `like` (ILIKE %term% — that would also match "Blumentopf" for "Blumen").
class MoneyMoneyImport::RuleParserTest < ActiveSupport::TestCase
  RuleParser = MoneyMoneyImport::RuleParser

  # --- words, boundaries, placeholders -------------------------------------

  test "a bare word matches as a whole word, not as a substring" do
    condition = only_condition(%("Lohn"))

    assert_equal "transaction_name", condition["condition_type"]
    assert_equal "matches_regex", condition["operator"]
    assert_equal "(^|[[:space:]])Lohn($|[[:space:]])", condition["value"]
  end

  test "a trailing wildcard relaxes only the end boundary (Blumen* finds Blumenerde and Blumentopf)" do
    assert_equal "(^|[[:space:]])Blumen", only_condition(%("Blumen*"))["value"]
  end

  test "a leading wildcard relaxes only the start boundary" do
    assert_equal "waren($|[[:space:]])", only_condition(%("*waren"))["value"]
  end

  test "wildcards on both sides leave no boundary at all" do
    assert_equal "waren", only_condition(%("*waren*"))["value"]
  end

  test "a question mark stands for exactly one character" do
    assert_equal "(^|[[:space:]])Bl.men($|[[:space:]])", only_condition(%("Bl?men"))["value"]
  end

  test "a word group has to appear in order, separated by whitespace" do
    assert_equal "(^|[[:space:]])Bahn[[:space:]]+AG($|[[:space:]])", only_condition(%("Bahn AG"))["value"]
  end

  test "the docs' punctuation example: * after a number also matches a slash behind it" do
    # "Kundennummer 67890/Rechnung 12345" has no space after the number, so the
    # page recommends "Kundennummer 67890*".
    assert_equal "(^|[[:space:]])Kundennummer[[:space:]]+67890",
      only_condition(%("Kundennummer 67890*"))["value"]
  end

  test "regex metacharacters in a literal are escaped, not interpreted" do
    assert_equal "(^|[[:space:]])1\\.000,00($|[[:space:]])", only_condition(%("1.000,00"))["value"]
  end

  test "the pattern relies on Sure's case-insensitive regex, so it carries no inline flags" do
    value = only_condition(%("Lohn"))["value"]

    assert_not_includes value, "(?i)"
    assert_equal "matches_regex", only_condition(%("Lohn"))["operator"],
      "matches_regex runs as Postgres ~*, which is case-insensitive"
  end

  # The docs' tip: MoneyMoney replaces umlauts with ae/oe/ue before matching, so
  # a term written "Baeckerei" also has to find "Bäckerei".
  test "German digraphs match both spellings, as MoneyMoney folds them" do
    assert_equal "(^|[[:space:]])B(?:ae|ä)ckerei($|[[:space:]])",
      only_condition(%("Baeckerei"))["value"]
    assert_equal "(^|[[:space:]])Stra(?:ss|ß)e($|[[:space:]])",
      only_condition(%("Strasse"))["value"]
  end

  test "a word without digraphs is not changed" do
    assert_equal "(^|[[:space:]])Hetzner($|[[:space:]])", only_condition(%("Hetzner"))["value"]
    assert_equal "(^|[[:space:]])IKEA($|[[:space:]])", only_condition(%("IKEA"))["value"]
  end

  # --- regular expressions --------------------------------------------------

  test "a slashed expression is used as written, without extra boundaries" do
    condition = only_condition(%(/GA NR[0-9]{8}/))

    assert_equal "matches_regex", condition["operator"]
    assert_equal "GA NR[0-9]{8}", condition["value"]
    assert_equal "transaction_name", condition["condition_type"]
  end

  # --- boolean structure ----------------------------------------------------

  test "OR links two terms into one or-compound" do
    condition = only_condition(%("Lohn" OR "Gehalt"))

    assert_equal "compound", condition["condition_type"]
    assert_equal "or", condition["operator"]
    assert_equal 2, condition["sub_conditions"].size
    values = condition["sub_conditions"].map { |child| child["value"] }
    assert_includes values, "(^|[[:space:]])Lohn($|[[:space:]])"
    assert_includes values, "(^|[[:space:]])Gehalt($|[[:space:]])"
  end

  test "AND links two terms into one and-compound" do
    condition = only_condition(%("Lohn" AND "Gehalt"))

    assert_equal "and", condition["operator"]
    assert_equal 2, condition["sub_conditions"].size
  end

  test "parentheses decide precedence, as in the docs example" do
    # "Bücher" OR "eBooks" OR ("Waren" AND "Versand")
    condition = only_condition(%("Bücher" OR "eBooks" OR ("Waren" AND "Versand")))

    # Sure forbids a compound inside a compound, so the inner AND is hoisted:
    # the rule still matches all four words, and the loss is reported.
    assert_equal "or", condition["operator"]
    assert_equal 4, condition["sub_conditions"].size
    assert RuleParser.nested_compound?(%("Bücher" OR "eBooks" OR ("Waren" AND "Versand")))
  end

  test "a nested compound is detected and flattened to one level" do
    condition = only_condition(%("A" AND ("B" OR "C")))

    assert_equal 3, condition["sub_conditions"].size
    assert(condition["sub_conditions"].none? { |child| child["condition_type"] == "compound" })
  end

  test "something that does not nest reports nested_compound? false" do
    assert_not RuleParser.nested_compound?(%("Lohn" OR "Gehalt"))
  end

  # --- fields ---------------------------------------------------------------

  test "an unqualified word is matched against the payee only, not duplicated onto the notes" do
    assert_equal "transaction_name", only_condition(%("Lohn"))["condition_type"]
  end

  test "name: selects the payee, purpose: and comment: select the notes" do
    assert_equal "transaction_name", only_condition(%(name:"Bahn AG"))["condition_type"]
    assert_equal "transaction_notes", only_condition(%(purpose:"Abrechnung"))["condition_type"]
    assert_equal "transaction_notes", only_condition(%(comment:"Rechnung"))["condition_type"]
  end

  test "the docs' field example keeps the qualifiers it can express and counts the rest" do
    expression = %(name:"Bahn AG" AND remote_account:"DE40900900424711951501" AND NOT purpose:"Abrechnung")

    condition = only_condition(expression)

    assert_equal "transaction_name", condition["condition_type"], "remote_account and the NOT are dropped"
    assert_equal [ "remote_account" ], RuleParser.unsupported_fields(expression)
    assert_equal 1, RuleParser.negated_terms(expression)
  end

  test "every documented field is either mapped or reported as unsupported" do
    mapped = %w[name purpose comment]
    unsupported = %w[local_account remote_account currency reference mandate creditor_id booking_text]

    mapped.each do |field|
      assert_empty RuleParser.unsupported_fields(%(#{field}:"x")),
        "#{field} should be expressible"
    end
    unsupported.each do |field|
      assert_equal [ field ], RuleParser.unsupported_fields(%(#{field}:"x"))
    end
  end

  # --- loss accounting ------------------------------------------------------

  test "a negated term cannot be expressed and is counted" do
    expression = %("EC-Karte" AND (NOT "Barauszahlung"))

    assert_equal 1, RuleParser.negated_terms(expression)
    assert_equal "(^|[[:space:]])EC-Karte($|[[:space:]])", only_condition(expression)["value"],
      "the positive half survives"
  end

  test "a wildcard-only literal matches everything and is dropped" do
    assert_nil RuleParser.conditions(%("*"))
    assert_nil RuleParser.conditions(%("**"))
  end

  test "a rule that only consists of a dropped operand has no conditions" do
    assert_nil RuleParser.conditions(%(local_account:"DE123"))
  end

  test "an expression that parses to nothing raises" do
    assert_raises(MoneyMoneyImport::RuleParser::SyntaxError) { RuleParser.parse("") }
    assert_raises(MoneyMoneyImport::RuleParser::SyntaxError) { RuleParser.parse(%("A" AND)) }
    assert_raises(MoneyMoneyImport::RuleParser::SyntaxError) { RuleParser.parse('("A") )') }
  end

  # --- commented-out rules --------------------------------------------------

  test "a commented-out rule is disabled and has no body left" do
    expression = %(# "Lohn" OR "Gehalt")

    assert RuleParser.disabled?(expression)
    assert_equal "", RuleParser.strip_comments(expression).strip
  end

  # --- AST ------------------------------------------------------------------

  test "the parser builds an AST with the grammar's precedence" do
    ast = RuleParser.parse(%("A" AND "B" OR "C"))

    assert_instance_of MoneyMoneyImport::RuleParser::Group, ast
    assert_equal "or", ast.operator
    assert_instance_of MoneyMoneyImport::RuleParser::Group, ast.children.first
    assert_equal "and", ast.children.first.operator
    assert_equal "C", ast.children.last.literal
  end

  test "parentheses override precedence in the AST too" do
    ast = RuleParser.parse(%("A" AND ("B" OR "C")))

    assert_equal "and", ast.operator
    assert_equal "or", ast.children.last.operator
  end

  test "negation becomes a node the compiler refuses, not a silently inverted operator" do
    ast = RuleParser.parse(%(NOT "A"))

    assert_instance_of MoneyMoneyImport::RuleParser::Negation, ast
    assert_nil RuleParser.compile(ast)
  end

  test "a field is carried on the term node" do
    ast = RuleParser.parse(%(purpose:"Rechnung"))

    assert_instance_of MoneyMoneyImport::RuleParser::Term, ast
    assert_equal "purpose", ast.field
    assert_equal "Rechnung", ast.literal
  end

  private
    # The single root condition of an expression that compiles to one.
    def only_condition(expression)
      conditions = RuleParser.conditions(expression)
      assert conditions.present?, "expected #{expression.inspect} to compile"
      assert_equal 1, conditions.size, "expected exactly one root condition"
      conditions.first
    end
end
