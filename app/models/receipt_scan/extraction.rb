# What was read from a receipt (Ai::Generations::ScanReceipt), normalized: dates as Dates,
# the total as a BigDecimal, unknown kinds and payment methods as "other" and "unknown". VAT rows
# and line items keep string keys, as they are stored on the transaction.
ReceiptScan::Extraction = Data.define(
  :document_kind, :merchant, :nip, :date, :due_date, :total, :currency, :payment_method, :vat_breakdown, :line_items
) do
  def self.from_ai(value)
    value = value.to_h.deep_stringify_keys
    kinds = Ai::Generations::ScanReceipt::DOCUMENT_KINDS
    methods = Ai::Generations::ScanReceipt::PAYMENT_METHODS

    new(
      document_kind: value["document_kind"].to_s.in?(kinds) ? value["document_kind"].to_s : "other",
      merchant: value["merchant"].presence,
      nip: value["nip"].to_s.gsub(/\D/, "").presence,
      date: date(value["date"]),
      due_date: date(value["due_date"]),
      total: decimal(value["total"]),
      currency: value["currency"].to_s.upcase.presence,
      payment_method: value["payment_method"].to_s.in?(methods) ? value["payment_method"].to_s : "unknown",
      vat_breakdown: Array(value["vat_breakdown"]).map { _1.to_h.stringify_keys },
      line_items: Array(value["line_items"]).map { _1.to_h.stringify_keys }
    )
  end

  # Only a whole YYYY-MM-DD: strptime alone takes "2026-11-15/2026-11-16" as the first day.
  def self.date(value)
    text = value.to_s
    Date.strptime(text, "%Y-%m-%d") if text.match?(/\A\d{4}-\d{2}-\d{2}\z/)
  rescue Date::Error
    nil
  end

  # A line's amount after its discount. The discount is positive on a refund line too, where it
  # makes the negative amount smaller; an unreadable number counts as 0.
  def self.net(item)
    amount = decimal(item["amount"]) || BigDecimal("0")
    discount = decimal(item["discount"]) || BigDecimal("0")
    amount.negative? ? amount + discount : amount - discount
  end

  # A number, or a decimal string with a dot or a comma ("12.99", "12,99"); nil otherwise.
  def self.decimal(value)
    text = value.is_a?(Numeric) ? value.to_s : value.to_s.strip.tr(",", ".")
    BigDecimal(text) if text.match?(/\A-?\d+(\.\d+)?(e-?\d+)?\z/i)
  end
end
