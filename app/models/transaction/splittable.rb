module Transaction::Splittable
  extend ActiveSupport::Concern

  def splittable?
    !transfer? && !refund_linked? && !entry.split_child? && !entry.split_parent? && !pending? && !entry.excluded?
  end

  # The split dialog can also split a purchase with refunds, since it asks
  # which part each refund moves to (Entry#split_refunded_once!). Only for a
  # user who can write to every refund's account, as moving or removing a link
  # needs. A linked refund itself is never split.
  def splittable_by_hand?
    return splittable? if refund_as_inflow.present? || refunds_as_outflow.none?(&:confirmed?)

    !transfer? && !entry.split_child? && !entry.split_parent? && !pending? && !entry.excluded? &&
      entry.split_refunds_writable?
  end

  # Why #splittable? is false, worded for API and assistant callers.
  def not_splittable_reason
    return "Transaction is part of a transfer" if transfer?
    return "Transaction is linked to a refund" if refund_linked?
    return "Transaction is already split" if entry.split_parent?
    return "Transaction is pending" if pending?
    return "Transaction is excluded" if entry.excluded?

    "Transaction is not splittable"
  end
end
