# Looks for the transaction already recorded for a receipt's payment on the account the user
# picked, pending bank entries included. Name is ignored: receipt merchant names and bank
# descriptions rarely agree.
class ReceiptScan::Matcher
  Result = Data.define(:kind, :entries)

  TRANSACTIONS_JOIN = Entry::TRANSACTIONS_JOIN
  # Each receipt entry to its purchase and scan.
  RECEIPTS_JOIN = <<~SQL.squish.freeze
    INNER JOIN purchases ON purchases.transaction_id = entries.entryable_id AND entries.entryable_type = 'Transaction'
    INNER JOIN receipt_scans ON receipt_scans.id = purchases.receipt_scan_id
  SQL

  def initialize(scan, extraction)
    @scan = scan
    @extraction = extraction
  end

  # kind is :skip (this receipt is never matched), :none, :single, :ambiguous or
  # :duplicate_receipt (another receipt on the account already records this payment)
  def result
    earlier_receipt = earlier_receipt_entry
    return Result.new(kind: :duplicate_receipt, entries: [ earlier_receipt ]) if earlier_receipt
    return Result.new(kind: :skip, entries: []) if skip?

    candidates = bank_candidates.to_a
    kind = case candidates.size
    when 0 then :none
    when 1 then :single
    else :ambiguous
    end
    Result.new(kind:, entries: candidates)
  end

  private
    attr_reader :scan, :extraction

    def skip?
      extraction.document_kind != "receipt" ||
        ReceiptScan::NOT_ONE_BANK_CHARGE.include?(extraction.payment_method) ||
        extraction.currency != scan.account.currency ||
        extraction.total.nil? || extraction.total.zero? ||
        extraction.date.nil?
    end

    def same_payment
      scope = scan.account.entries
        .joins(TRANSACTIONS_JOIN)
        .where(amount: extraction.total, currency: extraction.currency, parent_entry_id: nil)
      placeholder_entry_id = scan.linked_transaction&.entry&.id
      placeholder_entry_id ? scope.where.not(id: placeholder_entry_id) : scope
    end

    # Another read, matchable receipt on this account for the same amount and receipt date (its
    # read date: a receipt merged into a bank entry carries the bank's). One paid another way, or by another seller
    # when both readings name theirs, is another purchase.
    def earlier_receipt_entry
      return if extraction.total.nil? || extraction.date.nil? || extraction.currency.blank?

      scope = same_payment
        .joins(RECEIPTS_JOIN)
        .merge(ReceiptScan.read)
        .where("entries.user_modified OR receipt_scans.matchable")
        .where("COALESCE(purchases.ordered_on, entries.date) = ?", extraction.date)
      scope = scope.where(purchases: { payment_method: [ "unknown", extraction.payment_method ] }) if extraction.payment_method != "unknown"
      scope.select("entries.*, purchases.nip AS receipt_nip, purchases.merchant AS receipt_merchant")
        .order(:created_at).find { |entry| !other_seller?(entry) }
    end

    # Both readings name the seller, and not the same one: by tax id when both have it, else by
    # name, where one name containing the other ("Lidl", "LIDL sp. z o.o.") is the same seller.
    def other_seller?(earlier)
      nips = [ earlier.receipt_nip, extraction.nip ].map { _1.to_s.gsub(/\D/, "") }
      return nips.first != nips.last if nips.all?(&:present?)

      names = [ earlier.receipt_merchant, extraction.merchant ].map { _1.to_s.downcase.gsub(/[^[:alnum:]]/, "") }
      names.all?(&:present?) && !names.first.include?(names.last) && !names.last.include?(names.first)
    end

    def bank_candidates
      window = ReceiptScan::MATCH_DATE_WINDOW.days

      scan.account.entries
        .payment_candidates(amount: extraction.total, currency: extraction.currency, dates: (extraction.date - window)..(extraction.date + window))
        .without_receipt
        .order(:date, :created_at)
    end
end
