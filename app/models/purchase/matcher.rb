# Finds the bank transaction that paid for a purchase: same amount and currency, dated from the
# order date to a few days later, on an account the purchase's user may change.
class Purchase::Matcher
  Result = Data.define(:kind, :entries)

  # Review reasons that make the extracted amount or date unreliable for matching.
  BLOCKING_REASONS = %w[missing_total missing_date non_positive_total unknown_currency].freeze

  def initialize(purchase)
    @purchase = purchase
  end

  # @return [Result] kind :single, :ambiguous, :none, or :skipped (never matched automatically)
  def result
    return Result.new(kind: :skipped, entries: []) if skip?

    entries = candidates.to_a
    kind = case entries.size
    when 0 then :none
    when 1 then :single
    else :ambiguous
    end
    Result.new(kind:, entries:)
  end

  # Whether the entry would still be found, read as it is now.
  def candidate?(entry)
    candidates.where(id: entry.id).exists?
  end

  private
    attr_reader :purchase

    # Cash and instalment purchases have no single bank payment of their total to find.
    def skip?
      purchase.paid_by_installments? || ReceiptScan::NOT_ONE_BANK_CHARGE.include?(purchase.payment_method) ||
        purchase.total.nil? || !purchase.total.positive? ||
        purchase.ordered_on.nil? || purchase.currency.blank? ||
        (purchase.review_reasons.map { _1["reason"] } & BLOCKING_REASONS).any?
    end

    # Payments on accounts the user may change, not pending, and not already another purchase's
    # (a receipt's included) or rejected for this one.
    def candidates
      Entry
        .payment_candidates(amount: purchase.total, currency: purchase.currency, dates: purchase.ordered_on..(purchase.ordered_on + purchase.match_window_days))
        .where(account_id: Account.annotatable_by(purchase.user).where(family_id: purchase.family_id).select(:id))
        .merge(Transaction.excluding_pending)
        .where.not(entryable_id: Purchase.where.not(transaction_id: nil).where.not(id: purchase.id).select(:transaction_id))
        .where.not(id: purchase.rejected_entry_ids)
        .order(:date, :created_at)
    end
end
