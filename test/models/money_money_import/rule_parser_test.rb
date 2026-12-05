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

  test "name: and purpose: select the name, comment: selects the notes" do
    assert_equal "transaction_name", only_condition(%(name:"Bahn AG"))["condition_type"]
    # The converter keeps a booking's purpose inside the entry name
    # ("Shop - Weekly shop") and only copies it to the notes when the name had
    # to cut it, so a purpose rule has to read the name.
    assert_equal "transaction_name", only_condition(%(purpose:"Abrechnung"))["condition_type"]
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

  # `#.*\z` never matched a line that ends in a newline (`.*` stops at it), so a
  # comment-only rule with a trailing newline reached the tokenizer and failed
  # the whole upload as "empty expression".
  test "a comment-only rule ending in a newline has no body left either" do
    assert_equal "", RuleParser.strip_comments(%(# "Lohn"\n)).strip
    assert_equal "", RuleParser.strip_comments(%(# "Lohn"\n# "Gehalt"\n)).strip
  end

  test "an unknown field qualifier is counted and never scanned as a word" do
    expression = %(foo:"bar" OR "Lohn")

    assert_equal [ "foo" ], RuleParser.unknown_fields(expression)
    assert_equal "(^|[[:space:]])Lohn($|[[:space:]])", only_condition(expression)["value"]
  end

  # Out-of-grammar input must fail loudly (or be counted), never spin: the
  # tokenizer used to return an empty word at ":" without advancing.
  test "a stray colon raises instead of spinning" do
    assert_raises(MoneyMoneyImport::RuleParser::SyntaxError) { RuleParser.conditions(%("A": "B")) }
    assert_equal 2, RuleParser.tokenize(%("A": "B")).count { |token| token.first == :literal },
      "the colon is skipped, both literals are still seen — and nothing hangs"
  end

  # --- things Sure cannot express, and constructs the docs add --------------

  test "a comparison operand is reported, never turned into a word" do
    expression = %("Savings" AND amount<1)

    assert_equal 1, RuleParser.unsupported_operands(expression)
    assert_equal "(^|[[:space:]])Savings($|[[:space:]])", only_condition(expression)["value"],
      "only the word survives; amount<1 is dropped rather than faked"
  end

  test "an escaped regex keeps its backslashes" do
    assert_equal "GA\\s+NR[0-9]{8}", only_condition(%(/GA\\s+NR[0-9]{8}/))["value"]
  end

  # The closing delimiter is the first slash that is not escaped; the whole
  # pattern, `\/` included, has to survive.
  test "an escaped slash stays inside the regex literal" do
    assert_equal "INV\\/2026", only_condition(%(/INV\\/2026/))["value"]
  end

  # --- lossy conditions ------------------------------------------------------

  test "a condition that is exactly what the source wrote is not lossy" do
    refute RuleParser.lossy?(%(name:"Bahn AG" AND "Lohn"))
    refute RuleParser.lossy?(%("Lohn" OR "Gehalt"))
    refute RuleParser.lossy?(%(("Lohn" AND "Gehalt") AND "Rechnung")),
      "a nested group with the same operator flattens to the same predicate"
  end

  test "dropping a required operand makes the condition lossy" do
    assert RuleParser.lossy?(%(local_account:"DE*" AND name:"REWE")),
      "the account restriction is gone, so the rule would match on every account"
    assert RuleParser.lossy?(%(remote_account:"DE123"))
  end

  # A comparison operand is dropped at compile time, but the conjunction around it
  # must not look complete: `"Savings" AND amount<1` would otherwise run as a bare
  # "Savings" rule, active.
  test "an unsupported operand makes its conjunction lossy" do
    assert RuleParser.lossy?(%("Savings" AND amount<1))
    assert RuleParser.lossy?(%(amount<1))
  end

  # A generated pattern is subject to the same length limit as a written one; an
  # over-long one would fail the save inside the publish transaction.
  test "a term whose pattern is too long is dropped and counted as lossy" do
    literal = "x" * 250

    assert RuleParser.lossy?(%("#{literal}"))
    assert_nil RuleParser.conditions(%("#{literal}"))
  end

  test "a nested group with another operator is lossy, not flattened silently" do
    assert RuleParser.lossy?(%(name:"A" OR (name:"B" AND name:"C"))),
      "A OR (B AND C) is not A OR B OR C"
    assert RuleParser.lossy?(%(name:"A" AND (name:"B" OR name:"C")))
  end

  # Postgres accepts embedded options only at the start of a pattern, so a save
  # would raise inside the publish transaction; the condition is dropped and the
  # rule reported instead of blocking the whole upload.
  test "a regex the database refuses is dropped and counted as lossy" do
    expression = %(name:"Lohn" OR /(?i:lohn)/)

    assert RuleParser.lossy?(expression)
    assert_equal "^Lohn($|[[:space:]])", only_condition(expression)["value"]
  end

  test "a term written with an umlaut also matches the folded spelling" do
    assert_equal "(^|[[:space:]])B(?:ä|ae)ckerei($|[[:space:]])",
      only_condition(%("Bäckerei"))["value"]
  end

  # --- matching, end to end through Sure's own rule engine ------------------

  test "a payee that only contains the term inside a word does not match" do
    with_family do |family, account|
      word = entry(account, "IKEA Deutschland GmbH & Co. KG")
      inside = entry(account, "MIKEA 187 HANNOVER")

      ids = rule_for(family, %("IKEA")).matching_scope.pluck(:id)

      assert_includes ids, word.id, "IKEA as a word matches"
      assert_not_includes ids, inside.id, "MIKEA must not match: the boundary is the point"
    end
  end

  # MoneyMoney's name: is the payee only, while Sure stores the payee first in the
  # entry name ("Corner Shop - Rent"). Matching the whole name made
  # name:"Rent" fire on that booking and stop later rules.
  test "a name: rule matches the payee at the start of the entry name" do
    with_family do |family, account|
      combined = entry(account, "Corner Shop - Rent")
      payee_only = entry(account, "Corner Shop")

      ids = rule_for(family, %(name:"Rent")).matching_scope.pluck(:id)
      assert_empty ids, "the purpose half of the name is not the payee"

      ids = rule_for(family, %(name:"Corner Shop")).matching_scope.pluck(:id)
      assert_includes ids, combined.id
      assert_includes ids, payee_only.id
    end
  end

  test "a name: regex is anchored to the payee as well" do
    with_family do |family, account|
      combined = entry(account, "Corner Shop - Rent")
      elsewhere = entry(account, "Rent Corner")

      ids = rule_for(family, %(name:/Rent/)).matching_scope.pluck(:id)

      assert_not_includes ids, combined.id, "the purpose is not the payee"
      assert_includes ids, elsewhere.id, "the payee starts with the pattern"

      ids = rule_for(family, %(name:/Corner/)).matching_scope.pluck(:id)
      assert_includes ids, combined.id
    end
  end

  test "a folded umlaut matches both spellings in real bookings" do
    with_family do |family, account|
      umlaut = entry(account, "Bäckerei Hanisch GmbH")
      folded = entry(account, "Baeckerei und Konditor")
      other = entry(account, "Bauckerei")

      ids = rule_for(family, %("Bäckerei")).matching_scope.pluck(:id)

      assert_includes ids, umlaut.id
      assert_includes ids, folded.id, "MoneyMoney folds ä to ae, so the rule has to as well"
      assert_not_includes ids, other.id
    end
  end

  test "the word group only matches when the words appear in order" do
    with_family do |family, account|
      ordered = entry(account, "Bahn AG Service")
      reversed = entry(account, "AG Bahn Service")

      ids = rule_for(family, %("Bahn AG")).matching_scope.pluck(:id)

      assert_includes ids, ordered.id
      assert_not_includes ids, reversed.id
    end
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

    # A family with one depository account, for the end-to-end matching tests.
    def with_family
      family = families(:empty)
      account = family.accounts.create!(
        name: "Checking", currency: "USD", balance: 0, accountable: Depository.new
      )
      yield family, account
    end

    # Returns the Transaction, because Rule#matching_scope plucks transaction ids.
    def entry(account, name)
      account.entries.create!(
        entryable: Transaction.new, date: Date.current, amount: 1, currency: "USD", name: name
      ).entryable
    end

    # A rule whose conditions are exactly what the parser compiles, run through
    # Sure's own evaluation (Rule#matching_scope).
    def rule_for(family, expression)
      condition = RuleParser.conditions(expression).first
      rule = family.rules.build(name: "boundary #{expression}", resource_type: "transaction", active: true)
      add_condition(rule, condition)
      # A rule needs at least one action; the category is irrelevant to matching.
      category = family.categories.first || family.categories.create!(name: "Boundary")
      rule.actions.build(action_type: "set_transaction_category", value: category.id.to_s)
      rule.save!
      rule
    end

    def add_condition(rule, condition, parent: nil)
      record = rule.conditions.build(
        condition_type: condition["condition_type"],
        operator: condition["operator"],
        value: condition["value"],
        parent: parent
      )
      Array(condition["sub_conditions"]).each { |child| add_condition(rule, child, parent: record) }
    end
end
