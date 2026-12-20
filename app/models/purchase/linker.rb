# Links a purchase to its payment and categorizes or splits that transaction by what was bought,
# unless the user categorized or split it (then only on apply_categories!). A receipt stays on
# the transaction it was scanned onto.
class Purchase::Linker
  def initialize(purchase)
    @purchase = purchase
  end

  def link!(entry, manual: false)
    transaction = entry.entryable
    raise Purchase::LinkError, "Only transactions can be linked" unless transaction.is_a?(Transaction)
    raise Purchase::LinkError, "A receipt stays on its own transaction" if purchase.receipt?

    # The owner and the account are held so a family transfer of either waits and then unlinks
    # the purchase, or has moved it and the checks below refuse.
    ReceiptLocks.hold(user: purchase.user_id, accounts: entry.account_id, transactions: transaction, entries: entry, purchase:) do
      # By hand only while a payment is awaited or was marked as never paid, so it can't take an
      # email over from its reading.
      raise Purchase::LinkError, "The purchase can't be linked by hand now" if manual && !purchase.linkable?
      raise Purchase::LinkError, "The account can't be changed by this user" unless annotatable?(entry)
      existing = Purchase.where(transaction_id: transaction.id).where.not(id: purchase.id)
      raise Purchase::LinkError, "The transaction already belongs to another purchase" if existing.exists?
      if purchase.transaction_id.present? && purchase.transaction_id != transaction.id
        raise Purchase::LinkError, "The purchase is already linked to another transaction"
      end
      # An automatic pick is checked again on the locked rows, so a later run can find the right
      # payment; a manual link is flagged instead.
      reason = mismatch_reason(entry)
      if !manual && (reason || !Purchase::Matcher.new(purchase).candidate?(entry))
        raise Purchase::LinkError, "The transaction no longer matches the order"
      end

      purchase.update!(
        linked_transaction: transaction,
        status: :matched,
        matched_at: Time.current,
        match_candidate_entry_ids: []
      )
      forget_candidate_elsewhere(entry)
      attach_receipt_files(transaction)

      if reason
        purchase.flag!(reason, entry_id: entry.id)
      else
        categorize(entry)
      end
    end
  end

  # True when the order's categories weren't applied only because the user had chosen the
  # transaction's category, and applying them would change it.
  def categories_held_back?
    transaction = purchase.linked_transaction
    return false unless purchase.matched? && transaction

    entry = transaction.entry
    return false if entry.split_parent? || entry.split_child? || mismatch_reason(entry) || !transaction.category_set_by_user?

    groups = allocation
    (groups.many? && splittable?(groups, entry)) || (groups.one? && groups.first[:category].present? && groups.first[:category].id != transaction.category_id)
  end

  # Applies the order's categories over the one the user chose, when they ask for it.
  def apply_categories!(user)
    with_linked_locks do |transaction|
      raise Purchase::LinkError, "The purchase isn't linked to a transaction" unless purchase.matched? && transaction

      entry = transaction.entry
      raise Purchase::LinkError, "The account can't be changed by this user" unless annotatable?(entry, user)
      raise Purchase::LinkError, "The transaction doesn't match the order" if mismatch_reason(entry)
      raise Purchase::LinkError, "The transaction is already split" if entry.split_parent? || entry.split_child?
      raise Purchase::LinkError, "The transaction can't be split" if categorize(entry, user, override_user: true) == false
    end
  end

  # Reopens the purchase for matching and remembers the entry as not its payment. Returns false
  # when nothing is linked; raises when `by` can't change the transaction linked under the locks.
  def unlink!(by: nil)
    return false if purchase.receipt?

    with_linked_locks do |transaction|
      next false unless transaction
      raise Purchase::LinkError, "The account can't be changed by this user" if by && !annotatable?(transaction.entry, by)

      detach_receipt_files(transaction)
      purchase.update!(
        linked_transaction: nil,
        matched_at: nil,
        rejected_entry_ids: purchase.rejected_entry_ids | [ transaction.entry.id ],
        status: :awaiting_payment
      )
      true
    end
  end

  private
    attr_reader :purchase

    # Locks the linked transaction and its entry with the purchase, and yields the transaction,
    # or nil when the purchase is no longer linked to it.
    def with_linked_locks
      transaction_id = Purchase.where(id: purchase.id).pick(:transaction_id)
      entries = Entry.where(entryable_type: "Transaction", entryable_id: transaction_id) if transaction_id
      ReceiptLocks.hold(transactions: transaction_id, entries:, purchase:) do
        transaction = Transaction.find_by(id: transaction_id) if transaction_id && purchase.transaction_id == transaction_id
        yield(transaction&.entry ? transaction : nil)
      end
    end

    # The receipt goes along with the payment, unless the transaction has no room left for it.
    def attach_receipt_files(transaction)
      blobs = purchase.receipt_files.blobs.where.not(id: transaction.attachments_attachments.select(:blob_id)).to_a
      return if blobs.empty?

      if transaction.attachments.count + blobs.size > Transaction::MAX_ATTACHMENTS_PER_TRANSACTION
        purchase.flag!(:too_many_attachments, entry_id: transaction.entry.id)
      else
        transaction.attachments.attach(blobs)
      end
    end

    # Removes only the attachment records: the files stay on the purchase.
    def detach_receipt_files(transaction)
      transaction.attachments_attachments.where(blob_id: purchase.receipt_files.blobs.select(:id)).delete_all
    end

    # Other purchases waiting for a pick (e.g. an identical order) no longer offer this entry.
    def forget_candidate_elsewhere(entry)
      Purchase.where(family_id: purchase.family_id).where.not(id: purchase.id)
        .where("? = ANY(match_candidate_entry_ids)", entry.id)
        .update_all([ "match_candidate_entry_ids = array_remove(match_candidate_entry_ids, ?::uuid), updated_at = ?", entry.id, Time.current ])
    end

    def annotatable?(entry, user = purchase.user)
      Account.annotatable_by(user).where(id: entry.account_id, family_id: purchase.family_id).exists?
    end

    # Why the purchase's items can't be applied to this entry, or nil when they can.
    def mismatch_reason(entry)
      transaction = entry.entryable
      if purchase.total.nil? || entry.amount != purchase.total || entry.currency != purchase.currency
        :amount_differs
      elsif transaction.pending?
        :pending
      elsif transaction.transfer?
        :transfer
      end
    end

    # Returns false when the order needs a split the transaction can't take.
    def categorize(entry, user = purchase.user, override_user: false)
      transaction = entry.entryable
      return if entry.split_parent? || entry.split_child?
      return if !override_user && transaction.category_set_by_user?

      groups = allocation
      if groups.one?
        category = groups.first[:category]
        return unless category

        transaction.enrich_attribute(:category_id, category.id, source: "purchase", ignore_locks: true)
        transaction.lock_attr!(:category_id)
      elsif groups.many?
        return false unless splittable?(groups, entry, user)

        # The parts carry the transaction's tags, as the receipt scan's split does.
        tag_ids = transaction.tag_ids
        entry.split_once!(groups.map { |group| split_for(group, tag_ids:) }, lock_attributes: true)
      end
    end

    # A total finer than the currency's smallest unit, or a part too large to store, leaves the
    # transaction unsplit. Splitting changes the ledger, so it needs write access, not just the
    # annotation access that categorizing does.
    def splittable?(groups, entry, user = purchase.user)
      return false if entry.excluded? || entry.entryable.receipt_processing?
      return false unless user && Account.writable_by(user).exists?(entry.account_id)

      purchase.total == purchase.total.round(precision) && groups.all? { ReceiptScan::Processor.storable_amount?(_1[:amount]) }
    end

    def allocation
      Purchase::CategoryAllocator.new(total: purchase.total, items: allocator_items, categories: purchase.family.categories, precision:).groups
    end

    # The parts are rounded to the currency's decimals, but no finer than an entry's amount stores
    # (BTC has eight, the column four), so they add up to the transaction's amount once saved.
    def precision
      [ Money::Currency.new(purchase.currency.to_s).default_precision, Entry.columns_hash["amount"].scale ].min
    rescue Money::Currency::UnknownCurrencyError
      2
    end

    def allocator_items
      purchase.items.includes(:category).map do |item|
        { "name" => item.name, "amount" => item.amount.to_s, "category_name" => item.category&.name }
      end
    end

    def split_for(group, tag_ids:)
      label = group[:category]&.name || I18n.t("purchases.uncategorized_split_name")
      { name: [ purchase.merchant, label ].compact.join(" — "), amount: group[:amount], category_id: group[:category]&.id, tag_ids: }
    end
end
