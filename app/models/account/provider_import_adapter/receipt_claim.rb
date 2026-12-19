# How a provider import treats transactions made from scanned receipts: it claims a receipt for
# the bank's booking of its purchase, usually days after the receipt's date, and leaves receipts
# out of the other heuristic matches. An account no receipt was scanned for gets NONE, which
# imports as before receipts existed: no lock and no receipt lookup.
class Account::ProviderImportAdapter::ReceiptClaim
  # A scan uploaded while one row's import transaction is open, which finishes reading before it
  # commits, misses that row's entry: one row's import is far shorter than an AI read.
  def self.for(adapter)
    adapter.account.receipt_scans.exists? ? new(adapter) : NONE
  end

  class Null
    def candidates = Entry.all
    def claim(**) = nil
    def pending_candidates(candidates, _dates, transfer: false) = candidates
    def settled(pending_match, transfer:) = pending_match
    def receipt?(_entry) = false
    def find_receipt_transaction(**) = nil
  end

  NONE = Null.new

  def initialize(adapter)
    @adapter = adapter
  end

  # The entries the other heuristic matches may take: a receipt is claimed only by #claim.
  def candidates = Entry.without_receipt

  # What this row's booking takes: a receipt (an Entry, locked), :pending when it settles a pending
  # hold that the pending reconciliation finds, or nil.
  def claim(date:, amount:, currency:, source:, pending:, pending_transaction_id:, transfer:)
    return :pending if pending_transaction_id.present? && account.entries.exists?(external_id: pending_transaction_id, source:)
    # The kind a transfer sets would take the receipt out of budgets.
    return if transfer

    # Locked as a finishing scan locks it before looking for the bank's entry, so the two run one
    # after the other and each sees what the other wrote.
    ReceiptLocks.hold(accounts: account.id)
    return :pending if !pending && settles_receipt_hold?(date:, amount:, currency:, source:)

    unclaimed(find_receipt_transaction(date:, amount:, currency:), date:, amount:, currency:)
  end

  # For find_pending_transaction: a hold that claimed a receipt carries the receipt's date, up to
  # MATCH_DATE_WINDOW days either side of its own, and still waits for its booking while split or
  # excluded by the stale-pending cleanup. A transfer settles none of them: it would take the
  # receipt with it.
  def pending_candidates(candidates, dates, transfer: false)
    return candidates.without_receipt if transfer

    window = ReceiptScan::MATCH_DATE_WINDOW.days
    holds = candidates.unscope(where: %i[date excluded]).with_receipt.where(date: (dates.begin - window)..(dates.end + window))
    candidates.or(holds.not_excluded_or_split_parent)
      .or(holds.where("transactions.extra -> ? = 'true'::jsonb", Entry::AUTO_EXCLUDED_PENDING_KEY))
  end

  # The pending entry a booking settles, locked, as a finishing scan locks it to move its receipt
  # there; nil for a transfer once it holds a receipt.
  def settled(pending_match, transfer:)
    pending_match.entryable.lock! if pending_match.entryable.is_a?(Transaction)
    pending_match unless transfer && pending_match.transaction&.from_receipt?
  end

  def receipt?(entry)
    entry.entryable.is_a?(Transaction) && entry.entryable.from_receipt?
  end

  # The closest receipt this booking may be the payment of. Not one paid wholly or partly in cash,
  # an invoice (paid by its due date), a placeholder never read, or one whose reading isn't relied
  # on until the user has edited it: the scan doesn't match those either.
  def find_receipt_transaction(date:, amount:, currency:, date_window: ReceiptScan::MATCH_DATE_WINDOW)
    date = Date.parse(date.to_s) unless date.is_a?(Date)
    return if amount.to_d.zero?

    account.entries
      .payment_candidates(amount:, currency:, dates: (date - date_window.days)..(date + date_window.days))
      .where(external_id: nil)
      .with_receipt
      .without_cash_receipt
      .without_receipt(Purchase.not_receipt_documents)
      .without_unmatchable_receipt
      .to_a
      .min_by { |entry| [ (entry.date - date).abs, entry.created_at ] }
  end

  private
    attr_reader :adapter

    def account = adapter.account

    def settles_receipt_hold?(date:, amount:, currency:, source:)
      hold = adapter.find_pending_transaction(date:, amount:, currency:, source:) { pending_candidates(_1, _2) }
      hold&.transaction&.from_receipt? || false
    end

    # The receipt locked, or nil when another import claimed it, it was deleted, it no longer
    # matches or it became a transfer since it was found.
    def unclaimed(entry, date:, amount:, currency:)
      return unless entry

      date = Date.parse(date.to_s) unless date.is_a?(Date)
      begin
        ReceiptLocks.hold(transactions: entry.entryable_id, entries: entry)
      rescue ActiveRecord::RecordNotFound
        return
      end
      return unless entry.external_id.nil? && entry.amount == amount.to_d && entry.currency == currency
      return unless (entry.date - date).abs <= ReceiptScan::MATCH_DATE_WINDOW
      return if entry.excluded? && !entry.split_parent?
      return if entry.transaction.transfer?

      entry
    end
end
