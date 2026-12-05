# Parses MoneyMoney's category rule expressions into an AST and compiles it into
# Rule::Condition attributes.
#
# MoneyMoney stores one expression per category (`categories.rules`) and its only
# action is "assign this category", so an expression becomes exactly one Sure rule
# with a condition tree and one set_transaction_category action.
#
# Grammar (https://moneymoney.app/categorization/):
#
#   expression := or
#   or         := and ( "OR" and )*
#   and        := unary ( "AND" unary )*
#   unary      := ( "NOT" | "!" | "-" )? primary
#   primary    := "(" expression ")" | [ field ":" ] quoted | word
#   field      := name | purpose | comment | local_account | remote_account
#               | currency | reference | mandate | creditor_id | booking_text
#
# Matching semantics, and why this is not `like`:
#
#   A term matches a *word* in the transaction text, not an arbitrary substring:
#   `"Blumen"` is `(^|[[:space:]])Blumen($|[[:space:]])`. Sure's `like` wraps the
#   value in %...% (ILIKE), which would also match "Blumentopf" and "Pflaumen".
#   `*` relaxes the boundary on its side ("Blumen*" matches Blumentopf but not
#   "Pflaumenbluete"), `?` is exactly one character, and a quoted group of words
#   has to appear in that order with whitespace between them.
#
#   Because Sure only has `matches_regex` (Postgres `~*`, case-insensitive) and no
#   negated regex operator, a negated term cannot be expressed: it is dropped and
#   counted instead of being approximated by `!=`/`not_like`, which would mean
#   something else.
module MoneyMoneyImport::RuleParser
  class SyntaxError < StandardError; end

  FIELD_TO_CONDITION = {
    "name" => "transaction_name",
    # The converter keeps the purpose inside the entry name (`Shop - Weekly
    # shop`) and only repeats it in the notes when the name had to cut it, so a
    # purpose rule has to look at the name. Sending it to the notes missed every
    # booking whose purpose fitted the name.
    "purpose" => "transaction_name",
    "comment" => "transaction_notes"
  }.freeze

  # Fields Sure has no equivalent condition for. `local_account` is a "select"
  # filter holding a Sure account id; the others do not exist as condition types.
  UNSUPPORTED_FIELDS = %w[
    local_account remote_account currency reference mandate creditor_id booking_text
  ].freeze

  KNOWN_FIELDS = (FIELD_TO_CONDITION.keys + UNSUPPORTED_FIELDS).freeze

  # MoneyMoney's numeric operators, e.g. `amount<1` or `amount=100`. Sure has an
  # amount condition, but the importer does not map MoneyMoney's cents/€ units,
  # so pretending `amount<1` were a word match would silently change the rule.
  COMPARISON_OPERATORS = %w[< > <= >= = !=].freeze
  COMPARISON_FIELDS = %w[amount].freeze

  # AST nodes. `Term` carries the field the source named (nil for a bare word)
  # and the raw literal; the pattern is derived when compiling.
  Term = Data.define(:field, :literal)
  # A comparison operand (`amount<1`) or an out-of-grammar qualifier: kept in the
  # tree so the loss is visible where it happens. Dropped at parse time it made a
  # conjunction look complete, and the rule was imported active and broader.
  Operand = Data.define(:literal)
  # `/…/` — a regular expression the source wrote itself; no boundaries are added.
  Regex = Data.define(:field, :pattern)
  Group = Data.define(:operator, :children) # operator: "and" | "or"
  Negation = Data.define(:child)

  module_function

  # A rule MoneyMoney stores commented out.
  def disabled?(expression)
    expression.to_s.lstrip.start_with?("#")
  end

  # Drops "#" comments so a caller can tell whether a rule still has a body.
  # Each line is stripped separately: `#.*\z` never matched, because `.` does not
  # consume the newline `each_line` keeps, so a comment-only rule ending in a
  # newline survived this and then failed the tokenizer as "empty expression".
  def strip_comments(expression)
    expression.to_s.each_line.map { |line| line.sub(/#.*/, "") }.join
  end

  # Field names a rule uses that Sure cannot express, so the caller can report
  # how much of a rule was dropped instead of failing silently.
  def unsupported_fields(expression)
    tokenize(expression.to_s)
      .select { |token| token.first == :field && UNSUPPORTED_FIELDS.include?(token.last) }
      .map(&:last)
      .uniq
  end

  # Negated terms in the expression. Sure has no negated regex, so each one is
  # dropped; reported so the loss is visible.
  def negated_terms(expression)
    tokens = tokenize(expression.to_s)
    return 0 if tokens.empty?

    count_negations(Parser.new(tokens).parse_expression)
  rescue SyntaxError
    0
  end

  def count_negations(node)
    case node
    when Negation then 1 + count_negations(node.child)
    when Group then node.children.sum { |child| count_negations(child) }
    else 0
    end
  end

  # Sure condition attributes for the whole expression, or nil when nothing of it
  # can be expressed.
  def conditions(expression)
    node = parse(expression)
    return nil if node.nil?

    condition = compile(node)
    return nil if condition.nil?

    [ normalise(condition) ].compact
  end

  # Whether the compiled condition says something else than the expression the
  # source wrote: a required operand that Sure cannot express, a pattern its
  # database refuses, or a nested group the one-level compound has to widen or
  # narrow. The caller imports such a rule inactive instead of letting it
  # categorise bookings it should not, and counts it.
  def lossy?(expression)
    node = parse(expression)
    return false if node.nil?

    compile_node(node).last
  rescue SyntaxError, StandardError
    false
  end

  # The AST, or nil for an expression with no expressible body.
  def parse(expression)
    tokens = tokenize(expression.to_s)
    raise SyntaxError, "empty expression" if tokens.empty?

    parser = Parser.new(tokens)
    tree = parser.parse_expression
    raise SyntaxError, "unexpected #{parser.peek.inspect} after expression" unless parser.eof?

    tree
  end

  # Turns an AST into Sure condition attributes. A term becomes one condition on
  # the field the source named — `transaction_name` for a bare word or a
  # purpose:, `transaction_notes` for comment:. A compound becomes Sure's
  # one-level compound.
  def compile(node)
    compile_node(node).first
  end

  # [condition, lossy] for one node: Sure condition attributes (nil when this
  # part is not expressible) and whether dropping or reshaping it changed what
  # the expression matches.
  def compile_node(node)
    case node
    when nil then [ nil, false ]
    when Negation then [ nil, false ] # not expressible; counted by negated_terms
    when Operand then [ nil, true ] # amount<1, an unknown qualifier: lost
    when Term
      # A field Sure cannot express, and a literal that matches everything, are
      # dropped (and counted by the caller) instead of becoming an empty or
      # meaningless condition. Dropping a required one leaves a broader rule, so
      # the caller has to know.
      type = node.field ? FIELD_TO_CONDITION[node.field] : "transaction_name"
      return [ nil, true ] if type.nil?

      pattern = node.field == "name" ? payee_pattern(node.literal) : token_pattern(node.literal)
      # A generated pattern is subject to the same limits as one the source wrote:
      # an over-long one would fail the save, inside the publish transaction.
      return [ nil, true ] if pattern.nil? || Rule::SafeRegex.error_for(pattern)

      [ { "condition_type" => type, "operator" => "matches_regex", "value" => pattern }, false ]
    when Regex
      type = node.field ? FIELD_TO_CONDITION[node.field] : "transaction_name"
      pattern = node.pattern.to_s
      return [ nil, true ] if type.nil? || pattern.empty?

      pattern = payee_regex(pattern) if node.field == "name"
      # Postgres refuses embedded options anywhere but the start and rejects
      # patterns it cannot compile; the save-time check would raise inside the
      # publish transaction and roll the whole import back.
      return [ nil, true ] if Rule::SafeRegex.error_for(pattern)

      [ { "condition_type" => type, "operator" => "matches_regex", "value" => pattern }, false ]
    when Group
      compiled = node.children.map { |child| compile_node(child) }
      children = compiled.map(&:first).compact
      lossy = compiled.any? { |condition, lost| condition.nil? || lost }
      return [ nil, true ] if children.empty?
      return [ children.first, lossy ] if children.size == 1

      # Sure has one level of compound only, so a nested group is hoisted below.
      # That is equivalent only while the operators agree: `A OR (B AND C)`
      # flattened to `A OR B OR C` also matches a booking that has just B.
      mismatched = children.any? do |child|
        child["condition_type"] == "compound" && child["operator"] != node.operator
      end

      [ { "condition_type" => "compound", "operator" => node.operator, "sub_conditions" => children }, lossy || mismatched ]
    end
  end

  # `name:` is MoneyMoney's payee field, while Sure keeps the payee first in the
  # entry's name ("Corner Shop - Rent"). Matching the whole name would make
  # name:"Rent" fire on that booking and stop later rules, so a payee pattern is
  # anchored where the payee is: at the start of the name.
  def payee_pattern(literal)
    text = literal.to_s
    # A leading placeholder says "somewhere before this in the payee", which an
    # anchored pattern cannot express; the general word pattern is the closest
    # answer left.
    return token_pattern(literal) if text.start_with?("*")

    trailing = text.end_with?("*")
    core = text.sub(/\A\*+/, "").sub(/\*+\z/, "")
    return nil if core.empty?

    words = core.split(/[[:space:]]+/).reject(&:empty?)
    return nil if words.empty?

    body = words.map { |word| escape_word(word) }.join("[[:space:]]+")
    suffix = trailing ? "" : "($|[[:space:]])"

    "^#{body}#{suffix}"
  end

  # A regex the source wrote for the payee is anchored the same way: it has to
  # match the payee the name starts with, not the purpose that follows it.
  def payee_regex(pattern)
    "^(?:#{pattern})($|[[:space:]])"
  end

  # The pattern for one literal: a word, a word group, with `*`/`?` placeholders.
  # Returns nil when the literal is only wildcards (matches everything), which
  # Sure cannot express because every operator requires a value.
  def token_pattern(literal)
    text = literal.to_s
    leading = text.start_with?("*")
    trailing = text.end_with?("*")
    core = text.sub(/\A\*+/, "").sub(/\*+\z/, "")
    return nil if core.empty?

    words = core.split(/[[:space:]]+/).reject(&:empty?)
    return nil if words.empty?

    body = words.map { |word| escape_word(word) }.join("[[:space:]]+")
    prefix = leading ? "" : "(^|[[:space:]])"
    suffix = trailing ? "" : "($|[[:space:]])"

    "#{prefix}#{body}#{suffix}"
  end

  # Escapes regex metacharacters except the two MoneyMoney placeholders, then
  # folds the German digraphs MoneyMoney folds before matching: its own tip says
  # umlauts are replaced by ae/oe/ue (and ß by ss), so "Baeckerei" has to match
  # "Bäckerei" and the other way round. Sure's regex compares the stored text, so
  # the pattern carries both spellings.
  DIGRAPHS = {
    "ae" => "ä", "oe" => "ö", "ue" => "ü", "ss" => "ß"
  }.freeze

  # The other direction: a term written with an umlaut has to find the folded
  # spelling too ("Bäckerei" ↔ "Baeckerei").
  UMLAUTS = DIGRAPHS.invert.freeze

  def escape_word(word)
    escaped = word.gsub(/[.\\+^$(){}\[\]|]/) { |character| "\\#{character}" }
    fold_digraphs(escaped.gsub("?", ".").gsub("*", ".*"))
  end

  # Replaces each ae/oe/ue/ss pair with an alternation of the two spellings,
  # without rescanning what it inserted.
  def fold_digraphs(text)
    result = +""
    index = 0
    while index < text.length
      pair = text[index, 2]
      char = text[index]
      if DIGRAPHS[pair]
        result << "(?:#{pair}|#{DIGRAPHS[pair]})"
        index += 2
      elsif UMLAUTS[char]
        result << "(?:#{char}|#{UMLAUTS[char]})"
        index += 1
      else
        result << char
        index += 1
      end
    end
    result
  end

  # Sure allows a compound whose children are leaves only. MoneyMoney's grammar
  # permits nesting (`A AND (B OR C)`), which has no equivalent, so a nested
  # child's own children are hoisted into the parent instead of being dropped.
  # Callers compare compound_depth to report how many rules that affected.
  def normalise(node)
    return nil if node.nil?
    return node unless node["condition_type"] == "compound"

    children = Array(node["sub_conditions"]).filter_map { |child| normalise(child) }
    children = children.flat_map do |child|
      child["condition_type"] == "compound" ? Array(child["sub_conditions"]) : [ child ]
    end

    return nil if children.empty?
    return children.first if children.size == 1

    node.merge("sub_conditions" => children)
  end

  # 1 for a flat compound, 2+ when MoneyMoney nested one.
  def compound_depth(node)
    return 0 unless node.is_a?(Hash) && node["condition_type"] == "compound"

    1 + Array(node["sub_conditions"]).map { |child| compound_depth(child) }.max.to_i
  end

  # Whether the raw expression nests a compound, i.e. whether normalise() had to
  # change its shape. Reported so the loss is visible.
  def nested_compound?(expression)
    count_groups(parse(expression)) > 1
  rescue SyntaxError, StandardError
    false
  end

  def count_groups(node)
    case node
    when Group then node.children.map { |child| count_groups(child) }.max.to_i + 1
    when Negation then count_groups(node.child)
    else 0
    end
  end

  def tokenize(expression)
    tokens = []
    index = 0

    while index < expression.length
      character = expression[index]

      case character
      when /\s/
        index += 1
      when "#"
        newline = expression.index("\n", index)
        index = newline ? newline + 1 : expression.length
      when "(", ")"
        tokens << [ character == "(" ? :lparen : :rparen, character ]
        index += 1
      when '"'
        value, index = read_quoted(expression, index)
        tokens << [ :literal, value ]
      when "/"
        pattern, index = read_regex(expression, index)
        tokens << [ :regex, pattern ]
      when "!"
        tokens << [ :not, character ]
        index += 1
      when "<", ">", "=", ":"
        index += 1 # an operator or colon without a field is not a term
      else
        word, index = read_word(expression, index)
        if word.casecmp?("AND")
          tokens << [ :and, word ]
        elsif word.casecmp?("OR")
          tokens << [ :or, word ]
        elsif word.casecmp?("NOT")
          tokens << [ :not, word ]
        elsif COMPARISON_FIELDS.include?(word) && comparison_operator_at?(expression, index)
          index = read_comparison(expression, index)
          tokens << [ :operand, word ]
        elsif expression[index] == ":"
          index += 1
          if KNOWN_FIELDS.include?(word)
            tokens << [ :field, word ]
          else
            # An out-of-grammar qualifier such as foo:"bar": dropped and counted,
            # never scanned as a word and never left to loop on the colon.
            tokens << [ :unknown_field, word ]
            index = skip_operand(expression, index)
          end
        elsif word == "-"
          tokens << [ :not, word ]
        else
          tokens << [ :literal, word ]
        end
      end
    end

    tokens
  end

  def read_quoted(expression, index)
    value = +""
    index += 1

    while index < expression.length
      character = expression[index]
      if character == "\\" && index + 1 < expression.length
        value << expression[index + 1]
        index += 2
      elsif character == '"'
        return [ value, index + 1 ]
      else
        value << character
        index += 1
      end
    end

    raise SyntaxError, "unterminated quoted literal"
  end

  # `/GA NR[0-9]{8}/` — everything between the slashes is the pattern, so an
  # escaped slash stays part of it. A backslash and the character after it are
  # consumed as a pair: `/INV\/2026/` ends at the second slash, and `/GA\s+NR/`
  # keeps its `\s`.
  def read_regex(expression, index)
    value = +""
    index += 1

    while index < expression.length
      character = expression[index]
      if character == "\\" && index + 1 < expression.length
        value << character << expression[index + 1]
        index += 2
      elsif character == "/"
        return [ value, index + 1 ]
      else
        value << character
        index += 1
      end
    end

    raise SyntaxError, "unterminated regular expression"
  end

  def read_word(expression, index)
    start = index
    index += 1 while index < expression.length && expression[index] !~ /[\s()":!<>=]/

    [ expression[start...index], index ]
  end

  def comparison_operator_at?(expression, index)
    COMPARISON_OPERATORS.any? { |operator| expression[index, operator.length] == operator }
  end

  # Consumes `amount<1` (or `amount=100`) up to the next delimiter.
  def read_comparison(expression, index)
    index += 1 while index < expression.length && expression[index] !~ /[\s()]/
    index
  end

  # Skips the value after an unknown qualifier, so it is not scanned as a word.
  def skip_operand(expression, index)
    if expression[index] == '"'
      _value, index = read_quoted(expression, index)
    else
      index += 1 while index < expression.length && expression[index] !~ /[\s()]/
    end
    index
  end

  # Qualifiers outside the documented grammar, so the caller can report them.
  def unknown_fields(expression)
    tokenize(expression.to_s).select { |token| token.first == :unknown_field }.map(&:last).uniq
  end

  # Comparison operands a rule uses, so the caller can report the loss.
  def unsupported_operands(expression)
    tokenize(expression.to_s).count { |token| token.first == :operand }
  end

  # Recursive-descent parser producing the AST above.
  class Parser
    def initialize(tokens)
      @tokens = tokens
      @index = 0
    end

    def parse_expression = parse_or

    def eof? = @index >= @tokens.size

    def peek = @tokens[@index]

    private
      def parse_or
        terms = [ parse_and ]
        while peek&.first == :or
          consume
          terms << parse_and
        end

        group("or", terms)
      end

      def parse_and
        terms = [ parse_unary ]
        while peek&.first == :and
          consume
          terms << parse_unary
        end

        group("and", terms)
      end

      def parse_unary
        if peek&.first == :not
          consume
          Negation.new(child: parse_unary)
        else
          parse_primary
        end
      end

      def parse_primary
        token = peek
        raise SyntaxError, "unexpected end of expression" if token.nil?

        case token.first
        when :lparen
          consume
          inner = parse_or
          raise SyntaxError, "expected )" unless peek&.first == :rparen
          consume
          inner
        when :field
          consume
          kind, value = expect_value
          kind == :regex ? Regex.new(field: token.last, pattern: value) : Term.new(field: token.last, literal: value)
        when :regex
          consume
          Regex.new(field: nil, pattern: token.last)
        when :operand, :unknown_field
          consume
          Operand.new(literal: token.last)
        when :literal
          consume
          Term.new(field: nil, literal: token.last)
        else
          raise SyntaxError, "unexpected #{token.last.inspect}"
        end
      end

      def expect_value
        token = peek
        unless token && %i[literal regex].include?(token.first)
          raise SyntaxError, "expected a value after the field name"
        end

        consume
        [ token.first, token.last ]
      end

      def consume
        @index += 1
      end

      def group(operator, nodes)
        nodes = nodes.compact
        return nil if nodes.empty?
        return nodes.first if nodes.size == 1

        Group.new(operator: operator, children: nodes)
      end
  end
end
