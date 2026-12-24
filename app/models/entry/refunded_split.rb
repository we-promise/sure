# Splitting a purchase that has confirmed refunds. The split dialog says which
# part each refund moves to, or that it is unlinked; a part must stay at least
# as large as the refunds it takes (Refund#refund_fits_purchase). Other split
# paths (rules, the API, the assistant) still refuse a refunded purchase,
# since nobody is there to say where its refunds go. A linked refund itself is
# never split. See docs/llm-guides/refunds.md.
module Entry::RefundedSplit
  extend ActiveSupport::Concern

  # Splits a refunded purchase. `refund_parts` maps each confirmed refund's
  # transaction id to the index of the part it moves to, or "unlink". Returns
  # false when the entry stopped being splittable; raises RecordInvalid when a
  # refund has no part or doesn't fit its part, and nothing is saved.
  def split_refunded_once!(splits, refund_parts:)
    self.class.transaction do
      lock_split_refund_legs!
      with_split_lock do |txn|
        next false if txn.nil? || split_parent? || excluded? || txn.transfer? || txn.pending? || txn.refund_as_inflow.present?
        next false unless split_refunds_writable?

        split_moving_refunds!(txn, splits, refund_parts)
        true
      end
    end
  end

  # Edits a split whose parts may carry refunds: the refunds go back to the
  # parent, then to the parts `refund_parts` names. Returns false when the
  # entry is no longer a split parent.
  def resplit_refunded!(splits, refund_parts:)
    self.class.transaction do
      lock_split_refund_legs!
      with_split_lock do |txn|
        next false unless split_parent?

        unsplit!(keep_refunds: true)
        split_moving_refunds!(txn, splits, refund_parts)
        true
      end
    end
  end

  # Whether the user can write to the account of every refund of this purchase
  # or of its parts. A split moves or removes their links, which by hand needs
  # write access on both sides (RefundsController). Checked again once the rows
  # are locked, so a refund linked in the meantime counts too.
  def split_refunds_writable?
    ids = [ entryable_id, *child_entries.where(entryable_type: "Transaction").pluck(:entryable_id) ]
    refund_ids = Refund.where(outflow_transaction_id: ids).select(:inflow_transaction_id)
    Refund.accounts_writable?(Entry.where(entryable_type: "Transaction", entryable_id: refund_ids).pluck(:account_id))
  end

  # The part each refund of this split purchase is on, as an index into
  # `children` (the parts in the order the dialog lists them).
  def refund_part_indexes(children)
    part_index = children.each_with_index.to_h { |child, index| [ child.entryable_id, index ] }
    Refund.confirmed.where(outflow_transaction_id: part_index.keys)
      .pluck(:inflow_transaction_id, :outflow_transaction_id)
      .to_h { |refund_id, part_id| [ refund_id, part_index[part_id] ] }
  end

  private
    # Locks the purchase, its parts and their refunds in one id-ordered pass,
    # before the split lock takes the purchase again, so a split takes rows in
    # the order every other refund path does (Refund.lock_legs). The parts'
    # transfers go first, as in refuse_while_split_part_transferred!. The links
    # go last, still before the entries: an unlink holds its link's row while
    # it touches the entries, so taking the links later could wait in a cycle.
    def lock_split_refund_legs!
      ids = [ entryable_id, *child_entries.where(entryable_type: "Transaction").pluck(:entryable_id) ]
      lock_transfers_on(ids)
      Refund.lock_legs(*ids, *Refund.where(outflow_transaction_id: ids).pluck(:inflow_transaction_id))
      Refund.where(outflow_transaction_id: ids).order(:id).lock.pluck(:id)
    end

    def split_moving_refunds!(txn, splits, refund_parts)
      links = Refund.confirmed.where(outflow_transaction_id: txn.id).order(:id).to_a
      refund_parts = (refund_parts || {}).to_h.transform_keys(&:to_s)

      # A part must be a purchase to carry refunds, and unsplitting later
      # relies on every part being positive (Entry#unsplit!).
      if links.any? && splits.any? { |split| split[:amount].to_d <= 0 }
        errors.add(:base, :refund_part_not_positive)
        raise ActiveRecord::RecordInvalid, self
      end

      links.each do |link|
        choice = refund_parts[link.inflow_transaction_id.to_s].to_s
        next if choice == "unlink" || (choice.match?(/\A\d+\z/) && choice.to_i < splits.size)

        errors.add(:base, :refund_part_missing)
        raise ActiveRecord::RecordInvalid, self
      end

      # A pending suggestion on the purchase is for a transaction that no longer exists as such.
      Refund.pending.where(outflow_transaction_id: txn.id).destroy_all
      children = split!(splits)

      links.each do |link|
        choice = refund_parts[link.inflow_transaction_id.to_s].to_s
        next unlink_from_split!(link, children) if choice == "unlink"

        link.moving_to_part = true
        link.update!(outflow_transaction: children[choice.to_i].entryable)
        link.copy_purchase_category
      end
    end

    # Unlinks like Refund#reject!, and turns the new parts down too: they are
    # what a suggestion would now offer the refund again.
    def unlink_from_split!(link, children)
      children.each do |child|
        RejectedRefund.find_or_create_by!(inflow_transaction_id: link.inflow_transaction_id, outflow_transaction_id: child.entryable_id)
      end
      link.reject!
    end
end
