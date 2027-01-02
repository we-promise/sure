class Rule::ActionExecutor::SetTransactionCategory < Rule::ActionExecutor
  def type
    "select"
  end

  def options
    Category::Group.select_options(family.categories, indent: false)
  end

  def picker
    :category
  end

  def picker_records
    family.categories.alphabetically.to_a
  end

  def claimed_attributes
    [ :category_id ]
  end

  def actionable?(value)
    find_category(value).present?
  end

  def execute(transaction_scope, value: nil, ignore_attribute_locks: false, rule_run: nil, &on_modified)
    category = find_category(value)
    return 0 unless category

    scope = transaction_scope

    unless ignore_attribute_locks
      scope = scope.enrichable(:category_id)
    end

    count_modified_resources(scope, on_modified:) do |txn|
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
    # Rule::Runner calls execute and then actionable? (for the claims) on the
    # same executor, which belongs to one rule. Both read the category from the
    # database once, so a category deleted before the rule runs is not applied
    # or claimed, and the claim matches what execute actually did.
    def find_category(value)
      return nil if value.blank?

      @categories_by_value ||= {}
      key = value.to_s
      return @categories_by_value[key] if @categories_by_value.key?(key)

      @categories_by_value[key] = family.categories.find_by_id(value)
    end
end
