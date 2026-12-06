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
    # Refunds and purchases with linked refunds cannot become transfer legs
    # (Transfer#transfer_has_no_refunds); skip them so the rest of the rule
    # still applies instead of aborting on the first such match.
    scope = scope
      .where.not(transactions: { kind: "refund" })
      .where("NOT EXISTS (SELECT 1 FROM transactions linked_refunds WHERE linked_refunds.refund_of_id = transactions.id)")
    # Checked once per run, not per transaction.
    reconcile_pledges = target_account.linked_to_goal?

    count_modified_resources(scope) do |txn|
      entry = txn.entry
      unless txn.transfer?
        transfer = build_transfer(target_account, entry)
        begin
          Transfer.transaction do
            transfer.save!
            transfer.confirm!
          end
        rescue ActiveRecord::RecordInvalid => e
          # A transaction classified as refund (or a purchase with a linked
          # refund) racing in after the scope filter can't become a transfer
          # leg; skip it per-transaction instead of aborting remaining matches.
          raise unless e.record.errors.of_kind?(:base, :refund_links_present)
          next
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
