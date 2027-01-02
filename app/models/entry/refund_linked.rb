# What an entry does for the refund links on its transaction (see Refund).
# A link's rules run when it is made, not on later saves, so an edit or a
# sync is never refused here: it either keeps the link or, when the link has
# lost its meaning, drops it.
module Entry::RefundLinked
  extend ActiveSupport::Concern

  included do
    # A sign flip can break a refund link. The transaction row is locked before
    # the entry's own update, in the order every refund path takes (transaction,
    # then entry), so the cleanup after the save waits for no one.
    before_save -> { Refund.lock_legs(entryable_id) }, if: :amount_sign_changing?
    after_save -> { entryable.release_refunds_after_sign_change!(*saved_change_to_amount) }, if: -> { transaction? && saved_change_to_amount? }
  end

  private
    def amount_sign_changing?
      transaction? && persisted? && will_save_change_to_amount? && amount_in_database && amount &&
        (amount_in_database <=> 0) != (amount <=> 0)
    end

    # Replacing or removing the parts of a split deletes them, and a confirmed
    # refund link on one would go with it unasked, so the user unlinks it
    # first. A pending suggestion just disappears with its part.
    def split_part_refund_linked?
      part_ids = split_part_transaction_ids
      Refund.confirmed.where(inflow_transaction_id: part_ids).or(Refund.confirmed.where(outflow_transaction_id: part_ids)).exists?
    end
end
