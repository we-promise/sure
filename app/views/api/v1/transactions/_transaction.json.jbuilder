# frozen_string_literal: true

json.id transaction.id
# Web routes for a single transaction (/transactions/:id) take the entry id,
# not the transaction id, so expose it for clients that link back into the app.
json.entry_id transaction.entry.id
json.date transaction.entry.date
json.amount transaction.entry.amount_money.format

# Agent/automation-friendly numeric fields (avoid localized parsing and clarify sign)
# `amount` in v1 is a localized string and may follow an accounting sign convention.
# Expose minor units (cents) as integers to make the API agent-friendly.
# Uses currency.minor_unit_conversion (e.g. 100 for USD/EUR, 1 for JPY, 1000 for KWD).
amount_money = transaction.entry.amount_money
conversion_factor = amount_money.currency.minor_unit_conversion
amount_cents = (amount_money.amount * conversion_factor).round(0).to_i.abs
json.amount_cents amount_cents
json.signed_amount_cents(transaction.entry.classification == "income" ? amount_cents : -amount_cents)

# `amount` and `amount_cents` are both rounded to the currency's display
# precision, but entries store decimal(19,4). Expose the stored value
# unrounded, as a locale-independent string in the entry's own sign
# convention (positive = outflow, negative = inflow), the same field split
# show returns, so a client can build a split that sums exactly. "F" keeps
# it fixed-point (12.3456, never 0.123456e2).
json.amount_decimal transaction.entry.amount.to_s("F")

json.currency transaction.entry.currency
json.name transaction.entry.name
json.notes transaction.entry.notes
json.external_id transaction.entry.external_id
json.source transaction.entry.source
json.user_modified transaction.entry.user_modified
json.classification transaction.entry.classification

# How budgets and reports treat the row: loan_payment counts as an expense
# whatever the amount's sign; investment_contribution does too unless the
# family turned off investment_contributions_as_spending, in which case it is
# reported as invested and left out (Family#analytics_excluded_kinds); and
# Transaction::BUDGET_EXCLUDED_KINDS are left out entirely.
json.kind transaction.kind

# Investment activity on a brokerage cash row (Dividend, Interest, Fee, ...),
# plus a few fields importers keep in extra. Only these specific values are
# exposed, never the provider payload itself: the provider's own type for the
# row (e.g. "Withholding Tax"), the Sure security the row relates to, and the
# rate from the row's currency to the account's currency stored on it.
# amount_currency is the currency of the amount, which that rate converts
# from, the same as `currency` here.
json.investment_activity_label transaction.investment_activity_label
json.provider_type transaction.provider_type
json.security_id transaction.serializable_security_id
json.exchange_rate transaction.numeric_exchange_rate
json.amount_currency transaction.entry.currency

# Excluded entries are left out of budget and report totals, and splitting
# marks the parent excluded. A split parent's amount is carried by its
# children, so a client summing a list should skip the parent. Callers that
# render many rows pass split_parent_ids (the set of entry ids with children)
# so split_parent costs no query per row; a single row falls back to an EXISTS.
json.excluded transaction.entry.excluded?
split_parent_ids = local_assigns[:split_parent_ids]
json.split_parent split_parent_ids ? split_parent_ids.include?(transaction.entry.id) : transaction.entry.split_parent?

# Account information
json.account do
  json.id transaction.entry.account.id
  json.name transaction.entry.account.name
  json.account_type transaction.entry.account.accountable_type.underscore
end

# Category information
if transaction.category.present?
  json.category do
    json.id transaction.category.id
    json.name transaction.category.name
    json.color transaction.category.color
    json.icon transaction.category.lucide_icon
  end
else
  json.category nil
end

# Merchant information
if transaction.merchant.present?
  json.merchant do
    json.id transaction.merchant.id
    json.name transaction.merchant.name
    json.logo_url api_merchant_logo_url(transaction.merchant)
  end
else
  json.merchant nil
end

# Tags
json.tags transaction.tags do |tag|
  json.id tag.id
  json.name tag.name
  json.color tag.color
end

# Transfer information (if this transaction is part of a transfer)
transfer = transaction.transfer
if transfer.present?
  json.transfer do
    json.id transfer.id

    # Other transaction in the transfer
    if transfer.inflow_transaction_id == transaction.id
      inflow_transaction = transaction
      other_transaction = transfer.outflow_transaction
    else
      inflow_transaction = transfer.inflow_transaction
      # When rendering the outflow, the inflow is the counterparty transaction.
      other_transaction = inflow_transaction
    end

    json.amount inflow_transaction.entry.amount_money.abs.format
    json.currency inflow_transaction.entry.currency

    if other_transaction.present?
      json.other_account do
        json.id other_transaction.entry.account.id
        json.name other_transaction.entry.account.name
        json.account_type other_transaction.entry.account.accountable_type.underscore
      end
    end
  end
else
  json.transfer nil
end

# Additional metadata
json.created_at transaction.created_at.iso8601
json.updated_at transaction.updated_at.iso8601

# Receipt the transaction was created from or matched to (see ReceiptScan), or null.
purchase = transaction.purchase
if (scan = purchase&.receipt_scan)
  # Whole numbers as integers, as the reading gave them.
  number = ->(value) { value && (value.frac.zero? ? value.to_i : value.to_f) }
  json.receipt do
    json.scan_id scan.id
    json.status scan.status
    json.merchant purchase.merchant
    # The currency the line items are in; null when none known was read, and the transaction's applies.
    json.currency(ReceiptScan.known_currency?(purchase.currency) ? purchase.currency : nil)
    json.review_reasons(scan.review_reasons.grep(Hash).select { _1["reason"].is_a?(String) })
    json.line_items purchase.items do |item|
      json.name item.name
      json.quantity number.call(item.quantity)
      json.amount number.call(item.gross_amount)
      json.discount number.call(item.discount)
      json.category_name item.category&.name
    end
  end
else
  json.receipt nil
end

# The purchase this transaction paid for, such as a scanned receipt, or null.
json.purchase_id transaction.purchase&.id

json.attachments transaction.attachments do |attachment|
  json.id attachment.id
  json.filename attachment.filename.to_s
  json.content_type attachment.content_type
  # Served by Api::V1::TransactionAttachmentsController with the caller's API credentials.
  json.url api_v1_transaction_attachment_url(transaction, attachment)
  json.thumbnail_url(attachment.variable? ? api_v1_transaction_attachment_url(transaction, attachment, variant: "thumbnail") : nil)
end
