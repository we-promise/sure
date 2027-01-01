class Rule::ActionExecutor::SetInvestmentActivityLabel < Rule::ActionExecutor
  def label
    "Set investment activity label"
  end

  def type
    "select"
  end

  def options
    Transaction::ACTIVITY_LABELS.map { |l| [ l, l ] }
  end

  def claimed_attributes
    [ :investment_activity_label ]
  end

  def actionable?(value)
    Transaction::ACTIVITY_LABELS.include?(value)
  end

  def execute(transaction_scope, value: nil, ignore_attribute_locks: false, rule_run: nil, &on_modified)
    return 0 unless Transaction::ACTIVITY_LABELS.include?(value)

    scope = transaction_scope

    unless ignore_attribute_locks
      scope = scope.enrichable(:investment_activity_label)
    end

    count_modified_resources(scope, on_modified:) do |txn|
      modified = txn.enrich_attribute(
        :investment_activity_label,
        value,
        source: "rule",
        ignore_locks: ignore_attribute_locks
      )

      if !modified && txn.persisted? && txn.errors.empty? &&
          txn.investment_activity_label == value &&
          (ignore_attribute_locks || !txn.locked?(:investment_activity_label))
        record_rule_label_provenance(txn, value)
      end

      modified
    end
  end

  private
    # Keep rule ownership visible when a rule assigns the label a row already holds
    # without counting an unchanged row as modified.
    def record_rule_label_provenance(txn, value)
      enrichment = DataEnrichment.find_or_create_by(
        enrichable: txn,
        attribute_name: "investment_activity_label",
        source: "rule"
      )
      enrichment.update(value: value) unless enrichment.value == value
    rescue ActiveRecord::RecordNotUnique
      DataEnrichment.find_by(
        enrichable: txn,
        attribute_name: "investment_activity_label",
        source: "rule"
      )&.update(value: value)
    end
end
