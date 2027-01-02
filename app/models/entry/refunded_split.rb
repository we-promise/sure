# Splitting a purchase that has confirmed refunds. The split dialog, or the
# assistant's split_transaction tool, says which part each refund moves to, or
# that it is unlinked; a part must stay at least as large as the refunds it
# takes (Refund#refund_fits_purchase). Other split paths (rules, the API) still
# refuse a refunded purchase, since they don't say where its refunds go. A
# linked refund itself is never split. See docs/llm-guides/refunds.md.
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

        splits = splits_keeping_refund_kinds(splits_keeping_part_details(splits))
        unsplit!(keep_refunds: true, copy_category: false)
        split_moving_refunds!(txn, splits, refund_parts)
        true
      end
    end
  end

  # Whether the user can write to the account of every refund of this purchase
  # or of its parts. A split moves or removes their links, which by hand needs
  # write access on both sides (RefundsController). Checked again once the rows
  # are locked, so a refund linked in the meantime counts too. A suggestion has
  # no say: it goes with its part.
  def split_refunds_writable?
    ids = [ entryable_id, *child_entries.where(entryable_type: "Transaction").pluck(:entryable_id) ]
    refund_ids = Refund.confirmed.where(outflow_transaction_id: ids).select(:inflow_transaction_id)
    Refund.accounts_writable?(Entry.where(entryable_type: "Transaction", entryable_id: refund_ids).pluck(:account_id))
  end

  # Whether this is what remains of a refund that was split to link a part of
  # it (Refund.link_fitting_part!), so the rest can be linked too.
  def rest_of_linked_refund?
    return false unless split_child? && amount.negative?

    siblings = self.class.where(parent_entry_id: parent_entry_id, entryable_type: "Transaction").where.not(id: id)
    Refund.confirmed.where(inflow_transaction_id: siblings.select(:entryable_id)).exists?
  end

  # The part each refund of this split purchase is on, as an index into
  # `children` (the parts in the order the dialog lists them).
  def refund_part_indexes(children)
    part_index = children.each_with_index.to_h { |child, index| [ child.entryable_id, index ] }
    Refund.confirmed.where(outflow_transaction_id: part_index.keys)
      .pluck(:inflow_transaction_id, :outflow_transaction_id)
      .to_h { |refund_id, part_id| [ refund_id, part_index[part_id] ] }
  end

  # Splits `amount` (with this entry's sign) off this unlinked refund as a part
  # of its own and returns `[part, rest]`, or nil when it can't be split. The
  # other part keeps the rest. Both keep the name, category, merchant, tags, notes
  # and reconciled status.
  # A split part gets a sibling under the same parent instead of being split
  # again, so splits never nest.
  def split_off_refund_part(amount)
    return unless transaction? && amount.abs < self.amount.abs && (amount <=> 0) == (self.amount <=> 0)

    copy = { name: name, notes: notes, category_id: entryable.category_id, merchant_id: entryable.merchant_id, tag_ids: entryable.tag_ids, reconciled_status: reconciled_status }
    if split_child?
      split_off_sibling(amount, copy)
    elsif split_once!([ copy.merge(amount: amount), copy.merge(amount: self.amount - amount) ])
      parts = child_entries.to_a
      part = parts.find { |child| child.amount == amount }
      [ part, (parts - [ part ]).first ]
    end
  end

  private
    # The dialog has no fields for a part's notes, reconciled status or whether
    # it is excluded, so a row that names its part (`part_id`) and leaves them
    # out keeps the part's own. Without this, an edit to one part would clear another's notes
    # and count spending again that the user left out of the reports.
    # An edit makes every part anew, so a named part that is gone means the split
    # changed after the dialog was opened: refused, as its details are unknown.
    def splits_keeping_part_details(splits)
      named = splits.filter_map { |split| split[:part_id].presence }.uniq
      parts = child_entries.where(id: named).index_by(&:id)
      if parts.size < named.size
        errors.add(:base, :split_changed)
        raise ActiveRecord::RecordInvalid, self
      end

      splits.map do |split|
        part = parts[split[:part_id]]
        part ? split.merge(part.slice(:notes, :excluded, :reconciled_status).symbolize_keys) { |_key, given, kept| given.nil? ? kept : given } : split
      end
    end

    # Gives this split part `amount` and a new sibling the rest, under the
    # parent's split lock (transaction row, then entry, as with_split_lock).
    # Returns `[self, sibling]`.
    def split_off_sibling(amount, copy)
      parent = parent_entry
      self.class.transaction do
        parent.entryable.lock!
        parent.lock!
        lock!
        return if entryable.refund_linked?

        entryable.drop_refund_suggestions!
        rest = self.amount - amount
        update!(amount: amount)
        sibling = parent.child_entries.create!(
          account: account, date: date, name: copy[:name], amount: rest, currency: currency, notes: copy[:notes],
          import: import, import_locked: import_locked, excluded: excluded, reconciled_status: copy[:reconciled_status],
          entryable: Transaction.new(
            **copy.slice(:category_id, :merchant_id, :tag_ids),
            kind: entryable.kind, investment_activity_label: entryable.investment_activity_label
          )
        )
        [ self, sibling ]
      end
    end

    # Locks the purchase, its parts and their refunds in one id-ordered pass,
    # before the split lock takes the purchase again, so a split takes rows in
    # the order every other refund path does (Refund.lock_legs). The parts'
    # transfers go first, as in refuse_while_split_part_transferred!, and a
    # parent goes before its parts, as in with_split_lock and
    # Refund.link_fitting_part!. The links go last, still before the entries: an
    # unlink holds its link's row while it touches the entries, so taking the
    # links later could wait in a cycle.
    def lock_split_refund_legs!
      ids = [ entryable_id, *child_entries.where(entryable_type: "Transaction").pluck(:entryable_id) ]
      lock_transfers_on(ids)
      Refund.lock_legs(entryable_id) if ids.many?
      Refund.lock_legs(*ids, *Refund.where(outflow_transaction_id: ids).pluck(:inflow_transaction_id))
      Refund.where(outflow_transaction_id: ids).order(:id).lock.pluck(:id)
    end

    def split_moving_refunds!(txn, splits, refund_parts)
      links = Refund.confirmed.where(outflow_transaction_id: txn.id).order(:id).to_a
      refund_parts = (refund_parts || {}).to_h.transform_keys(&:to_s)

      # A part must be a purchase to carry refunds, and unsplitting later
      # relies on every part being positive (Entry#unsplit!). With every refund
      # unlinked, no part carries one.
      kept = links.reject { |link| refund_parts[link.inflow_transaction_id.to_s].to_s == "unlink" }
      if kept.any? && splits.any? { |split| split[:amount].to_d <= 0 }
        errors.add(:base, :refund_part_not_positive)
        raise ActiveRecord::RecordInvalid, self
      end

      links.each do |link|
        choice = refund_parts[link.inflow_transaction_id.to_s].to_s
        next if choice == "unlink" || (choice.match?(/\A\d+\z/) && choice.to_i < splits.size)

        errors.add(:base, :refund_part_missing)
        raise ActiveRecord::RecordInvalid, self
      end

      # The cap holds for a refund in the purchase's currency; one in another may
      # go over on the rate alone. Those go last, so the order the links were
      # made in never decides whether the split is refused.
      same_currency = Entry.where(entryable_type: "Transaction", entryable_id: links.map(&:inflow_transaction_id), currency: currency).pluck(:entryable_id).to_set
      links = links.partition { |link| same_currency.include?(link.inflow_transaction_id) }.flatten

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

    # Moves the parts' confirmed refund links to the parent, without the link
    # checks: the parent is still excluded and a split parent at this point. The
    # refunds take the parent's category, as a link does, unless `copy_category`
    # is false: an edit of the split then moves each on to a part, or unlinks it
    # with the category it had. A pending suggestion
    # goes with its part, as in every other split change. A parent that is not
    # money going out can't be a purchase, so its parts' refunds are unlinked
    # first.
    def move_part_refunds_to_parent!(copy_category: true)
      ids = Refund.confirmed.where(outflow_transaction_id: split_part_transaction_ids).pluck(:id)
      return if ids.empty?

      unless amount.positive?
        errors.add(:base, :refunds_on_parts_of_income)
        raise ActiveRecord::RecordInvalid, self
      end

      Refund.where(id: ids).update_all(outflow_transaction_id: entryable_id, updated_at: Time.current)
      Refund.where(id: ids).includes(:inflow_transaction).find_each(&:copy_purchase_category) if copy_category
      Entry.where(entryable_type: "Transaction", entryable_id: Refund.where(id: ids).select(:inflow_transaction_id)).touch_all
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
