class Rule::ActionExecutor::ExcludeTransaction < Rule::ActionExecutor
  def label
    "Exclude from budgeting and reports"
  end

  def claimed_attributes
    [ :excluded ]
  end

  def execute(transaction_scope, value: nil, ignore_attribute_locks: false, rule_run: nil, &on_modified)
    scope = transaction_scope.with_entry

    unless ignore_attribute_locks
      # Filter by entry's locked_attributes, not transaction's
      # Since excluded is on Entry, not Transaction, we need to check entries.locked_attributes
      scope = scope.where.not(
        Arel.sql("entries.locked_attributes ? 'excluded'")
      )
    end

    count_modified_resources(scope, on_modified:) do |txn|
      next false if txn.entry&.excluded? # no entry: deleted, so with_lock raises

      # Both rows are locked and reloaded, transaction first like a merge, so an
      # exclusion or lock the user saved since the load survives.
      # enrich_attribute returns true if the entry was actually modified, false otherwise
      txn.with_lock do
        txn.entry.lock!.enrich_attribute(:excluded, true, source: "rule", ignore_locks: ignore_attribute_locks)
      end
    rescue ActiveRecord::RecordNotFound
      false # deleted since the load, by a merge for instance
    end
  end
end
