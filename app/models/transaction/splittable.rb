module Transaction::Splittable
  extend ActiveSupport::Concern

  def splittable?
    !transfer? && !entry.split_child? && !entry.split_parent? && !pending? && !entry.excluded? && !matched_transfer_fee?
  end

  # Why #splittable? is false, worded for API and assistant callers.
  def not_splittable_reason
    return "Transaction is part of a transfer" if transfer? || matched_transfer_fee?
    return "Transaction is already split" if entry.split_parent?
    return "Transaction is pending" if pending?
    return "Transaction is excluded" if entry.excluded?

    "Transaction is not splittable"
  end
end
