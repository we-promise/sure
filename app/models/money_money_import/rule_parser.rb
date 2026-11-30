# Parses MoneyMoney's category rule expressions into Rule::Condition attributes.
#
# MoneyMoney stores one expression per category (`categories.rules`) and its
# only action is "assign this category", so an expression becomes exactly one
# Sure rule with a condition tree and one set_transaction_category action.
#
# Grammar, as observed in the database:
#
#   expression := or
#   or         := and ( "OR" and )*
#   and        := unary ( "AND" unary )*
#   unary      := ( "!" | "-" )? primary
#   primary    := "(" expression ")" | [ field ":" ] quoted | word
#   field      := "name" | "comment" | "local_account"
#
# A bare literal carries no field, so it matches either the payee or the
# purpose; that is emitted as an OR of transaction_name and transaction_details
# rather than guessing one of them.
#
# MoneyMoney uses "*" as its wildcard, while Sure's "like" is an escaped
# substring match (ConditionFilter wraps the value in "%...%" and runs
# sanitize_sql_like, so a "%" in a value is literal). Wildcards are therefore
# translated into starts_with / ends_with / matches_regex instead of "like".
module MoneyMoneyImport::RuleParser
  class SyntaxError < StandardError; end

  FIELD_TO_CONDITION = {
    "name" => "transaction_name",
    "comment" => "transaction_notes"
  }.freeze

  # Fields Sure has no equivalent for. A Sure transaction_account condition is a
  # "select" filter holding a Sure account id (TransactionAccount#type returns
  # "select", whose operators are only =, !=, is_null, is_not_null), so
  # MoneyMoney's bank-account pattern cannot be expressed: a prefix operator
  # would raise UnsupportedOperatorError the moment the rule ran, and the value
  # would not be an account id anyway (Family::DataImporter only maps values for
  # transaction_category, transaction_merchant and transaction_tag).
  UNSUPPORTED_FIELDS = %w[local_account].freeze

  KNOWN_FIELDS = (FIELD_TO_CONDITION.keys + UNSUPPORTED_FIELDS).freeze

  # A bare literal is about the payee or the purpose. The purpose is copied into
  # entries.notes, so it is matched with transaction_notes; transaction_details
  # is NOT usable here because it searches transactions.extra JSONB, which this
  # importer does not populate.
  BARE_FIELDS = %w[transaction_name transaction_notes].freeze

  module_function

  # MoneyMoney stores a disabled rule as a comment: the expression is prefixed
  # with "#". Sure has Rule#active, so a disabled rule is imported inactive
  # rather than dropped or crashing the parser.
  def disabled?(expression)
    expression.to_s.lstrip.start_with?("#")
  end

  # Field names a rule uses that Sure cannot express, so the caller can report
  # how much of a rule was dropped instead of failing silently.
  def unsupported_fields(expression)
    tokenize(expression.to_s)
      .select { |token| token.first == :field && UNSUPPORTED_FIELDS.include?(token.last) }
      .map(&:last)
      .uniq
  end

  # Drops "#" comments so a caller can tell whether a rule still has a body.
  # A rule that is commented out end to end has nothing left to match.
  def strip_comments(expression)
    expression.to_s.each_line.map { |line| line.sub(/#.*\z/, "") }.join
  end

  # Returns an array of Sure condition attribute hashes (the rule's conditions).
  def conditions(expression)
    tokens = tokenize(expression.to_s)
    raise SyntaxError, "empty expression" if tokens.empty?

    parser = Parser.new(tokens)
    tree = parser.parse_expression
    raise SyntaxError, "unexpected #{parser.peek.inspect} after expression" unless parser.eof?

    # A single condition is a Hash; wrapping it in Array() would explode it
    # into key/value pairs, so it is wrapped explicitly. Sure forbids nested
    # compounds (Rule#no_nested_compound_conditions), so the tree is normalised
    # to one level.
    normalised = normalise(tree)
    normalised.nil? ? [] : [ normalised ]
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
    tokens = tokenize(expression.to_s)
    return false if tokens.empty?

    compound_depth(Parser.new(tokens).parse_expression) > 1
  rescue SyntaxError
    false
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
        # Comment to end of line; it comments out the rest of the rule.
        newline = expression.index("\n", index)
        index = newline ? newline + 1 : expression.length
      when "(", ")"
        tokens << [ character == "(" ? :lparen : :rparen, character ]
        index += 1
      when '"'
        value, index = read_quoted(expression, index)
        tokens << [ :literal, value ]
      when "!"
        tokens << [ :not, character ]
        index += 1
      else
        word, index = read_word(expression, index)
        if word.casecmp?("AND")
          tokens << [ :and, word ]
        elsif word.casecmp?("OR")
          tokens << [ :or, word ]
        elsif expression[index] == ":" && KNOWN_FIELDS.include?(word)
          index += 1
          tokens << [ :field, word ]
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

  def read_word(expression, index)
    start = index
    index += 1 while index < expression.length && expression[index] !~ /[\s()":!]/

    [ expression[start...index], index ]
  end

  # Builds one Sure condition per MoneyMoney operand. Returns nil for an operand
  # that cannot be expressed, which combine() drops.
  def condition_for(field, literal)
    return nil if field && UNSUPPORTED_FIELDS.include?(field)

    types = field ? [ FIELD_TO_CONDITION.fetch(field) ] : BARE_FIELDS

    conditions = types.filter_map { |type| match_condition(type, literal) }
    return nil if conditions.empty?
    return conditions.first if conditions.size == 1

    { "condition_type" => "compound", "operator" => "or", "sub_conditions" => conditions }
  end

  def match_condition(condition_type, literal)
    operator, value = operator_for(literal)
    return nil if operator.nil?

    { "condition_type" => condition_type, "operator" => operator, "value" => value }
  end

  # Wildcard handling. "*" only at the edges maps onto the prefix/suffix
  # operators; anything else has to become a regex, because Sure has no glob.
  def operator_for(literal)
    return [ "=", literal ] if !literal.include?("*")

    stripped = literal.gsub(/\*+/, "*")
    leading = stripped.start_with?("*")
    trailing = stripped.end_with?("*")
    core = stripped.delete_prefix("*").delete_suffix("*")

    # A pattern of only wildcards matches everything. Sure requires a value for
    # every operator (Rule::Condition validates presence), so it cannot be
    # expressed; nil drops the operand and the converter counts it.
    return [ nil, nil ] if core.empty?

    if leading && trailing
      [ "like", core ]
    elsif trailing
      [ "starts_with", core ]
    elsif leading
      [ "ends_with", core ]
    else
      [ "matches_regex", "#{Regexp.escape(core).gsub("\\*", ".*")}" ]
    end
  end

  # Recursive-descent parser over the token list.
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

        combine("or", terms)
      end

      def parse_and
        terms = [ parse_unary ]
        while peek&.first == :and
          consume
          terms << parse_unary
        end

        combine("and", terms)
      end

      def parse_unary
        if peek&.first == :not
          consume
          negate(parse_unary)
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
          literal = expect_literal
          MoneyMoneyImport::RuleParser.condition_for(token.last, literal)
        when :literal
          consume
          MoneyMoneyImport::RuleParser.condition_for(nil, token.last)
        else
          raise SyntaxError, "unexpected #{token.last.inspect}"
        end
      end

      def expect_literal
        token = peek
        raise SyntaxError, "expected a value after the field name" unless token&.first == :literal

        consume
        token.last
      end

      def consume
        @index += 1
      end

      def combine(operator, terms)
        terms = terms.compact
        return nil if terms.empty?
        return terms.first if terms.size == 1

        { "condition_type" => "compound", "operator" => operator, "sub_conditions" => terms }
      end

      # Sure has no NOT group; a negated operand becomes the opposite operator.
      def negate(node)
        return nil if node.nil?

        if node["condition_type"] == "compound"
          # De Morgan: negation is only expressible per operand, so invert the
          # combined operator and every child.
          node.merge(
            "operator" => node["operator"] == "and" ? "or" : "and",
            "sub_conditions" => node["sub_conditions"].map { |child| negate(child) }
          )
        else
          node.merge("operator" => opposite_operator(node["operator"]))
        end
      end

      def opposite_operator(operator)
        { "like" => "not_like", "not_like" => "like",
          "=" => "!=", "!=" => "=",
          "starts_with" => "not_like", "ends_with" => "not_like" }.fetch(operator, "!=")
      end
  end
end
