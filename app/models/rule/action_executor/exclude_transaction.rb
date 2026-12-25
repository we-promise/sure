class Rule::ActionExecutor::ExcludeTransaction < Rule::ActionExecutor
  def label
    "Exclude from budgeting and reports"
  end

  def claimed_attributes
    [ :excluded ]
  end

  def execute(transaction_scope, value: nil, ignore_attribute_locks: false, rule_run: nil)
    scope = transaction_scope.with_entry

    unless ignore_attribute_locks
      # Filter by entry's locked_attributes, not transaction's
      # Since excluded is on Entry, not Transaction, we need to check entries.locked_attributes
      scope = scope.where.not(
        Arel.sql("entries.locked_attributes ? 'excluded'")
      )
    end

    count_modified_resources(scope) do |txn|
      # enrich_attribute returns true if the entry was actually modified, false otherwise
      modified = txn.entry.enrich_attribute(
        :excluded,
        true,
        source: "rule",
        ignore_locks: ignore_attribute_locks
      )
      # A lock on an included entry is left from an un-exclude; drop it so this rule
      # exclusion is not taken for the user's own (Entry#user_excluded?).
      txn.entry.unlock_attr!(:excluded) if modified && txn.entry.locked?(:excluded)
      modified
    end
  end
end
