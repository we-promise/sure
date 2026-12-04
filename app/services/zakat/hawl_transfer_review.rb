module Zakat
  class HawlTransferReview
    def initialize(entries:, transfers:, eligible_share:)
      @entries = entries
      @transfers = transfers
      @eligible_share = eligible_share
    end

    def annotate(history)
      entries_by_day = @entries.group_by(&:date)
      history.map do |day|
        issue = entries_by_day.fetch(day.date, []).filter_map { |entry| reason(entry) }
        if issue.include?(:uncertain_transfer)
          observation(day, :uncertain_transfer)
        elsif issue.include?(:unverified_inflow) && day.acquisition != :independent
          observation(day, :unknown)
        else
          day
        end
      end
    end

    private

      def observation(day, acquisition)
        day.class.new(**day.to_h.merge(acquisition: acquisition))
      end

      def reason(entry)
        transaction = entry.entryable
        links = @transfers.fetch(entry.entryable_id, [])
        if links.any? || transaction&.transfer?
          return :uncertain_transfer unless links.one? && internal?(links.first)
        elsif entry.amount.negative?
          return :uncertain_transfer if transaction.nil? || transaction.pending?
          return :unverified_inflow
        end

        nil
      end

      def internal?(transfer)
        return false unless transfer.confirmed?

        inflow = transfer.inflow_transaction
        outflow = transfer.outflow_transaction
        return false unless inflow && outflow && !inflow.pending? && !outflow.pending?

        deposit = inflow.entry
        debit = outflow.entry
        return false unless deposit && debit && deposit.account_id != debit.account_id
        return false unless deposit.date == debit.date && deposit.currency == debit.currency
        return false unless deposit.amount.negative? && debit.amount.positive? && (deposit.amount + debit.amount).zero?

        share = @eligible_share.call(deposit)
        share && share.positive? && share == @eligible_share.call(debit)
      end
  end
end
