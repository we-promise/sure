# frozen_string_literal: true

# UnlinkRefund — removes a refund's link to its purchase, or turns down a
# suggested one, as Unlink and "Not a refund" do (Refund#reject!): the pair is
# never suggested again. Like them it is not behind Preview features, so a link
# can always be undone.
class Assistant::Function::UnlinkRefund < Assistant::Function
  include Assistant::Function::RefundSupport

  class << self
    def name
      "unlink_refund"
    end

    def description
      <<~INSTRUCTIONS
        Unlinks a refund from its purchase, so the purchase counts at its full
        amount again. The transaction stays a refund (kind "refund"): it lowers
        spending in its own category and month. To make it income again, also
        call update_transaction with `refund: false`; that tool can't edit part
        of a split, so for one tell the user to turn off "Refund" in the
        transaction's details in Sure. Also turns down a refund
        that Sure only suggested. Both transactions are kept, the refund keeps
        its category, and Sure won't suggest the pair again.

        Pass the id of the refund (the money coming in), not the purchase.
        Both accounts must be writable.
      INSTRUCTIONS
    end
  end

  def params_schema
    build_schema(
      required: %w[transaction_id],
      properties: {
        transaction_id: {
          type: "string",
          description: "Transaction ID of the refund, from get_transactions or get_refund_candidates."
        }
      }
    )
  end

  def call(params = {})
    refund = find_transaction(params["transaction_id"], writable: true)
    return error("not_found", "No transaction with id '#{params["transaction_id"]}' in an account you can write to.") unless refund

    link = refund.refund_as_inflow
    purchase = link && find_transaction(link.outflow_transaction_id, writable: true)
    return error("not_linked", "The transaction is not linked to, or suggested for, a purchase in an account you can write to.") unless purchase

    suggested = link.pending?
    link.reject!
    # The suggestion kept the pair from being offered as a transfer.
    family.auto_match_transfers!(on_or_after: purchase.entry.date) if suggested

    {
      success: true,
      action: suggested ? "suggestion_rejected" : "unlinked",
      refund: serialize_transaction(refund.reload),
      purchase: serialize_purchase(purchase.reload)
    }
  rescue ActiveRecord::RecordNotFound
    error("not_linked", "The link was already removed.")
  end
end
