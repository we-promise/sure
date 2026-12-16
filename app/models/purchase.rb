# Something a family member bought, as read from a scanned receipt, with its line items and the
# transaction that paid for it.
class Purchase < ApplicationRecord
  belongs_to :family
  # Who uploaded it; nil once that member is removed.
  belongs_to :user, optional: true
  # Not `:transaction`: that name would shadow ActiveRecord::Base#transaction.
  belongs_to :linked_transaction, class_name: "Transaction", foreign_key: :transaction_id, optional: true, inverse_of: :purchase
  # The scan goes with its purchase, file and all.
  belongs_to :receipt_scan, optional: true, dependent: :destroy, inverse_of: :purchase

  has_many :items, -> { order(:position) }, class_name: "PurchaseItem", dependent: :delete_all, inverse_of: :purchase

  enum :source, { receipt: "receipt" }, validate: true
  enum :payment_method, {
    card: "card",
    cash: "cash",
    mixed: "mixed",
    unknown: "unknown"
  }, prefix: :paid_by, validate: true

  # Read from a receipt scan and linked to a transaction.
  scope :scanned, -> { where.not(receipt_scan_id: nil).where.not(transaction_id: nil) }
  scope :being_read, -> { where(receipt_scan_id: ReceiptScan.processing.select(:id)) }
  scope :unmatchable, -> { where(receipt_scan_id: ReceiptScan.unmatchable.select(:id)) }
  # Paid fully or partly in cash: the total is not one bank charge.
  scope :paid_in_cash, -> { where(payment_method: ReceiptScan::NOT_ONE_BANK_CHARGE) }
  # An invoice or another document, paid by its due date rather than on the day it is dated.
  scope :not_receipt_documents, -> { where.not(document_kind: [ nil, "receipt" ]) }

  # The transactions holding these purchases' receipts, as a subquery without NULLs.
  def self.receipt_transaction_ids = scanned.select(:transaction_id)

  # An amount read by the AI, or nil when it is too large to store (a misread barcode number).
  # Checked as rounded to the column's scale, as it is saved.
  def self.storable_amount(value)
    value if value && ReceiptScan::Processor.storable_amount?(value.round(Entry.columns_hash["amount"].scale))
  end
end
