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
      next exclude(txn.entry, ignore_attribute_locks) unless txn.entry.locked?(:excluded)

      # A lock on an included entry is left from an un-exclude; drop it so this rule
      # exclusion is not taken for the user's own (Entry#user_excluded?). Both rows are
      # locked and reloaded, transaction first like a merge, so a merge never sees the
      # state in between and locks saved since the load survive.
      txn.with_lock do
        entry = txn.entry.lock!
        exclude(entry, ignore_attribute_locks).tap { |modified| entry.unlock_attr!(:excluded) if modified }
      end
    rescue ActiveRecord::RecordNotFound
      false # deleted since the load, by a merge for instance
    end
  end

  private
    # Returns true if the entry was actually modified, false otherwise
    def exclude(entry, ignore_locks)
      entry.enrich_attribute(:excluded, true, source: "rule", ignore_locks: ignore_locks)
    end
end
