# frozen_string_literal: true

# Shared plumbing for the refund tools (get_refund_candidates, link_refund,
# unlink_refund). Lookups follow the refund dialog (RefundsController): linking
# and unlinking need write access to both accounts, and a side in an account
# the user can't see is never named.
module Assistant::Function::RefundSupport
  include Assistant::Function::TransferMatchSupport

  private
    # The refund's link or suggestion as the user may see it, or nil.
    def serialize_refund_link(link)
      # Looked up per call: a tool is reused within one reply, and access can end in between.
      purchase = link && find_transaction(link.outflow_transaction_id, writable: false)
      return unless purchase

      { status: link.pending? ? "suggested" : "linked", purchase: serialize_purchase(purchase) }
    end

    # A purchase with its net cost and refunds, when it has any the user can see.
    def serialize_purchase(purchase, links: Refund::VisibleLinks.new([ purchase.id ], user: user))
      refunds = links.links_for_purchase(purchase)
      net_cost = links.net_cost(purchase)

      serialize_transaction(purchase).merge(
        {
          net_cost: net_cost&.amount&.to_s,
          net_cost_formatted: net_cost && format_money(net_cost),
          refunds: refunds.map { |link| serialize_transaction(link.inflow_transaction) }.presence
        }.compact
      )
    end

    def record_errors(record)
      record.errors.full_messages.to_sentence
    end
end
