class Rule::ActionExecutor::SetTransactionCategory < Rule::ActionExecutor
  def type
    "select"
  end

  def options
    Category::Group.select_options(family.categories, indent: false)
  end

  def claimed_attributes
    [ :category_id ]
  end

  def actionable?(value)
    find_category(value).present?
  end

  def execute(transaction_scope, value: nil, ignore_attribute_locks: false, rule_run: nil)
    category = find_category(value)
    return 0 unless category

    scope = transaction_scope

    unless ignore_attribute_locks
      scope = scope.enrichable(:category_id)
    end

    count_modified_resources(scope) do |txn|
      # enrich_attribute returns true if the transaction was actually modified, false otherwise
      txn.enrich_attribute(
        :category_id,
        category.id,
        source: "rule",
        ignore_locks: ignore_attribute_locks
      )
    end
  end

  private
    # Rule::Runner preloads the family's categories for all its rules, so the
    # lookup stays in memory there; elsewhere it falls back to one query.
    def find_category(value)
      return nil if value.blank?

      categories = family.categories
      if categories.loaded?
        categories.detect { |category| category.id.to_s == value.to_s }
      else
        categories.find_by_id(value)
      end
    end
end
