# frozen_string_literal: true

# LinkRefund — links money coming in to the purchase it refunds, as the refund
# dialog does (Refund.link!), or only the part of it that fits what is left on
# the purchase (Refund.link_fitting_part!). Accepting a suggestion is linking
# the suggested purchase at the amount the user saw, as the check mark on the
# Auto Matches page does.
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
        several refunds; a refund belongs to one purchase. For a refund whose
        purchase isn't in Sure, use update_transaction with `refund: true`.

        Find the purchase with get_refund_candidates. To accept a refund Sure
        suggested, link it to the suggested purchase and pass the
        `suggested_amount` the user agreed to. If the suggestion has changed or is
        gone, nothing changes: show the user both transactions and ask again.

        In the purchase's currency, a refund larger than what is left of the
        purchase is refused, with `fitting_amount` when part of it fits. In
        another currency it is not refused, since the exchange rate alone can
        take it over: call with dry_run: true first, and when the result has
        `over_refunded`, ask the user whether to link it whole or only the part
        that fits.

        To link only the part that fits, pass fitting_part: true and that
        `fitting_amount`, unchanged, to split the refund, link the part that
        fits, and get the rest back as a separate transaction (`rest`) that can
        be linked to another purchase. Do this only when the user agrees to that
        split. If another amount fits by then, nothing changes: ask again.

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
        fitting_amount: {
          type: "string",
          description: "The part the user agreed to link, copied from `fitting_amount` in an earlier result, e.g. \"50.0 USD\". Required with fitting_part unless dry_run is true."
        },
        suggested_amount: {
          type: "string",
          description: "To accept a suggestion: its `suggested_amount` from get_refund_candidates, unchanged, e.g. \"80.0 USD\". Required when Sure suggested this pair, unless dry_run or fitting_part is true."
        },
        dry_run: {
          type: "boolean",
          description: "Describe the change without making it. Defaults to false."
        }
      }
    )
  end

  def call(params = {})
    flags = %w[fitting_part dry_run].to_h { |key| [ key, parse_boolean(params.fetch(key, false)) ] }
    if (malformed = flags.key(nil))
      return error("invalid_#{malformed}", "#{malformed} must be true or false. Nothing was changed.")
    end

    refund = find_transaction(params["transaction_id"], writable: true)
    return error("not_found", "No transaction with id '#{params["transaction_id"]}' in an account you can write to.") unless refund

    purchase = find_transaction(params["purchase_transaction_id"], writable: true)
    return error("not_found", "No transaction with id '#{params["purchase_transaction_id"]}' in an account you can write to.") unless purchase

    if refund.linked_refund?
      link = refund.refund_as_inflow
      return { success: true, already_linked: true, purchase: serialize_purchase(purchase) } if link.outflow_transaction_id == purchase.id

      return error("already_linked", "The refund is already linked to a purchase. Unlink it with unlink_refund first.", **{ link: serialize_refund_link(link) }.compact)
    end

    as_user do
      if flags["dry_run"]
        preview(refund, purchase, fitting_part: flags["fitting_part"])
      elsif flags["fitting_part"]
        link_fitting_part(refund, purchase, agreed: params["fitting_amount"])
      else
        link_whole(refund, purchase, suggested: params["suggested_amount"])
      end
    end
  end

  private
    def link_whole(refund, purchase, suggested:)
      suggestion = Refund.pending.find_by(inflow_transaction_id: refund.id, outflow_transaction_id: purchase.id)
      return suggested_amount_required(suggestion) if suggestion && suggested.blank?

      if suggested.present?
        amount = parse_amount(suggested)
        return error("invalid_suggested_amount", "Pass suggested_amount as get_refund_candidates gave it, e.g. \"80.0 USD\". Nothing was changed.") unless amount
      end

      link = Refund.link!(refund: refund, purchase: purchase, suggested_amount: amount)
      over_refunded = link.summary(visible_account_ids: visible_account_ids)&.over_refunded
      linked_result(refund, purchase).merge({ over_refunded: over_refunded || nil }.compact, unverified_note(link))
    rescue ActiveRecord::RecordInvalid => e
      return suggestion_changed(refund, purchase) if e.record.errors.of_kind?(:base, :suggestion_changed)

      refused(e.record)
    end

    # Never linked on the pair alone: the user may have agreed to an amount
    # that has changed since.
    def suggested_amount_required(suggestion)
      return suggestion_changed(suggestion.inflow_transaction, suggestion.outflow_transaction) unless suggested_amount(suggestion)

      error("suggested_amount_required", "Sure suggested this pair. Pass the suggested_amount the user agreed to. Nothing was changed.", suggested_amount: suggested_amount(suggestion))
    end

    def suggestion_changed(refund, purchase)
      error("suggestion_changed",
        "The suggestion has changed or is gone. Nothing was changed. Show the user both transactions as they are now. " \
        "If they still want to link them, turn the suggestion down with unlink_refund if get_refund_candidates still lists it, then link them without suggested_amount.",
        transaction: serialize_transaction(refund.reload), purchase: serialize_purchase(purchase.reload))
    end

    def link_fitting_part(refund, purchase, agreed:)
      amount = parse_amount(agreed)
      return error("fitting_amount_required", "Pass the fitting_amount the user agreed to, as an earlier result gave it. Use dry_run: true to get it. Nothing was changed.") unless amount

      rest = Refund.link_fitting_part!(refund: refund, purchase: purchase, amount: amount)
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
        return valid ? no_part_error(link) : refused(link) unless fit

        return { success: true, dry_run: true, transaction: serialize_transaction(refund), purchase: serialize_purchase(purchase), linked_amount: format_money(fit), rest_amount: format_money(refund.entry.amount_money.abs - fit) }.merge(fitting(fit))
      end
      return refused(link) unless valid

      summary = link.summary(visible_account_ids: visible_account_ids)
      {
        success: true,
        dry_run: true,
        transaction: serialize_transaction(refund),
        purchase: serialize_purchase(purchase),
        net_cost_after: summary && format_money(summary.net_cost)
      }.compact.merge(whole_or_part_note(summary, fit)).merge(unverified_note(link))
    end

    # Looked up per call: a tool is reused within one reply, and access can end in between.
    def visible_account_ids
      family.accounts.accessible_by(user).pluck(:id)
    end

    # Why a refund that may be linked whole has no part to split off.
    def no_part_error(link)
      message = if link.cap_unverified?
        "No exchange rate is stored for these currencies and dates, so Sure can't tell what part of the refund fits."
      else
        "There is no part to split off: the refund fits whole, or nothing is left of the purchase."
      end
      error("validation_failed", message)
    end

    # Across currencies the whole refund may come to more than what is left of
    # the purchase. Two things follow, each said only when it holds: part of it
    # may fit, and reports may count the excess as income (the net cost reads
    # zero then). What is left takes off every confirmed refund, reports only
    # those that give money back now, so an excluded refund can leave a part to
    # split off with no excess.
    def whole_or_part_note(summary, fit)
      over = summary&.over_refunded
      return {} unless fit || over

      reason = if over
        "The refund is more than what is left of the purchase, and the excess would count as income in its category."
      else
        "With the purchase's other refunds this comes to more than its amount, but not all of them count in reports, so there is no excess to report now."
      end
      choice = fit ? "whole, or only the part that fits with fitting_part: true and this fitting_amount" : "anyway"
      { over_refunded: over || nil, **(fit ? fitting(fit) : {}), hint: "#{reason} Ask the user whether to link it #{choice}." }.compact
    end

    # The part that fits: as fitting_part takes it back, and to show the user.
    def fitting(fit)
      { fitting_amount: amount_param(fit), fitting_amount_formatted: format_money(fit) }
    end

    # Reads "50.0 USD"; nil for anything else.
    def parse_amount(value)
      amount, currency = value.to_s.split
      Money.new(BigDecimal(amount), currency) if currency
    rescue ArgumentError, TypeError, Money::Currency::UnknownCurrencyError
      nil
    end

    def linked_result(refund, purchase)
      { success: true, refund: serialize_transaction(refund.reload), purchase: serialize_purchase(purchase.reload) }
    end

    def refused(record)
      fit = record.fitting_amount if record.is_a?(Refund) && (only_too_large?(record) || record.errors.of_kind?(:base, :fitting_part_changed))
      details = fit ? { **fitting(fit), hint: "Pass fitting_part: true and this fitting_amount to link just this part, if the user agrees to split the refund." } : {}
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

    # The tool caller does not enforce params_schema, and
    # ActiveModel::Type::Boolean reads every unrecognized string (e.g. "no")
    # as true, which would split a refund the user wanted left whole.
    TRUTHY_INPUTS = [ true, "true", "t", "1", 1 ].freeze
    FALSY_INPUTS = [ false, nil, "false", "f", "0", 0 ].freeze

    # nil for anything that isn't clearly one or the other.
    def parse_boolean(value)
      normalized = value.is_a?(String) ? value.strip.downcase : value
      return true if TRUTHY_INPUTS.include?(normalized)
      false if FALSY_INPUTS.include?(normalized)
    end
end
