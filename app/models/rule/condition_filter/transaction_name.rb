class Rule::ConditionFilter::TransactionName < Rule::ConditionFilter
  PROVENANCE_AWARE_OPERATORS = %w[= !=].freeze

  # The name lives on entries, so the join has to exist before apply runs.
  #
  # @param scope [ActiveRecord::Relation] transactions the rule runs against
  # @return [ActiveRecord::Relation] the scope joined to entries
  def prepare(scope)
    scope.with_entry
  end

  # @param scope [ActiveRecord::Relation] the prepared scope
  # @param operator [String] one of the text operators this filter offers
  # @param value [String] the value the user wrote in the rule
  # @return [ActiveRecord::Relation] the scope narrowed to matching rows
  def apply(scope, operator, value)
    unless PROVENANCE_AWARE_OPERATORS.include?(operator)
      return scope.where(build_sanitized_where_condition("entries.name", operator, value))
    end

    scope.where(plaid_aware_name_condition(operator, value))
  end

  private
    # Legacy Plaid entries can contain a merchant and its bank description.
    # Rebuild that exact name to preserve existing rules without matching prefixes.
    def plaid_aware_name_condition(operator, value)
      normalized_value = normalize_value(value)
      field = normalize_field("entries.name")
      # Normalized on both sides so stored whitespace matches the collapsed name.
      composed = normalize_field("(? || ? || (transactions.extra -> 'plaid' ->> 'original_description'))")

      match = "COALESCE(#{field} = ? OR (entries.source = ? AND #{field} = #{composed}), FALSE)"

      ActiveRecord::Base.sanitize_sql_for_conditions([
        operator == "=" ? match : "NOT (#{match})",
        normalized_value,
        "plaid",
        normalized_value,
        " - "
      ])
    end
end
