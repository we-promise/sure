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
    transaction.net_cost(links.select(&:gives_back?)) if links.any?
  end
end
