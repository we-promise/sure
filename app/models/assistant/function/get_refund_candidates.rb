# frozen_string_literal: true

# GetRefundCandidates — the read half of link_refund. For money coming in it
# shows the purchase it is linked to or suggested for, or the purchases it
# could be linked to, by the refund dialog's own search
# (Refund::PurchaseSearch). Without a transaction it lists the suggestions
# waiting for an answer.
class Assistant::Function::GetRefundCandidates < Assistant::Function
  include Assistant::Function::RefundSupport

  MAX_SUGGESTIONS = 50

  class << self
    def name
      "get_refund_candidates"
    end

    def description
      <<~INSTRUCTIONS
        Finds the purchase that money coming in is a refund of.

        With transaction_id (the money coming in), returns either `link`, the
        purchase it is already linked to (status "linked") or that Sure suggests
        (status "suggested", not reviewed yet), and `candidates`: earlier
        purchases it could be linked to. Without a query only purchases with
        something left to refund are listed; `likely` marks the same merchant or
        name. Pass `query` to search by name, notes, merchant or tag. A search
        also returns purchases that can't be chosen, with the reason in
        `blocked`. `previously_rejected` marks a pair the user unlinked or
        turned down, so ask before linking it.

        Without transaction_id, returns `suggestions`: the refunds Sure
        suggested that the user has not reviewed yet.

        Link with link_refund. To accept a suggestion, pass its
        `suggested_amount` there. Without one, the amounts have changed since and
        the suggestion no longer holds. Unlink or turn down a suggestion with
        unlink_refund.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      properties: {
        transaction_id: {
          type: "string",
          description: "Transaction ID of the money coming in, from get_transactions. Omit to list the suggestions waiting for review."
        },
        query: {
          type: "string",
          description: "Text to search purchases by. Only with transaction_id."
        }
      }
    )
  end

  def call(params = {})
    return pending_suggestions if params["transaction_id"].blank?

    refund = find_transaction(params["transaction_id"], writable: false)
    return error("not_found", "No transaction with id '#{params["transaction_id"]}' in an account you can access.") unless refund

    # A link stays when its refund is later excluded or pending, so only a new
    # link is held to the rules.
    link = refund.refund_as_inflow
    blocker = refund.refund_link_blocker(as: :refund) unless link&.confirmed?
    return error("not_refundable", "The transaction can't be a refund: #{blocker}.", transaction: serialize_transaction(refund)) if blocker

    result = { success: true, transaction: serialize_transaction(refund), link: serialize_refund_link(link) }.compact
    result.merge(candidates: link&.confirmed? ? [] : candidates(refund, params["query"]))
  end

  private
    def candidates(refund, query)
      results = Refund::PurchaseSearch.new(refund: refund, user: user, query: query).results
      ids = results.map { |result| result.entry.entryable_id }
      links = Refund::VisibleLinks.new(ids, user: user)
      rejected = RejectedRefund.where(inflow_transaction_id: refund.id, outflow_transaction_id: ids).pluck(:outflow_transaction_id).to_set

      results.map do |result|
        purchase = result.entry.entryable
        row = serialize_purchase(purchase, links: links)
        row[:likely] = true if result.likely
        row[:blocked] = result.blocker if result.blocker
        row[:previously_rejected] = true if rejected.include?(purchase.id)
        row
      end
    end

    def pending_suggestions
      suggestions = Refund.suggestions_for(user)
      rows = suggestions.includes(inflow_transaction: { entry: :account }, outflow_transaction: { entry: :account })
        .order(created_at: :desc, id: :desc).limit(MAX_SUGGESTIONS)

      {
        success: true,
        total_suggestions: suggestions.count,
        suggestions: rows.map { |link| { refund: serialize_transaction(link.inflow_transaction), purchase: serialize_transaction(link.outflow_transaction), suggested_amount: suggested_amount(link) }.compact }
      }
    end
end
