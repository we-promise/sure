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

      return { status: "linked", purchase: serialize_purchase(purchase) } unless link.pending?

      { status: "suggested", suggested_amount: suggested_amount(link), purchase: serialize_purchase(purchase) }.compact
    end

    # The amount both sides of a suggestion have, as link_refund takes it back to
    # accept it. Nil once either side has another amount: it no longer holds.
    def suggested_amount(link)
      refund, purchase = [ link.refund_entry, link.purchase_entry ].map { |entry| entry.amount_money.abs }
      amount_param(refund) if refund == purchase
    end

    def amount_param(money)
      "#{money.amount.to_s("F")} #{money.currency.iso_code}"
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
