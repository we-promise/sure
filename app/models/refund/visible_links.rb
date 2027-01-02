# The confirmed refund links `user` may see among a set of transactions, loaded
# in a fixed number of queries, for the API and the assistant. A side in an
# account the user can't see is left out, as in the transaction list
# (RefundsHelper#refund_row_links): to them the other side looks unlinked.
class Refund::VisibleLinks
  # @param transaction_ids [Array<String>] the transactions about to be serialized
  # @param user [User] whose accessible accounts bound what is shown
  def initialize(transaction_ids, user:)
    by_inflow, by_outflow = Refund.for_page(transaction_ids)
    visible = by_inflow.any? || by_outflow.any? ? user.accessible_accounts.pluck(:id).to_set : Set.new
    @by_inflow = by_inflow.select { |_, link| visible.include?(link.purchase_entry&.account_id) }
    @by_outflow = by_outflow.transform_values { |links| links.select { |link| visible.include?(link.refund_entry&.account_id) } }
  end

  # @return [Refund, nil] the link that makes this transaction a refund
  def link_for_refund(transaction)
    @by_inflow[transaction.id]
  end

  # @return [Array<Refund>] this purchase's refunds, oldest first
  def links_for_purchase(transaction)
    @by_outflow.fetch(transaction.id, []).sort_by { |link| [ link.refund_entry.date, link.id ] }
  end

  # What a refunded purchase cost once its refunds came back, in its own
  # currency, as the list shows it (Transaction#net_cost). Nil for a purchase
  # without refunds, or when a refund's currency has no rate for its date.
  #
  # @return [Money, nil]
  def net_cost(transaction)
    links = links_for_purchase(transaction)
    transaction.net_cost(links.select(&:gives_back?)) { |link| amount_given_back(link) } if links.any?
  end

  private
    def amount_given_back(link)
      amount = link.refund_entry.amount_money.abs
      currency = link.purchase_entry.currency
      return amount if link.refund_entry.currency == currency

      rate = foreign_rates[link.id]
      Money.new(amount.amount * rate, currency) if rate
    end

    # Stored rates for every foreign refund in the set, in one query and by the
    # reports' rule (ExchangeRate.rate_sql). It never asks the rate provider, so
    # a page of foreign refunds can't wait on one request each.
    def foreign_rates
      @foreign_rates ||= begin
        ids = @by_outflow.values.flatten.select { |link| link.refund_entry.currency != link.purchase_entry.currency }.map(&:id)
        rate = ExchangeRate.rate_sql(from: "refund_entries.currency", to: "purchase_entries.currency", on: "refund_entries.date")
        Refund.where(id: ids)
          .joins("JOIN entries refund_entries ON refund_entries.entryable_id = refunds.inflow_transaction_id AND refund_entries.entryable_type = 'Transaction'")
          .joins("JOIN entries purchase_entries ON purchase_entries.entryable_id = refunds.outflow_transaction_id AND purchase_entries.entryable_type = 'Transaction'")
          .pluck("refunds.id", Arel.sql(rate)).to_h
      end
    end
end
