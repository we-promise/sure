# Keeps the purchase of a receipt scan in step with what was read from the receipt. The receipt
# processor has already put the scan on its final transaction and categorized it, so the purchase
# only records that link and the items.
class Purchase::FromReceiptScan
  PAYMENT_METHODS = { "card" => "card", "cash" => "cash", "mixed" => "other" }.freeze

  # @param extraction_hash [Hash] a ReceiptExtraction as JSON (string keys)
  def self.sync!(scan, extraction_hash:, ai_metadata:)
    new(scan, extraction_hash, ai_metadata).sync!
  end

  def initialize(scan, extraction_hash, ai_metadata)
    @scan = scan
    @extraction = extraction_hash.to_h.stringify_keys
    @ai_metadata = ai_metadata
  end

  # @return [Purchase, nil] nil when the member who uploaded the scan was removed or is no longer
  #   in the scan's family: a purchase is always someone's in its own family.
  def sync!
    Purchase.transaction do
      # The uploader, then the account, in the order User#transfer_to_family! locks them, so a
      # transfer of the uploader or of the account's owner can't move either between this check
      # and the write. The transfer moves the scan with its account without locking the scan, so
      # it is locked last, under the account's lock. Locking reads them again; an uploader
      # removed since the scan was loaded is no uploader.
      uploader = User.lock.find_by(id: scan.user_id)
      next if uploader.nil?

      scan.account.lock!
      scan.lock!
      next unless uploader.family_id == scan.family_id

      purchase = Purchase.find_or_initialize_by(receipt_scan_id: scan.id)
      claimed_meanwhile = false
      begin
        record(purchase, transaction_owner(purchase))
      rescue ActiveRecord::RecordNotUnique
        # An order email linked the transaction between the lookup and the write; read the owner
        # again, once.
        raise if claimed_meanwhile

        claimed_meanwhile = true
        retry
      end
      purchase
    end
  end

  private
    # An order email may already have claimed the transaction; it keeps it and this receipt's
    # purchase stays unlinked for the user to sort out.
    def transaction_owner(purchase)
      Purchase.where(transaction_id: scan.transaction_id).where.not(id: purchase.id).first if scan.transaction_id
    end

    def record(purchase, owner)
      transaction = owner ? nil : scan.linked_transaction
      reasons = scan.review_reasons
      reasons += [ { "reason" => "already_linked", "purchase_id" => owner.id } ] if owner

      Purchase.transaction(requires_new: true) do
        purchase.update!(
          family: scan.family,
          user: scan.user,
          source: :receipt,
          linked_transaction: transaction,
          status: transaction ? :matched : :unmatched,
          matched_at: transaction ? (purchase.matched_at || Time.current) : nil,
          merchant: extraction["merchant"],
          ordered_on: extraction["date"].presence || scan.linked_transaction&.entry&.date,
          total: decimal(extraction["total"]),
          currency: extraction["currency"].presence || scan.account.currency,
          payment_method: PAYMENT_METHODS.fetch(extraction["payment_method"].to_s, "unknown"),
          review_reasons: reasons,
          ai_metadata:
        )
        replace_items(purchase)
      end
    end

    attr_reader :scan, :extraction, :ai_metadata

    def replace_items(purchase)
      categories = scan.family.categories.to_a
      purchase.items.delete_all
      Array(extraction["line_items"]).each_with_index do |item, position|
        purchase.items.create!(
          name: item["name"].presence || "?",
          quantity: decimal(item["quantity"]),
          amount: Purchase.storable_amount(ReceiptScan::Extraction.net(item)),
          category: Purchase::CategoryAllocator.category_named(categories, item["category_name"]),
          position:
        )
      end
    end

    # nil for no number, or one too large to store.
    def decimal(value)
      Purchase.storable_amount(BigDecimal(value.to_s))
    rescue ArgumentError
      nil
    end
end
