module Transaction::Splittable
  extend ActiveSupport::Concern

  def splittable?
    !transfer? && !refund_linked? && !entry.split_child? && !entry.split_parent? && !pending? && !entry.excluded?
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
