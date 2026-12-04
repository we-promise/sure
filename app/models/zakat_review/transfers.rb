class ZakatReview::Transfers
  attr_reader :adjustments

  def self.reconciled_amounts?(debit, credit, rate)
    rate&.positive? && (debit.amount * rate + credit.amount).abs <= BigDecimal("0.0001")
  end

  # Only examine transfers between the cash accounts included in this assessment.
  # Reverse the already-posted leg while the other leg is still in transit.
  def initialize(date, accounts, inputs)
    cash = accounts.select { |account| %w[cash rent].include?(inputs.dig(account.id, "kind")) }.index_by(&:id)
    @adjustments = Hash.new(0)
    @uncertain = false
    return if cash.size < 2

    # Sure allows confirmed legs to be up to 30 days apart.
    legs = Entry.where(account_id: cash.keys, entryable_type: "Transaction", date: (date - 30)..(date + 30))
    earlier = legs.where(date: ..date).select(:entryable_id)
    later = legs.where(date: (date + 1)..).select(:entryable_id)
    pairs = Transfer.where(inflow_transaction_id: earlier, outflow_transaction_id: later)
      .or(Transfer.where(inflow_transaction_id: later, outflow_transaction_id: earlier))
      .pluck(:status, :inflow_transaction_id, :outflow_transaction_id)
    return if pairs.empty?

    entries = legs.where(entryable_id: pairs.flat_map { |_, incoming, outgoing| [ incoming, outgoing ] })
      .index_by(&:entryable_id)
    pairs.each do |status, incoming, outgoing|
      credit = entries.fetch(incoming)
      debit = entries.fetch(outgoing)
      if status == "confirmed" && !credit.excluded? && !debit.excluded? &&
          credit.currency == debit.currency && credit.amount == -debit.amount &&
          credit.currency == cash.fetch(credit.account_id).currency && debit.currency == cash.fetch(debit.account_id).currency &&
          inputs.dig(credit.account_id, "share").to_d == inputs.dig(debit.account_id, "share").to_d
        posted = credit.date <= date ? credit : debit
        adjustments[posted.account_id] += posted.amount
      else
        @uncertain = true
      end
    end
  end

  def uncertain?
    @uncertain
  end
end
