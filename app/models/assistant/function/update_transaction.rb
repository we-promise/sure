class Assistant::Function::UpdateTransaction < Assistant::Function
  AMOUNT_TYPES = %w[income expense inflow outflow].freeze
  # Parameters a read_write share may not send.
  WRITE_ONLY_PARAMS = %w[name date amount type one_time investment_activity_label].freeze

  class << self
    def name
      "update_transaction"
    end

    def description
      <<~INSTRUCTIONS
        Updates an existing transaction.

        Use get_transactions first to find the transaction id, and get_categories,
        get_tags, or the current transaction merchant before referencing related ids.

        This tool can update the transaction name, date, amount, notes,
        category, merchant, tags, investment activity label, and whether it is
        a one-time transaction. It will not edit split child transactions
        directly.

        Change `date` or `amount` when a transaction booked on another day or
        at another amount than it was entered with, e.g. a card payment entered
        while still pending. The amount uses the same signs as
        create_transaction: negative = income (money in), positive = expense
        (money out), or a positive magnitude plus `type`. get_transactions
        returns positive amounts with a classification, so pass `type` along
        with such an amount: an amount that would turn income into an expense,
        or the other way round, is refused without `type`. `type` alone
        changes the direction and keeps the amount. A changed date or amount is
        kept when the account syncs again.

        The date and amount of a split transaction, or of either side of a
        transfer, can't be changed here. Remove the split with
        unsplit_transaction, or the transfer with unmatch_transfer, change the
        transactions, then split or match them again.

        Set `one_time: true` for a real but unusual expense or income (a trip,
        a hospital bill, a big purchase) that would skew the user's budgets and
        spending averages. It stays in the transaction history and in the
        Reports list of biggest expenses, but is left out of budget, income and
        spending totals. Set `one_time: false` to make it a regular transaction
        again. Transfers and payments between the user's own accounts cannot be
        marked one-time.
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: [ "id" ],
      properties: {
        id: {
          type: "string",
          description: "Transaction ID from get_transactions"
        },
        name: {
          type: "string",
          description: "New transaction name. Omit to leave unchanged."
        },
        date: {
          type: "string",
          description: "New ISO 8601 date (YYYY-MM-DD). Omit to leave unchanged."
        },
        amount: {
          type: "number",
          description: "New amount in the transaction's currency. Negative = income (money in), positive = expense (money out). With `type`, `type` decides the sign and the magnitude is used. Omit to leave unchanged."
        },
        type: {
          type: "string",
          enum: AMOUNT_TYPES,
          description: "income/inflow makes the amount negative (money in), expense/outflow positive (money out). Without `amount`, applies to the current amount. Needed when the amount changes direction."
        },
        nature: {
          type: "string",
          enum: %w[income expense],
          description: "Backward-compatible alias for type. Do not send both with different values."
        },
        notes: {
          type: [ "string", "null" ],
          description: "New transaction notes. Use null to clear notes. Omit to leave unchanged."
        },
        category_id: {
          type: [ "string", "null" ],
          description: "Category ID from get_categories. Use null to clear category. Omit to leave unchanged."
        },
        merchant_id: {
          type: [ "string", "null" ],
          description: "Merchant ID currently available to the family. Use null to clear merchant. Omit to leave unchanged."
        },
        tag_ids: {
          type: "array",
          items: { type: "string" },
          description: "Full list of tag IDs to set. Use an empty array to clear all tags. Omit to leave unchanged."
        },
        one_time: {
          type: "boolean",
          description: "true marks the transaction as one-time (kept in the transaction history, left out of budget, income and spending totals); false makes it a regular transaction again. Omit to leave unchanged."
        },
        investment_activity_label: {
          type: [ "string", "null" ],
          enum: Transaction::ACTIVITY_LABELS + [ nil ],
          description: "Activity type of a row on an investment or crypto account (the Activity Type field on the transaction page). Use null to clear it. Omit to leave unchanged."
        }
      }
    )
  end

  def call(params = {})
    params = params.dup
    if params.key?("nature")
      return error("invalid_nature", "nature must be either 'expense' or 'income'.") unless params["nature"].to_s.in?(%w[income expense])
      return error("conflicting_type", "type and nature must agree when both are provided.") if params.key?("type") && params["type"].to_s != params["nature"].to_s
      params["type"] ||= params["nature"]
    end
    transaction = find_transaction(params["id"])
    return error("not_found", "Transaction with id '#{params["id"]}' not found.") unless transaction

    entry = transaction.entry
    return error("split_child", "Split child transactions cannot be edited directly. Use the split editor.") if entry.split_child?
    return error("not_authorized", "You do not have permission to update this transaction.") unless permitted_to_update?(entry.account, params)

    entry_attrs = entry_attributes(params, entry)
    return entry_attrs if error_response?(entry_attrs)

    financial_attrs = financial_attributes(params, entry)
    return financial_attrs if error_response?(financial_attrs)

    entry_attrs.merge!(financial_attrs)
    if financial_change?(financial_attrs, entry)
      refusal = financial_change_refusal(transaction)
      return refusal if refusal
    end

    if params.key?("one_time")
      kind = one_time_kind(params["one_time"], transaction)
      return kind if error_response?(kind)

      # Same nested path as the web toggle, so the kind is locked with the
      # other saved attributes and immediate rules see the change.
      entry_attrs[:entryable_attributes] ||= { id: entry.entryable_id }
      entry_attrs[:entryable_attributes][:kind] = kind
    end

    tag_ids = nil
    if params.key?("tag_ids")
      tag_ids = Array(params["tag_ids"]).map(&:to_s).reject(&:blank?)
      return error("invalid_tags", "One or more tag_ids do not belong to the user's family.") unless valid_tag_ids?(tag_ids)
    end

    return error("no_changes", "Provide at least one field to update.") if no_changes?(entry_attrs, params)

    rule_input = entry.rule_input_snapshot
    ineligible = nil

    Entry.transaction do
      level = (params.keys & WRITE_ONLY_PARAMS).any? ? Account::MutationAccess::WRITE : Account::MutationAccess::ANNOTATE
      locked_account = Account::MutationAccess.lock!(accounts: [ entry.account ], user:, level:).fetch(entry.account_id.to_s)
      unless permitted_to_update?(locked_account, params)
        ineligible = error("not_authorized", "You do not have permission to update this transaction.")
        next
      end
      entry.account = locked_account
      # Re-checked under the row lock: Transfer#confirm! sets a leg's kind,
      # and split_once!/resplit! take this same lock before adding parts, so
      # a transfer or split committed since the checks above is seen here.
      transaction.lock! if params.key?("one_time") || financial_attrs.any?

      if financial_attrs.any?
        # Built again from the locked entry (after the transaction, as the
        # split methods lock them): an amount or date committed since the first
        # read must not be overwritten with stale values, such as the old
        # magnitude for a type-only change, or slip past the checks.
        entry.lock!
        # The reload drops the loaded entryable. Without this, the nested update
        # would lock attributes on another copy of the transaction, and the tag
        # lock saved on this one below would overwrite them.
        entry.entryable = transaction
        financial_attrs = financial_attributes(params, entry)
        ineligible = if error_response?(financial_attrs)
          financial_attrs
        elsif financial_change?(financial_attrs, entry)
          financial_change_refusal(transaction)
        end
        raise ActiveRecord::Rollback if ineligible

        entry_attrs.merge!(financial_attrs)
      end

      if params.key?("one_time")
        ineligible = one_time_kind(params["one_time"], transaction)
        raise ActiveRecord::Rollback if error_response?(ineligible)

        kind_changed = transaction.kind != entry_attrs[:entryable_attributes][:kind]
      end

      entry.update!(entry_attrs)
      financial_changed = entry.saved_change_to_date? || entry.saved_change_to_amount?
      label_changed = entry.entryable.saved_change_to_investment_activity_label?
      # Before the tag saves below, which replace the transaction's
      # saved_changes and would leave the kind and category unlocked.
      entry.lock_saved_attributes!

      if params.key?("tag_ids")
        transaction.tag_ids = tag_ids
        transaction.save!
        transaction.lock_attr!(:tag_ids)
      end

      # Provider imports reclassify the kind (a transfer flag becomes
      # funds_movement) and refill a blank activity label whatever their locks,
      # unless the entry is user-modified, as the web form marks it.
      entry.mark_user_modified! if financial_changed || kind_changed || label_changed

      entry.sync_account_later
    end

    return ineligible if error_response?(ineligible)

    entry.apply_immediate_rules_later(changed_from: rule_input)

    {
      success: true,
      transaction: serialize(transaction.reload),
      message: "Transaction '#{transaction.entry.name}' updated."
    }
  rescue Account::MutationAccess::Denied
    error("not_authorized", "You do not have permission to update this transaction.")
  rescue ActiveRecord::RecordInvalid => e
    error("validation_failed", e.record.errors.full_messages.join("; "))
  end

  private
    def find_transaction(id)
      return nil unless valid_uuid?(id)

      family.transactions
        .joins(:entry)
        .where(entries: { account_id: user.accessible_accounts.visible.select(:id) })
        .find_by(id: id)
    end

    def permitted_to_update?(account, params)
      permission = account.permission_for(user)
      return true if permission.in?([ :owner, :full_control ])

      # read_write shares may only annotate (category, merchant, tags, notes),
      # matching TransactionsController#permitted_entry_params.
      permission == :read_write && (params.keys & WRITE_ONLY_PARAMS).empty?
    end

    # Changing the date or amount of a split parent would leave its parts on
    # another day or no longer adding up to it, and of a transfer leg would
    # leave its other leg behind (Transfer's amount and date checks only run
    # when the transfer itself is saved). Decided by the Transfer record, not
    # the kind: unmatching a pending auto-match keeps a transfer kind, and the
    # transaction must still be editable then.
    def financial_change_refusal(transaction)
      if transaction.entry.split_parent?
        return error(
          "split_parent",
          "The date and amount of a split transaction come from its parts. Remove the split with unsplit_transaction, change the transaction, then split it again."
        )
      end

      if transaction.transfer.present?
        error(
          "transfer_leg",
          "This transaction is one side of a transfer, whose two sides must keep matching amounts and dates. Remove the transfer with unmatch_transfer, change each transaction, then match them again with match_transfer."
        )
      end
    end

    # A date or amount sent back unchanged is no change, as in API v1's
    # transfer guard, so it doesn't make an annotation of a split or transfer fail.
    def financial_change?(financial_attrs, entry)
      financial_attrs.any? { |attr, value| entry.public_send(attr) != value }
    end

    def financial_attributes(params, entry)
      attrs = {}

      if params.key?("date")
        date = parse_date(params["date"])
        return error("invalid_date", "date must be an ISO 8601 date (YYYY-MM-DD).") unless date

        attrs[:date] = date
      end

      if params.key?("type") && !params["type"].to_s.downcase.in?(AMOUNT_TYPES)
        return error("invalid_type", "type must be one of: #{AMOUNT_TYPES.join(", ")}.")
      end

      if params.key?("amount")
        amount = parse_decimal(params["amount"])
        return error("invalid_amount", "amount must be a number.") if amount.nil?

        signed = signed_amount(amount, params["type"])
        if !params.key?("type") && signed.negative? != entry.amount.negative?
          return error(
            "type_required",
            "amount #{amount.to_s("F")} would turn this #{entry.classification} into #{entry.classification == "income" ? "an expense" : "income"}. get_transactions returns positive amounts: pass type \"#{entry.classification}\" to keep the direction, or the other type to change it."
          )
        end

        attrs[:amount] = signed
      elsif params.key?("type")
        attrs[:amount] = signed_amount(entry.amount, params["type"])
      end

      attrs
    end

    # The sign convention of create_transaction: income/inflow is negative
    # (money in), expense/outflow positive (money out).
    def signed_amount(amount, type)
      case type.to_s.downcase
      when "income", "inflow" then -amount.abs
      when "expense", "outflow" then amount.abs
      else amount
      end
    end

    def parse_date(value)
      return nil if value.blank?

      Date.iso8601(value.to_s)
    rescue Date::Error
      nil
    end

    # BigDecimal accepts "Infinity" and "NaN", which must never reach the ledger.
    def parse_decimal(value)
      return nil if value.nil? || value.to_s.strip.empty?

      number = BigDecimal(value.to_s)
      number.finite? ? number : nil
    rescue ArgumentError, TypeError
      nil
    end

    # Only standard <-> one_time, like the toggle on the transaction page.
    # Transfer kinds belong to a Transfer record and are changed through the
    # transfer tools, so they are rejected rather than reset to standard.
    def one_time_kind(value, transaction)
      unless value == true || value == false
        return error("invalid_one_time", "one_time must be true or false.")
      end

      if transaction.entry.split_parent?
        return error(
          "split_parent",
          "Split transactions cannot be marked one-time: their totals come from the split parts, which take the kind the transaction has when it is split. Remove the split, mark it one-time, then split it again."
        )
      end

      unless transaction.standard? || transaction.one_time?
        return error(
          "not_one_time_eligible",
          "Only regular transactions can be marked one-time. This one is a transfer or payment between accounts (kind: #{transaction.kind.inspect}); unmatch the transfer first."
        )
      end

      value ? "one_time" : "standard"
    end

    def entry_attributes(params, entry)
      entryable_attrs = { id: entry.entryable_id }

      if params.key?("category_id")
        category_id = optional_uuid(params["category_id"])
        return category_id if error_response?(category_id)
        return error("invalid_category", "category_id does not belong to the user's family.") if category_id && !family.categories.exists?(id: category_id)

        entryable_attrs[:category_id] = category_id
      end

      if params.key?("merchant_id")
        merchant_id = optional_uuid(params["merchant_id"])
        return merchant_id if error_response?(merchant_id)
        return error("invalid_merchant", "merchant_id is not available to the user's family.") if merchant_id && !available_merchants.exists?(id: merchant_id)

        entryable_attrs[:merchant_id] = merchant_id
      end

      if params.key?("investment_activity_label")
        label = params["investment_activity_label"]
        unless label.nil? || Transaction::ACTIVITY_LABELS.include?(label)
          return error("invalid_activity_label", "investment_activity_label must be null or one of: #{Transaction::ACTIVITY_LABELS.join(", ")}.")
        end

        entryable_attrs[:investment_activity_label] = label
      end

      attrs = {}
      attrs[:name] = params["name"].to_s.strip if params.key?("name")
      attrs[:notes] = params["notes"] if params.key?("notes")
      attrs[:entryable_attributes] = entryable_attrs if entryable_attrs.keys.size > 1
      attrs
    end

    def optional_uuid(value)
      return nil if value.nil? || value == ""
      return value.to_s if valid_uuid?(value)

      error("invalid_uuid", "Expected a valid UUID.")
    end

    def valid_tag_ids?(tag_ids)
      family.tags.where(id: tag_ids).count == tag_ids.uniq.size
    end

    def available_merchants
      family.available_merchants_for(user)
    end

    def no_changes?(entry_attrs, params)
      entry_attrs.empty? && !params.key?("tag_ids")
    end

    def serialize(transaction)
      entry = transaction.entry
      {
        id: transaction.id,
        name: entry.name,
        date: entry.date,
        # As get_transactions returns them: a positive amount and its direction.
        amount: entry.amount.abs,
        currency: entry.currency,
        classification: entry.classification,
        nature: entry.classification,
        notes: entry.notes,
        kind: transaction.kind,
        investment_activity_label: transaction.investment_activity_label,
        category: transaction.category && {
          id: transaction.category.id,
          name: transaction.category.name
        },
        merchant: transaction.merchant && {
          id: transaction.merchant.id,
          name: transaction.merchant.name
        },
        tags: transaction.tags.map { |tag| { id: tag.id, name: tag.name } }
      }
    end

    def error_response?(value)
      value.is_a?(Hash) && value[:success] == false
    end

    def error(key, message)
      { success: false, error: key, message: message }
    end
end
