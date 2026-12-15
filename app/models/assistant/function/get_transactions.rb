class Assistant::Function::GetTransactions < Assistant::Function
  class << self
    def default_page_size
      50
    end

    def name
      "get_transactions"
    end

    def description
      <<~INSTRUCTIONS
        Use this to search user's transactions by using various optional filters.

        This function is great for things like:
        - Finding specific transactions
        - Getting basic stats about a small group of transactions

        This function is not great for:
        - Large time periods (use the get_income_statement function for this)

        Filters take exact names: use the values returned by get_accounts,
        get_categories, get_merchants, and get_tags when unsure. Pass
        types: ["income", "expense", "refund"] to exclude transfers between
        the user's own accounts while keeping refunds in the result. Use a
        small page_size when you only need a few rows.

        Refunds reduce spending and are not earnings. Use types: ["refund"]
        to find returns. Purchase net costs include only refunds you can access;
        exchange_rate_missing means the final cost could not be calculated.

        Reading a row:

        - `classification` is "income", "expense", or "refund". A refund row
          reduces spending and is not earnings. Summing `amount` without reading
          `classification` gives a wrong total.
        - `kind` distinguishes a real expense ("standard") from money moving
          between the user's own accounts ("funds_movement", "cc_payment",
          "loan_payment", "investment_contribution"), a one-off ("one_time"),
          and a refund ("refund"). Use it before attributing spend to a category.
        - `transfer_account` names the account on the other side of a transfer.
        - `pending` and `excluded` appear only when true; an absent key means
          false. A pending row may still change amount or disappear.
        - `investment_activity_label` ("Dividend", "Interest", "Contribution",
          ...) appears only when the row has one.
        - `clean_name` is the raw bank label with its prefixes, embedded dates
          and card numbers removed ("CB 02/09 CARREFOUR MARKET" becomes
          "CARREFOUR MARKET"). It appears only when it differs from `name`.
          Group by it when `merchant` is null.
        - `rail` is how the money moved ("card", "direct_debit", "transfer",
          "withdrawal", "cheque", "fee", "loan_payment", "refund"), read from
          the label. `rail: "refund"` is only a label hint: the stored refund
          classification is in `classification`/`kind`/`refund`, and a manually
          marked refund may have no rail hint.
        - `operation_date` is the date printed in the bank label, present only
          when it differs from `date`. `date` is whatever the provider supplied
          and is often the settlement date, so use `operation_date` when the
          user asks when a payment was actually made.

        Note: `total_income` and `total_expenses` are computed over the whole
        filtered set, exclude tax-advantaged accounts, and leave excluded rows
        out (which still appear in the list with `excluded: true`), so they do
        not always equal the sum of the rows on this page.

        Note on pagination:

        This function can be paginated.  You can expect the following properties in the response:

        - `total_pages`: The total number of pages of results
        - `page`: The current page of results
        - `page_size`: The number of results per page (defaults to #{default_page_size})
        - `total_results`: The total number of results for the given filters
        - `total_income`: The total income for the given filters
        - `total_expenses`: The total expenses for the given filters
        - `total_refunds`: The total refunds for the given filters, already deducted from expenses and excluded from income
      INSTRUCTIONS
    end
  end

  def strict_mode?
    false
  end

  def params_schema
    build_schema(
      required: [],
      properties: {
        page: {
          type: "integer",
          minimum: 1,
          description: "Page number (defaults to 1)"
        },
        page_size: {
          type: "integer",
          minimum: 1,
          maximum: MAX_PAGE_SIZE,
          description: "Results per page (defaults to #{self.class.default_page_size}); use small values to save tokens"
        },
        order: {
          type: "string",
          enum: [ "asc", "desc" ],
          description: "Sort direction (defaults to desc)"
        },
        sort_by: {
          type: "string",
          enum: [ "date", "amount" ],
          description: "Sort by date (default) or by absolute amount"
        },
        search: {
          type: "string",
          description: "Search for transactions by name"
        },
        amount: {
          type: "string",
          description: "Amount for transactions (must be used with amount_operator)"
        },
        amount_operator: {
          type: "string",
          description: "Operator for amount (must be used with amount)",
          enum: [ "equal", "less", "greater" ]
        },
        start_date: {
          type: "string",
          description: "Start date for transactions in YYYY-MM-DD format"
        },
        end_date: {
          type: "string",
          description: "End date for transactions in YYYY-MM-DD format"
        },
        types: {
          type: "array",
          description: "Filter by kind; [\"income\", \"expense\", \"refund\"] excludes transfers between the user's own accounts while keeping refunds",
          items: { enum: [ "income", "expense", "refund", "transfer" ] },
          minItems: 1,
          uniqueItems: true
        },
        statuses: {
          type: "array",
          description: "Filter by status",
          items: { enum: [ "pending", "confirmed" ] },
          minItems: 1,
          uniqueItems: true
        },
        account_ids: {
          type: "array",
          description: "Filter by account UUIDs as returned by get_accounts",
          items: { type: "string" },
          minItems: 1,
          uniqueItems: true
        },
        accounts: {
          type: "array",
          description: "Filter by exact account names as returned by get_accounts",
          items: { type: "string" },
          minItems: 1,
          uniqueItems: true
        },
        categories: {
          type: "array",
          description: "Filter by exact category names as returned by get_categories (\"Uncategorized\" is accepted)",
          items: { type: "string" },
          minItems: 1,
          uniqueItems: true
        },
        merchants: {
          type: "array",
          description: "Filter by exact merchant names as returned by get_merchants",
          items: { type: "string" },
          minItems: 1,
          uniqueItems: true
        },
        tags: {
          type: "array",
          description: "Filter by exact tag names as returned by get_tags",
          items: { type: "string" },
          minItems: 1,
          uniqueItems: true
        }
      }
    )
  end

  def call(params = {})
    # A provider outside strict mode may send keys the schema does not
    # declare; Transaction::Search must only see the declared filters.
    unknown = params.keys - params_schema[:properties].keys.map(&:to_s)
    raise ArgumentError, "Unknown arguments: #{unknown.join(", ")}" if unknown.any?

    search_params = params.except("order", "page", "page_size", "sort_by")
    search_params["status"] = search_params.delete("statuses") if search_params.key?("statuses")

    # The categories filter now matches Category::UNCATEGORIZED_FILTER_VALUE, a stable
    # sentinel, rather than the localized display name. params_schema still documents
    # (and the AI still passes) the literal "Uncategorized", so translate it here --
    # unless the family has a real category with that exact name, which takes priority
    # (get_categories never lists the synthetic option, so a real category by that
    # name is what the AI actually meant).
    if search_params["categories"].present?
      uncategorized_aliases = [ "Uncategorized", Category.uncategorized_name ].uniq
      real_names_matching_alias = family.categories.where(name: uncategorized_aliases).pluck(:name)
      search_params["categories"] = search_params["categories"].map do |name|
        next name if real_names_matching_alias.include?(name)
        uncategorized_aliases.include?(name) ? Category::UNCATEGORIZED_FILTER_VALUE : name
      end
    end

    accessible_account_ids = user.accessible_accounts.visible.pluck(:id)

    search = Transaction::Search.new(
      family,
      filters: search_params,
      accessible_account_ids: accessible_account_ids
    )
    transactions_query = search.transactions_scope
    pagy_query = ordered(transactions_query, params)

    # By default, we give a small page size to force the AI to use filters effectively and save on tokens
    page_size = resolved_page_size(params)
    pagy = Pagy.new(count: pagy_query.count, page: resolved_page(params), limit: page_size)
    paginated_transactions = pagy_query.includes(
      { entry: :account },
      :category, :merchant, :tags,
      transfer_as_outflow: { inflow_transaction: { entry: :account } },
      transfer_as_inflow: { outflow_transaction: { entry: :account } }
    ).offset(pagy.offset).limit(pagy.limit)

    totals = search.totals

    refund_details = Transaction::RefundDetails.new(transactions: paginated_transactions, user: user)

    normalized_transactions = paginated_transactions.map do |txn|
      entry = txn.entry
      row = {
        id: txn.id,
        entry_id: entry.id,
        name: entry.name,
        date: entry.date,
        amount: entry.amount.abs,
        currency: entry.currency,
        formatted_amount: entry.amount_money.abs.format,
        classification: txn.refund? ? "refund" : entry.classification,
        account: entry.account.name,
        notes: entry.notes,
        category: txn.category&.name,
        merchant: txn.merchant&.name,
        tags: txn.tags.map(&:name),
        is_transfer: txn.transfer?,
        kind: txn.kind
      }.merge(refund_details.for(txn))

      # Sparse by design: these are false on the large majority of rows, and a
      # `"pending": false` on every line of a 50-row page is pure token cost.
      # The tool description tells the caller that an absent key means false.
      row[:pending] = true if txn.pending?
      row[:excluded] = true if entry.excluded?

      row[:investment_activity_label] = txn.investment_activity_label if txn.investment_activity_label.present?

      # A transfer's two legs can sit on either side of a sharing boundary: the
      # visible leg is legitimately in this result, but naming the account on
      # the other end would disclose an account this user cannot reach. The key
      # is then left out rather than blanked, matching the sparse convention.
      counterparty = transfer_counterparty_account(txn)
      row[:transfer_account] = counterparty.name if counterparty && accessible_account_ids.include?(counterparty.id)

      apply_label_hints(row, entry)

      row
    end

    {
      transactions: normalized_transactions,
      total_results: pagy.count,
      page: pagy.page,
      page_size: page_size,
      total_pages: pagy.pages,
      total_income: totals.income_money.format,
      total_expenses: totals.expense_money.format,
      total_refunds: totals.refund_money.format
    }
  end

  private
    # Raw bank labels ("CB 02/09 CARREFOUR MARKET") are what most rows carry
    # when no merchant was ever detected, and they defeat both grouping and
    # categorization. The cleaned form is emitted only when it actually differs,
    # so a user-written name costs nothing.
    #
    # operation_date is emitted only when it disagrees with the stored date. The
    # two differ exactly when the provider recorded a settlement date while the
    # card was used earlier, which is the gap that makes fee timing impossible
    # to explain from `date` alone.
    def apply_label_hints(row, entry)
      label = Transaction::LabelNormalizer.normalize(entry.name, on: entry.date, region: family.country)

      row[:clean_name] = label.name if label.normalized?(entry.name)
      row[:rail] = label.rail if label.rail
      row[:operation_date] = label.operation_date if label.operation_date && label.operation_date != entry.date

      row
    end

    # The transfer pair is already preloaded for both directions (see the
    # `includes` above), so naming the other side costs no extra query. Without
    # it an assistant sees `is_transfer: true` and cannot tell a card payment
    # from a move into savings.
    def transfer_counterparty_account(txn)
      transfer = txn.transfer
      return nil unless transfer

      other = transfer.inflow_transaction_id == txn.id ? transfer.outflow_transaction : transfer.inflow_transaction
      other&.entry&.account
    end

    def ordered(query, params)
      if params["sort_by"] == "amount"
        # Fully literal order strings; nothing user-provided reaches Arel.sql
        if params["order"] == "asc"
          query.order(Arel.sql("ABS(entries.amount) ASC"), Arel.sql("entries.date DESC"))
        else
          query.order(Arel.sql("ABS(entries.amount) DESC"), Arel.sql("entries.date DESC"))
        end
      else
        params["order"] == "asc" ? query.chronological : query.reverse_chronological
      end
    end
end
