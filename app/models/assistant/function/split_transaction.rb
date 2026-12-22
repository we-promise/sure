# frozen_string_literal: true

class Assistant::Function::SplitTransaction < Assistant::Function
  include Assistant::Function::SplitSupport

  MIN_SPLITS = 2
  MAX_SPLITS = 20
  NAME_LIMIT = 255

  class << self
    def name
      "split_transaction"
    end

    def description
      <<~INSTRUCTIONS
        Splits one transaction into 2-20 parts that sum to it, as the split
        editor in the app does. Use it when one payment covers several things,
        e.g. a supermarket shop that was half groceries and half household, or
        a rent payment where half is a flatmate's share.

        Each part becomes its own transaction with its own name, amount, notes,
        category, merchant and tags. A part can be excluded from budgets and
        reports (e.g. someone else's share). The original stays in the ledger
        but is excluded, so only the parts count.

        Part amounts are positive magnitudes, like the amount get_transactions
        returns; each part takes the original's income or expense direction.
        They must add up to the original's amount exactly, with at most 4
        decimal places.

        Passing the id of a part works on the whole split. A transaction that is
        already split is only re-split when replace_existing is true; the parts
        are then replaced, so send the complete set you want. Transfers,
        linked refunds, and pending or excluded transactions can't be split.
        Undo with unsplit_transaction.

        A purchase with linked refunds can be split once every refund is placed:
        put its id in `refund_transaction_ids` of the part it was for, which must
        be at least as large as its refunds, or in `unlink_refund_ids`. Ask the
        user when it isn't clear which part was refunded.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: [ "id", "splits" ],
      properties: {
        id: {
          type: "string",
          description: "Transaction ID from get_transactions"
        },
        splits: {
          type: "array",
          minItems: MIN_SPLITS,
          maxItems: MAX_SPLITS,
          description: "The parts. Their amounts must sum exactly to the transaction's amount.",
          items: {
            type: "object",
            additionalProperties: false,
            required: [ "amount" ],
            properties: {
              name: { type: "string", description: "Name of this part. Defaults to the transaction's name." },
              amount: { type: "string", description: "Positive amount of this part as a decimal string, e.g. \"295.00\"." },
              notes: { type: [ "string", "null" ], description: "Optional notes for this part." },
              category_id: { type: [ "string", "null" ], description: "Category ID from get_categories." },
              merchant_id: { type: [ "string", "null" ], description: "Merchant ID from get_merchants. Defaults to the transaction's merchant." },
              tag_ids: { type: "array", items: { type: "string" }, description: "Tag IDs from get_tags." },
              excluded: { type: "boolean", description: "Exclude this part from budgets and reports. Defaults to false." },
              refund_transaction_ids: { type: "array", items: { type: "string" }, description: "Linked refunds of the purchase that belong to this part." }
            }
          }
        },
        unlink_refund_ids: {
          type: "array",
          items: { type: "string" },
          description: "Linked refunds of the purchase to unlink instead of placing on a part."
        },
        replace_existing: {
          type: "boolean",
          description: "Replace the parts of an already split transaction. Defaults to false."
        }
      }
    )
  end

  def call(params = {})
    as_user { split(params) }
  rescue Entry::SplitPartTransferredError => e
    error("split_part_transferred", e.message)
  rescue ActiveRecord::RecordInvalid => e
    error("validation_failed", e.record.errors.full_messages.presence&.join("; ") || e.message)
  end

  private
    def split(params)
      found = find_split_transaction(params["id"])
      return error("not_found", "Transaction with id '#{params["id"]}' not found.") unless found

      transaction, entry = resolve_split_parent(found)
      return error("not_authorized", "You do not have permission to split this transaction.") unless permitted_to_split?(entry.account)

      replacing = entry.split_parent?
      if replacing && params["replace_existing"] != true
        return error("already_split", "Transaction is already split. Pass replace_existing: true with the full set of parts to replace them.")
      end
      if !replacing && !transaction.splittable_by_hand?
        return error("not_splittable", transaction.not_splittable_reason)
      end

      splits = build_splits(params["splits"], entry)
      return splits if splits.is_a?(Hash)

      refund_parts = build_refund_parts(params, entry)
      return refund_parts if refund_parts.key?(:error)

      unless split_entry(entry, splits, refund_parts, replacing:)
        entry.reload
        transaction.reload
        return error("not_splittable", transaction.not_splittable_reason)
      end

      split_response(
        entry,
        "Transaction '#{entry.name}' #{replacing ? "re-split" : "split"} into #{splits.size} parts."
      )
    end

    def split_entry(entry, splits, refund_parts, replacing:)
      return replacing ? entry.resplit!(splits) : entry.split_once!(splits) if refund_parts.empty?

      replacing ? entry.resplit_refunded!(splits, refund_parts:) : entry.split_refunded_once!(splits, refund_parts:)
    end

    # Which part each confirmed refund of the purchase moves to, or "unlink", as
    # Entry#split_refunded_once! takes it. Empty without refunds. Every refund
    # must be placed exactly once: moving or dropping one the caller didn't
    # mention would change the user's reports unasked. Refunds in accounts the
    # user can't write to aren't named; the split refuses them itself.
    def build_refund_parts(params, entry)
      placed = params["splits"].each_with_index.flat_map do |part, index|
        Array(part["refund_transaction_ids"]).map { |id| [ id.to_s, index ] }
      end
      placed += Array(params["unlink_refund_ids"]).map { |id| [ id.to_s, "unlink" ] }

      # Read once, so the refunds named below are the ones whose accounts were checked.
      refunds = Transaction.where(id: split_refunds(entry).select(:inflow_transaction_id)).includes(:entry).to_a
      return {} if placed.empty? && refunds.empty?
      unless entry.split_refunds_writable? && Refund.accounts_writable?(refunds.map { |refund| refund.entry.account_id })
        return error("not_authorized", "A refund of this purchase is in an account you can't change, so it can't be split.")
      end

      ids = placed.map(&:first)
      return placed.to_h if ids.sort == refunds.map(&:id).sort

      unknown = ids.uniq - refunds.map(&:id)
      if unknown.any?
        return error("unknown_refunds", "These are not linked refunds of this purchase; they may have been unlinked. Leave them out and try again.", refund_ids: unknown)
      end

      error(
        "refunds_not_placed",
        "Place each linked refund of this purchase exactly once: in refund_transaction_ids of a part, or in unlink_refund_ids.",
        refunds: refunds.map { |refund| { id: refund.id, name: refund.entry.name, date: refund.entry.date, amount: refund.entry.amount.abs.to_s("F"), currency: refund.entry.currency } }
      )
    end

    # The confirmed refunds of the purchase, or of its parts when it is split.
    def split_refunds(entry)
      parts = entry.child_entries.where(entryable_type: "Transaction").pluck(:entryable_id)
      Refund.confirmed.where(outflow_transaction_id: [ entry.entryable_id, *parts ])
    end

    def build_splits(raw, entry)
      unless raw.is_a?(Array) && raw.size.between?(MIN_SPLITS, MAX_SPLITS)
        return error("invalid_splits", "splits must be an array of #{MIN_SPLITS} to #{MAX_SPLITS} parts.")
      end

      splits = Entry::SplitParts.parse(
        raw, entry: entry, references: split_references,
        magnitudes: true, exact: true, strict_booleans: true
      )

      splits.each_with_index do |split, index|
        if split[:name].length > NAME_LIMIT
          return error("invalid_name", "Split #{index + 1}: name must be at most #{NAME_LIMIT} characters.")
        end
      end

      total = splits.sum { |s| s[:amount] }
      unless total == entry.amount
        return error("amounts_do_not_sum", "Split amounts must sum to #{entry.amount.abs.to_s("F")} (got #{total.abs.to_s("F")}).")
      end

      splits
    rescue Entry::SplitParts::Invalid => e
      split_parts_error(e)
    end

    def split_parts_error(invalid)
      prefix = invalid.position ? "Split #{invalid.position}: " : ""

      case invalid.code
      when :unknown_reference
        error("invalid_#{invalid.kind}", "#{prefix}unknown #{invalid.kind} '#{invalid.id}'.")
      when :amount_out_of_range
        error("invalid_amount", "#{prefix}#{invalid.message}.")
      else
        error(invalid.code.to_s, "#{prefix}#{invalid.message}.")
      end
    end
end
