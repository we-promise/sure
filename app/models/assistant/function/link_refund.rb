# frozen_string_literal: true

# LinkRefund — links money coming in to the purchase it refunds, as the refund
# dialog does (Refund.link!), or only the part of it that fits what is left on
# the purchase (Refund.link_fitting_part!). Accepting a suggestion is linking
# the suggested purchase.
class Assistant::Function::LinkRefund < Assistant::Function
  include Assistant::Function::RefundSupport

  class << self
    def name
      "link_refund"
    end

    def description
      <<~INSTRUCTIONS
        Links money coming in to the earlier purchase it refunds, in full or in
        part. The refund then no longer counts as income, takes the purchase's
        category, and the purchase counts at its net cost. A purchase can have
        several refunds; a refund belongs to one purchase.

        Find the purchase with get_refund_candidates. To accept a refund Sure
        suggested, link it to the suggested purchase.

        A refund larger than what is left of the purchase is refused, with
        `fitting_amount` when part of it fits. Pass fitting_part: true to split
        the refund, link the part that fits, and get the rest back as a separate
        transaction (`rest`) that can be linked to another purchase. Do this
        only when the user agrees to split the refund.

        Pass dry_run: true to see the result without changing anything. Both
        accounts must be writable. Linking the same pair again is a no-op.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: %w[transaction_id purchase_transaction_id],
      properties: {
        transaction_id: {
          type: "string",
          description: "Transaction ID of the refund, the money coming in."
        },
        purchase_transaction_id: {
          type: "string",
          description: "Transaction ID of the purchase, from get_refund_candidates."
        },
        fitting_part: {
          type: "boolean",
          description: "Split the refund and link only the part that fits what is left of the purchase. Defaults to false."
        },
        dry_run: {
          type: "boolean",
          description: "Describe the change without making it. Defaults to false."
        }
      }
    )
  end

  def call(params = {})
    refund = find_transaction(params["transaction_id"], writable: true)
    return error("not_found", "No transaction with id '#{params["transaction_id"]}' in an account you can write to.") unless refund

    purchase = find_transaction(params["purchase_transaction_id"], writable: true)
    return error("not_found", "No transaction with id '#{params["purchase_transaction_id"]}' in an account you can write to.") unless purchase

    if refund.refund?
      link = refund.refund_as_inflow
      return { success: true, already_linked: true, purchase: serialize_purchase(purchase) } if link.outflow_transaction_id == purchase.id

      return error("already_linked", "The refund is already linked to a purchase. Unlink it with unlink_refund first.", **{ link: serialize_refund_link(link) }.compact)
    end

    as_user do
      if cast_boolean(params["dry_run"])
        preview(refund, purchase, fitting_part: cast_boolean(params["fitting_part"]))
      elsif cast_boolean(params["fitting_part"])
        link_fitting_part(refund, purchase)
      else
        link_whole(refund, purchase)
      end
    end
  end

  private
    def link_whole(refund, purchase)
      link = Refund.link!(refund: refund, purchase: purchase)
      linked_result(refund, purchase).merge(unverified_note(link))
    rescue ActiveRecord::RecordInvalid => e
      refused(e.record)
    end

    def link_fitting_part(refund, purchase)
      rest = Refund.link_fitting_part!(refund: refund, purchase: purchase)
      siblings = Entry.where(parent_entry_id: rest.parent_entry_id, entryable_type: "Transaction").select(:entryable_id)
      link = Refund.confirmed.where(outflow_transaction_id: purchase.id, inflow_transaction_id: siblings).order(:created_at).last
      return error("link_removed", "The refund was split and its part linked, but the link was removed again right after. Check the transaction before trying again.") unless link

      linked_result(link.inflow_transaction, purchase).merge(rest: serialize_transaction(rest.transaction))
    rescue ActiveRecord::RecordInvalid => e
      refused(e.record)
    end

    def preview(refund, purchase, fitting_part:)
      link = Refund.new(inflow_transaction: refund, outflow_transaction: purchase, status: "confirmed")
      valid = link.valid?
      fit = link.fitting_amount if valid || only_too_large?(link)

      if fitting_part
        return valid ? error("validation_failed", "The whole refund fits this purchase, so there is no part to split off.") : refused(link) unless fit

        return { success: true, dry_run: true, transaction: serialize_transaction(refund), purchase: serialize_purchase(purchase), linked_amount: format_money(fit), rest_amount: format_money(refund.entry.amount_money.abs - fit) }
      end
      return refused(link) unless valid

      summary = link.summary(visible_account_ids: accessible_account_ids)
      {
        success: true,
        dry_run: true,
        transaction: serialize_transaction(refund),
        purchase: serialize_purchase(purchase),
        net_cost_after: summary && format_money(summary.net_cost)
      }.compact.merge(unverified_note(link))
    end

    def linked_result(refund, purchase)
      { success: true, refund: serialize_transaction(refund.reload), purchase: serialize_purchase(purchase.reload) }
    end

    def refused(record)
      fit = record.fitting_amount if record.is_a?(Refund) && only_too_large?(record)
      details = fit ? { fitting_amount: format_money(fit), hint: "Pass fitting_part: true to link just this part, if the user agrees to split the refund." } : {}
      error("validation_failed", record_errors(record), **details)
    end

    def only_too_large?(link)
      link.errors.any? && link.errors.all? { |error| error.type == :exceeds_purchase }
    end

    # The amounts couldn't be compared, so the assistant shouldn't present the
    # refund as checked against the purchase.
    def unverified_note(link)
      return {} unless link.cap_unverified?

      { warning: "No exchange rate is stored for these currencies and dates, so Sure could not check that the refund fits the purchase, and the net cost is unknown." }
    end

    def cast_boolean(value)
      ActiveModel::Type::Boolean.new.cast(value) || false
    end
end
