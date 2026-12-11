class Rule::ConditionFilter
  UnsupportedOperatorError = Class.new(StandardError)

  TYPES = [ "text", "number", "select" ]

  # Operators whose value is a pattern, not text. The pattern is bound as given,
  # and matched against the column as stored: collapsing whitespace on either
  # side would change what it matches (a run of spaces, a tab, `^\s`).
  REGEX_OPERATORS = [ "matches_regex" ].freeze

  # Operators that don't require a value (and that the form hides the value field for)
  VALUELESS_OPERATORS = [ "is_null", "is_not_null" ].freeze

  OPERATORS_MAP = {
    "text" => [
      [ :contains, "like" ],
      [ :does_not_contain, "not_like" ],
      [ :starts_with, "starts_with" ],
      [ :ends_with, "ends_with" ],
      [ :matches_regex, "matches_regex" ],
      [ :equal_to, "=" ],
      [ :not_equal_to, "!=" ],
      [ :is_empty, "is_null" ],
      [ :is_not_empty, "is_not_null" ]
    ],
    "number" => [
      [ :greater_than, ">" ],
      [ :greater_or_equal_to, ">=" ],
      [ :less_than, "<" ],
      [ :less_than_or_equal_to, "<=" ],
      [ :is_equal_to, "=" ],
      [ :not_equal_to, "!=" ]
    ],
    "select" => [
      [ :equal_to, "=" ],
      [ :not_equal_to, "!=" ],
      [ :is_empty, "is_null" ],
      [ :is_not_empty, "is_not_null" ]
    ]
  }

  def initialize(rule)
    @rule = rule
  end

  def self.key
    name.demodulize.underscore
  end

  def type
    "text"
  end

  def number_step
    family_currency = Money::Currency.new(family.currency)
    family_currency.step
  end

  def key
    self.class.key
  end

  def label
    key.humanize
  end

  def options
    nil
  end

  # See Rule::ActionExecutor#picker.
  def picker
    nil
  end

  def picker_records
    []
  end

  def operators
    OPERATORS_MAP.dig(type).map { |label_key, operator| [ operator_label(label_key), operator ] }
  end

  # Matchers can prepare the scope with joins by implementing this method
  def prepare(scope)
    scope
  end

  # Applies the condition to the scope
  def apply(scope, operator, value)
    raise NotImplementedError, "Condition #{self.class.name} must implement #apply"
  end

  def as_json
    {
      type: type,
      key: key,
      label: label,
      operators: operators,
      options: options,
      number_step: number_step,
      picker: picker
    }
  end

  private
    attr_reader :rule

    def family
      rule.family
    end

    def operator_label(key)
      I18n.t("rules.condition_filters.operators.#{key}")
    end

    def build_sanitized_where_condition(field, operator, value)
      if VALUELESS_OPERATORS.include?(operator)
        ActiveRecord::Base.sanitize_sql_for_conditions(
          "#{field} #{sanitize_operator(operator)}"
        )
      else
        regex = REGEX_OPERATORS.include?(operator)
        normalized_value = regex ? value.to_s : normalize_value(value)
        normalized_field = regex ? field : normalize_field(field)

        if operator == "starts_with" || operator == "ends_with"
          sanitize_operator(operator)
          like_value = ActiveRecord::Base.sanitize_sql_like(normalized_value)
          like_value = operator == "starts_with" ? "#{like_value}%" : "%#{like_value}"

          ActiveRecord::Base.sanitize_sql_for_conditions([
            "#{normalized_field} ILIKE ?",
            like_value
          ])
        elsif operator == "like" || operator == "not_like"
          sanitized_value = "%#{ActiveRecord::Base.sanitize_sql_like(normalized_value)}%"
          expression = ActiveRecord::Base.sanitize_sql_for_conditions([
            "#{normalized_field} #{sanitize_operator(operator)} ?",
            sanitized_value
          ])

          # "Does not contain" should also match rows where the field is absent (NULL),
          # otherwise NOT ILIKE silently drops them due to SQL's three-valued logic.
          operator == "not_like" ? "(#{expression} OR #{field} IS NULL)" : expression
        else
          ActiveRecord::Base.sanitize_sql_for_conditions([
            "#{normalized_field} #{sanitize_operator(operator)} ?",
            normalized_value
          ])
        end
      end
    end

    def sanitize_operator(operator)
      raise UnsupportedOperatorError, "Unsupported operator: #{operator} for type: #{type}" unless operators.map(&:last).include?(operator)

      case operator
      when "like"
        "ILIKE"
      when "not_like"
        "NOT ILIKE"
      when "matches_regex"
        "~*"
      when "is_null"
        "IS NULL"
      when "is_not_null"
        "IS NOT NULL"
      when "!="
        # IS DISTINCT FROM treats NULL as a regular value, so "not equal to X" also
        # matches rows where the field is NULL. This is intentional for select-type
        # fields (e.g. merchant_id, category_id) where NULL means "not set". For
        # number-type fields (e.g. amount), NULL is impossible at the DB level.
        "IS DISTINCT FROM"
      else
        operator
      end
    end

    def normalize_value(value)
      return value unless type == "text"

      value.to_s.gsub(/\s+/, " ").strip
    end

    def normalize_field(field)
      return field unless type == "text"

      "BTRIM(REGEXP_REPLACE(#{field}, '[[:space:]]+', ' ', 'g'))"
    end
end
