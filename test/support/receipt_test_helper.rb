# Receipt test data: a clean card receipt in USD (the currency of the fixture accounts) unless
# overridden, as the model answers it (receipt_ai_answer, for stub_ai) or as the processor reads
# it (build_receipt_extraction), and a scanned receipt stored on a transaction (attach_receipt).
module ReceiptTestHelper
  def receipt_ai_answer(**overrides)
    {
      document_kind: "receipt",
      merchant: "Corner Grocer",
      nip: nil,
      date: (Date.current - 1.day).iso8601,
      due_date: nil,
      total: 50.0,
      currency: "USD",
      payment_method: "card",
      vat_breakdown: [],
      line_items: [
        { name: "Cheese", quantity: 1, amount: 30.0, discount: 0, category_name: "Food & Drink" },
        { name: "Soap", quantity: 1, amount: 20.0, discount: 0, category_name: nil }
      ]
    }.merge(overrides)
  end

  # Puts a scanned receipt on the transaction (or an entry's), or changes the one it has: its scan
  # (status, review_reasons) and its purchase (any other attribute: payment_method,
  # document_kind, ordered_on, merchant, nip...). Returns the scan.
  def attach_receipt(transaction, status: "completed", review_reasons: [], user: nil, **reading)
    transaction = transaction.entryable if transaction.is_a?(Entry)
    account = transaction.entry.account
    purchase = Purchase.find_by(transaction_id: transaction.id)
    if purchase&.receipt_scan
      purchase.receipt_scan.update!(status:, review_reasons:)
      purchase.update!(reading)
    else
      scan = ReceiptScan.create!(family: account.family, account:, user: user || account.family.users.order(:created_at).first, status:, review_reasons:)
      Purchase.create!(family: account.family, user: scan.user, source: :receipt, receipt_scan: scan, linked_transaction: transaction, **reading)
    end
    transaction.reset_purchase
    transaction.reset_receipt_scan
    transaction.receipt_scan
  end

  def build_receipt_extraction(**overrides)
    date = overrides.key?(:date) ? overrides[:date]&.iso8601 : (Date.current - 1.day).iso8601
    answer = receipt_ai_answer(**overrides.except(:date, :total), date:)
    ReceiptScan::Extraction.from_ai(answer).then do |extraction|
      overrides.key?(:total) ? extraction.with(total: overrides[:total]) : extraction
    end
  end
end
