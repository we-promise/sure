class Rule::ActionExecutor::SetAsTransferOrPayment < Rule::ActionExecutor
  def type
    "select"
  end

  def options
    family.accounts.alphabetically.pluck(:name, :id)
  end

  def claimed_attributes
    [ :transfer ]
  end

  def actionable?(value)
    family.accounts.exists?(id: value)
  end

  def execute(transaction_scope, value: nil, ignore_attribute_locks: false, rule_run: nil, &on_modified)
    target_account = family.accounts.find_by_id(value)
    return 0 unless target_account
    # The links are only a first check, so they load in bulk; the transfer's
    # own validation reads them again under a lock.
    scope = transaction_scope.with_entry.preload(:refund_as_inflow, :refunds_as_outflow)
    # Checked once per run, not per transaction.
    reconcile_pledges = target_account.linked_to_goal?

    count_modified_resources(scope, on_modified:) do |txn|
      entry = txn.entry
      # A refund, linked or not, and a refunded purchase are spending. A rule
      # doesn't turn them into a transfer; matching one by hand still can.
      unless txn.transfer? || txn.refund? || txn.refund_linked?
        transfer = build_transfer(target_account, entry)
        begin
          Transfer.transaction do
            transfer.save!
            transfer.confirm!
          end
        rescue ActiveRecord::RecordInvalid => e
          # Linked as a refund after the check above: skip it, not the rest of the rule.
          next false if e.record.is_a?(Transfer) && e.record.errors.of_kind?(:base, :refund_linked)

          raise
        end

        transfer.sync_account_later
        # An outflow's new counterpart is a deposit on the target account.
        GoalPledge::Reconciler.run_after_commit(transfer.inflow_transaction.entry) if reconcile_pledges && entry.amount.positive?
      end
    end
  end

  private
    def build_transfer(target_account, entry)
      missing_transaction = Transaction.new(
        entry: target_account.entries.build(
          amount: entry.amount * -1,
          currency: entry.currency,
          date: entry.date,
          name: "#{target_account.liability? ? "Payment" : "Transfer"} #{entry.amount.negative? ? "to #{target_account.name}" : "from #{entry.account.name}"}",
          user_modified: true,
        )
      )

      transfer = Transfer.find_or_initialize_by(
        inflow_transaction: entry.amount.positive? ? missing_transaction : entry.transaction,
        outflow_transaction: entry.amount.positive? ? entry.transaction : missing_transaction
      )
      transfer.status = "confirmed"
      transfer
    end
end
