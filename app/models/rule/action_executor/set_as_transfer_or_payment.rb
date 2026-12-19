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

  def execute(transaction_scope, value: nil, ignore_attribute_locks: false, rule_run: nil)
    target_account = family.accounts.find_by_id(value)
    return 0 unless target_account
    scope = transaction_scope.with_entry
    # Checked once per run, not per transaction.
    reconcile_pledges = target_account.linked_to_goal?

    count_modified_resources(scope) do |txn|
      entry = txn.entry
      # A refund link makes the transaction spending; it can't become a transfer.
      unless txn.transfer? || txn.refund_linked?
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
