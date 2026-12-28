# frozen_string_literal: true

# The most recent split of the same bill, offered as a starting point for splitting a new charge:
# the same parts, names and categories, with each amount scaled to the new total (a 25/75 split
# stays 25/75 when the bill changes).
#
# "The same bill" is a split charge in the same direction and currency with the same merchant. The
# name decides only when one of the two has no merchant.
class Entry::PreviousSplit
  # `scope` limits the lookup to entries the user may see.
  def self.for(entry, scope:)
    return if entry.amount.zero?

    candidates = scope.split_parents
      .where(entryable_type: "Transaction", currency: entry.currency)
      .where.not(id: entry.id)
      .where(entry.amount.negative? ? "entries.amount < 0" : "entries.amount > 0")

    same_bill = candidates.where("LOWER(entries.name) = LOWER(?)", entry.name)
    if (merchant_id = entry.entryable.merchant_id)
      # Generic names ("Card payment") are shared by unrelated merchants.
      same_bill = same_bill.where(entryable_id: Transaction.where(merchant_id: nil).select(:id))
        .or(candidates.where(entryable_id: Transaction.where(merchant_id: merchant_id).select(:id)))
    end

    source = same_bill.order(date: :desc, created_at: :desc, id: :desc).first
    new(entry, source) if source
  end

  def initialize(entry, source)
    @entry = entry
    @source = source
  end

  def date
    source.date
  end

  # Rows for the split form. Amounts are relative to the entry's direction, and the last row
  # takes the rounding remainder so the rows always add up to the entry.
  def rows
    parts = source.child_entries.in_split_order.includes(entryable: :tags).to_a
    remaining = entry.amount.abs

    parts.each_with_index.map do |part, index|
      amount = if index == parts.size - 1
        remaining
      else
        (entry.amount.abs * part.amount / source.amount).round(entry.split_amount_precision)
      end
      remaining -= amount

      {
        name: part.name == source.name ? entry.name : part.name,
        amount: amount,
        category_id: part.entryable.category_id,
        # A part that only inherited its charge's merchant inherits the new charge's one too.
        merchant_id: (part.entryable.merchant_id unless part.entryable.merchant_id == source.entryable.merchant_id),
        tag_ids: part.entryable.tag_ids
      }
    end
  end

  private
    attr_reader :entry, :source
end
