# What an entry does for the refund links on its transaction (see Refund).
# A link's rules run when it is made, not on later saves, so an edit or a
# sync is never refused here: it either keeps the link or, when the link has
# lost its meaning, drops it.
module Entry::RefundLinked
  extend ActiveSupport::Concern

  # SQL: the entry's transaction is a refund. A split goes by its parts, all of
  # which must be refunds: its own row can say otherwise once the parts were
  # marked or unmarked one by one.
  MONEY_BACK_SQL = <<~SQL.squish.freeze
    (
      EXISTS (
        SELECT 1 FROM transactions own
        WHERE entries.entryable_type = 'Transaction' AND own.id = entries.entryable_id AND own.kind = 'refund'
          AND NOT EXISTS (SELECT 1 FROM entries children WHERE children.parent_entry_id = entries.id)
      ) OR EXISTS (
        SELECT 1 FROM entries parts JOIN transactions part ON part.id = parts.entryable_id AND parts.entryable_type = 'Transaction'
        WHERE parts.parent_entry_id = entries.id HAVING BOOL_AND(part.kind = 'refund')
      )
    )
  SQL

  included do
    # Money coming back is neither a source of income nor a payment. A split
    # with other parts stays in.
    scope :excluding_refunds, -> { where("NOT #{MONEY_BACK_SQL}") }

    # A sign flip can break a refund link. The transaction row is locked before
    # the entry's own update, in the order every refund path takes (transaction,
    # then entry), so the cleanup after the save waits for no one.
    before_save -> { Refund.lock_legs(entryable_id) }, if: :amount_sign_changing?
    after_save -> { entryable.release_refunds_after_sign_change!(*saved_change_to_amount) }, if: -> { transaction? && saved_change_to_amount? }
  end

  private
    # Editing a split makes its parts anew, and each part can be a refund on
    # its own. A row keeps the kind of the part it stands for: the one
    # `part_id` names, else one with its name and amount that no other row
    # stands for. A new row takes the kind the parts share, else the parent's.
    def splits_keeping_refund_kinds(splits)
      parts = child_entries.where(entryable_type: "Transaction").in_split_order.includes(:entryable).to_a
      kinds = [ entryable, *parts.map(&:entryable) ].map(&:kind).uniq
      return splits unless kinds.include?("refund")

      part_kinds = parts.map { |part| part.entryable.kind }.uniq
      # Each part stands for one row. The ids go first, so a part a later row
      # names isn't taken by an equal one.
      take = ->(&matches) { parts.index(&matches)&.then { |index| parts.delete_at(index) } }
      named = splits.map { |split| take.call { |part| part.id == split[:part_id] } }
      splits.zip(named).map do |split, part|
        part ||= take.call { |candidate| candidate.name == split[:name] && candidate.amount == split[:amount].to_d }
        kind = part ? part.entryable.kind : (part_kinds.one? ? part_kinds.first : entryable.kind)
        kind = "standard" if kind == "refund" && !split[:amount].to_d.negative?
        split.merge(kind: kind)
      end
    end

    def amount_sign_changing?
      transaction? && persisted? && will_save_change_to_amount? && amount_in_database && amount &&
        (amount_in_database <=> 0) != (amount <=> 0)
    end

    # Replacing or removing the parts of a split deletes them, and a confirmed
    # refund link on one would go with it unasked, so the user unlinks it
    # first. A pending suggestion just disappears with its part. Without
    # `include_purchases`, only a part that is itself a linked refund counts:
    # the refunds of a part that is a purchase are being moved, not dropped
    # (Entry::RefundedSplit).
    def split_part_refund_linked?(include_purchases: true)
      part_ids = split_part_transaction_ids
      links = Refund.confirmed.where(inflow_transaction_id: part_ids)
      links = links.or(Refund.confirmed.where(outflow_transaction_id: part_ids)) if include_purchases
      links.exists?
    end
end
