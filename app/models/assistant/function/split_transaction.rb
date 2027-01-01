# frozen_string_literal: true

class Assistant::Function::SplitTransaction < Assistant::Function
  include Assistant::Function::SplitSupport

  # replace_existing deletes the parts it replaces, and repeating it creates new ones.
  annotate :destructive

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
        pending and excluded transactions can't be split. Undo with
        unsplit_transaction.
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
              excluded: { type: "boolean", description: "Exclude this part from budgets and reports. Defaults to false." }
            }
          }
        },
        replace_existing: {
          type: "boolean",
          description: "Replace the parts of an already split transaction. Defaults to false."
        }
      }
    )
  end

  def call(params = {})
    found = find_split_transaction(params["id"])
    return error("not_found", "Transaction with id '#{params["id"]}' not found.") unless found

    transaction, entry = resolve_split_parent(found)
    return error("not_authorized", "You do not have permission to split this transaction.") unless permitted_to_split?(entry.account)

    replacing = entry.split_parent?
    if replacing && params["replace_existing"] != true
      return error("already_split", "Transaction is already split. Pass replace_existing: true with the full set of parts to replace them.")
    end
    if !replacing && !transaction.splittable?
      return error("not_splittable", transaction.not_splittable_reason)
    end

    accessible = accessible_account_ids
    splits = build_splits(params["splits"], entry, accessible)
    return splits if splits.is_a?(Hash)

    done = replacing ? entry.resplit!(splits) : entry.split_once!(splits)
    unless done
      entry.reload
      transaction.reload
      return error("not_splittable", transaction.not_splittable_reason)
    end

    split_response(entry, accessible) do |name|
      "Transaction '#{name}' #{replacing ? "re-split" : "split"} into #{splits.size} parts."
    end
  rescue Entry::SplitPartTransferredError => e
    error("split_part_transferred", e.message)
  rescue ActiveRecord::RecordInvalid => e
    error("validation_failed", e.record.errors.full_messages.presence&.join("; ") || e.message)
  end

  private
    def build_splits(raw, entry, accessible)
      unless raw.is_a?(Array) && raw.size.between?(MIN_SPLITS, MAX_SPLITS)
        return error("invalid_splits", "splits must be an array of #{MIN_SPLITS} to #{MAX_SPLITS} parts.")
      end

      splits = Entry::SplitParts.parse(
        raw, entry: entry, references: split_references,
        magnitudes: true, exact: true, strict_booleans: true
      )
      # get_transactions and this tool's response show names that can stand in
      # for a hidden account; the model may send them back as part names.
      splits = entry.unredact_split_names(splits, accessible)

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
