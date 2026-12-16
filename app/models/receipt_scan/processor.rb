# The requester of :scan_receipt: reads a processing ReceiptScan's file with the routed AI model
# (ai_generation, outside any database transaction), checks the reading and applies it under the
# scan's locks (apply_ai): onto the bank's entry for the payment when one is already here,
# otherwise onto the placeholder, split by category. Reading starts from the way that last
# worked for the account and model; an answer with a blocking problem moves on to the next way.
class ReceiptScan::Processor
  include Ai::Requester
  ai_feature :scan_receipt

  # Problems that make the extracted payment unreliable enough not to merge into a bank entry.
  BLOCKING_PROBLEMS = %w[missing_total zero_total missing_date currency_mismatch unknown_currency].freeze
  # Review reasons that keep a read receipt from being matched to a bank entry from either side:
  # the blocking problems, and a reading no way passed, which may hold only part of the receipt.
  UNMATCHABLE_REASONS = (BLOCKING_PROBLEMS + %w[incomplete_reading]).freeze
  # Why Ai::PdfReading gave up when a model answered every way it tried and no answer was usable:
  # the receipt was read and failed, unlike a file no route could read.
  UNUSABLE_ANSWERS = %w[InvalidOutput Refused ContextTooLong].freeze
  # Why a scan ended before or after its reading, in words written here, which are stored as they are.
  Failure = Class.new(StandardError)

  # Whether a read is good enough to stop at: a later way may read a total or date this one
  # couldn't. account: what the receipt's currency is checked against; today: the family's date,
  # which a future date is checked against.
  def self.acceptable?(value, account:, today:)
    extraction = with_stored_total(ReceiptScan::Extraction.from_ai(value), account:)
    (ReceiptScan::Validator.new(extraction, account:, today:).problems.map { _1["reason"] } & BLOCKING_PROBLEMS).empty?
  end

  # The total kept to the decimals it is stored with, so the split parts add up to it, and a
  # total that rounds to nothing (0.004) is checked as the zero it becomes. One too large for an
  # entry's amount (a misread barcode) is no total.
  def self.with_stored_total(extraction, account:)
    return extraction unless extraction.total

    code = ReceiptScan.known_currency?(extraction.currency) ? extraction.currency : account.currency
    total = extraction.total.round(precision_for(code))
    extraction.with(total: (total if storable_amount?(total)))
  end

  # Whether an entry's amount column can hold `amount`.
  def self.storable_amount?(amount)
    column = Entry.columns_hash["amount"]
    amount.abs < BigDecimal(10)**(column.precision - column.scale)
  end

  # The currency's decimals, but no more than an entry's amount stores (BTC has eight, the
  # column four): parts rounded finer would be rounded again on save and could exceed the total.
  def self.precision_for(currency_code)
    [ Money::Currency.new(currency_code).default_precision, Entry.columns_hash["amount"].scale ].min
  end

  # By id alone: a family transfer moves the scan while it waits, and it is read in its new
  # family rather than left processing. The run's ids are the scans its upload queued.
  def self.from_ai_job(window:, family_id:)
    ids = window.take_matching { |ids| ReceiptScan.where(id: ids).pluck(:id) }
    new(ReceiptScan.find_by(id: ids.first))
  end

  # scan: nil when it was deleted while the job waited.
  def initialize(scan)
    @scan = scan
  end

  # The generation for a scan still processing, or nil when there is nothing to read.
  def ai_generation
    return unless scan&.reload&.processing?

    unless (@placeholder = scan.linked_transaction)
      record_failure(Failure.new("The receipt's transaction was deleted"), reason: :transaction_deleted)
      return
    end
    unless scan.file.attached?
      record_failure(Failure.new("The receipt's file was deleted"), reason: :file_deleted)
      return
    end
    # Checked before anything is sent: the owner may have taken the account back while the scan
    # waited. It is checked again under the locks when the answer is applied.
    unless uploader_can_write?
      record_failure(Failure.new("The uploader can no longer change this account"), reason: :access_lost)
      return
    end

    reading = Ai::PdfReading.new(file: document_file, family:, user: scan.user, feature: :scan_receipt,
                                 max_pages: Ai::Generations::ScanReceipt::MAX_PAGES)
    @generation = reading.as_generation(Ai::Generations::ScanReceipt, start: last_passing_way(reading), accept: method(:acceptable?),
                                                                      category_names: family.categories.pluck(:name))
  end

  def apply_ai(result)
    return 0 unless scan

    @route = result.route
    @extraction = self.class.with_stored_total(ReceiptScan::Extraction.from_ai(result.value), account: scan.account)
    @candidate_id = bank_candidate_id

    outcome = with_completion_locks do
      next unless scan.processing?
      next :gone unless placeholder
      next :no_access unless uploader_can_write?

      apply_extraction
      scan.remember_reading!(@generation.outcome, tuned_model: @generation.tuned_model) if @generation&.outcome
      :applied
    end
    case outcome
    when :gone then record_failure(Failure.new("The receipt's transaction was deleted"), reason: :transaction_deleted)
    when :no_access then record_failure(Failure.new("The uploader can no longer change this account"), reason: :access_lost)
    end
    outcome == :applied ? 1 : 0
  rescue ActiveRecord::RecordNotFound => error
    # A row the completion locks or reads was deleted while the receipt was read. Unless the scan
    # went with it, it ends failed rather than stay processing: nothing reads it again.
    @scan = ReceiptScan.find_by(id: scan.id)
    record_failure(error, reason: :read_failed) if scan
    0
  end

  # A file no route of the uploader's can read waits for review with the reason; anything else,
  # an unusable answer on every way included, ends the scan as failed.
  def ai_failed(error)
    # Read again: a failed apply may have left unsaved changes, and the scan may be gone.
    return unless scan && (@scan = ReceiptScan.find_by(id: scan.id))

    @placeholder = scan.linked_transaction
    unless error.is_a?(Ai::Error::Unavailable) && UNUSABLE_ANSWERS.exclude?(error.reason.to_s)
      return record_failure(error, reason: error.is_a?(Ai::Error::Unavailable) ? :unusable_answer : :read_failed)
    end

    with_scan_locks do |transaction|
      next unless scan.processing?

      scan.flag!(:ai_unavailable, cause: error.reason.to_s)
      rename_unread(transaction.entry) if transaction
    end
  end

  def ai_correlation_id = scan && "receipt_scan:#{scan.id}"

  private
    attr_reader :scan, :extraction, :problems

    def family = scan.family

    def document_file
      DocumentFile.new(scan.file.download, content_type: scan.file.content_type, filename: scan.file.filename.to_s)
    end

    # nil when the uploader may not use any route: the reading then fails with the router's reason.
    def last_passing_way(reading)
      ReceiptScan.last_passing_way(account: scan.account, model: reading.model&.name)
    rescue Ai::Error::Unavailable
      nil
    end

    def acceptable?(value) = self.class.acceptable?(value, account: scan.account, today:)

    # A job runs in the app's zone, so the date is the family's: a receipt from today isn't
    # flagged as dated in the future.
    def today = family.local_date

    # The uploader is locked by id: they may have been removed meanwhile. The placeholder is read
    # again under its lock: the user may have edited it while the receipt was read. The bank
    # transaction the receipt may merge into is locked with it, in id order as a bulk edit locks
    # them, so neither waits for the other in the reverse order.
    def with_completion_locks
      with_scan_locks(user: scan.user_id, accounts: scan.account, bank_transaction_id: @candidate_id) do |transaction|
        @placeholder = transaction
        yield
      end
    end

    attr_reader :placeholder

    # The bank transaction a match would merge into, picked before any lock is taken. The match is
    # made again under the locks, and merge_into checks the payment again.
    def bank_candidate_id
      match = ReceiptScan::Matcher.new(scan, extraction).result
      match.entries.first.entryable_id if match.kind == :single
    end

    # Locks the scan with its transaction and entry, and those of `bank_transaction_id`, and
    # yields the scan's transaction read again, or nil when it was deleted.
    def with_scan_locks(bank_transaction_id: nil, **locks)
      transaction_id = Purchase.where(receipt_scan_id: scan.id).pick(:transaction_id)
      transaction_ids = [ transaction_id, bank_transaction_id ].compact
      entries = Entry.where(entryable_type: "Transaction", entryable_id: transaction_ids) if transaction_ids.any?
      ReceiptLocks.hold(**locks, transactions: transaction_ids, entries:, scan:) do
        transaction = Transaction.find_by(id: transaction_id) if transaction_id && scan.purchase&.transaction_id == transaction_id
        yield(transaction&.entry ? transaction : nil)
      end
    end

    # The upload's own rule, checked again: access can be lost while the receipt is read, and a
    # share can outlast a move of the account to another family or the uploader's deactivation.
    # The account may have been disabled or put up for deletion meanwhile too. The uploader is
    # read again, as the scan's copy may be stale.
    def uploader_can_write?
      scan.user.present? && User.where(id: scan.user_id, family_id: scan.family_id, active: true).exists? &&
        Account.writable_by(scan.user).visible.exists?(scan.account_id)
    end

    def apply_extraction
      @problems = ReceiptScan::Validator.new(extraction, account: scan.account, today:).problems
      problems.each { |problem| scan.flag!(problem["reason"], **problem.except("reason").symbolize_keys) }
      # No way of reading gave an answer that passed (a page went unread, or every answer had a
      # blocking problem): the first answer is applied, for the user to check. Flagged unless a
      # blocking problem already explains it, so a bank import doesn't claim part of a receipt.
      scan.flag!(:incomplete_reading) if @generation&.outcome&.passed? == false && !blocked?

      transaction = resolve_transaction
      fill(transaction) if transaction == placeholder
      # Recorded as read before the split: a receipt still being read can't be split.
      scan.update!(status: :completed) if scan.processing?
      record_reading

      categorize(transaction.entry)
    end

    def blocked? = (problems.map { _1["reason"] } & BLOCKING_PROBLEMS).any?

    # Only a scan still processing fails: another run may have finished it meanwhile. `reason` goes
    # to the review reasons, so the user can tell whether reading again may help.
    def record_failure(error, reason:)
      message = failure_message(error)
      failed = with_scan_locks do |transaction|
        next false unless scan.processing?

        scan.update!(status: :failed, error: message, review_reasons: scan.review_reasons + [ { "reason" => reason.to_s } ])
        rename_unread(transaction.entry) if transaction
        true
      end
      return unless failed

      DebugLogEntry.capture(
        category: "ai",
        level: "error",
        message: "Receipt extraction failed: #{message}",
        source: self.class.name,
        family:,
        account: scan.account,
        user: scan.user,
        metadata: { receipt_scan_id: scan.id, error_class: error&.class&.name }
      )
    end

    # Only text written here is kept. A provider's error can quote the request, the receipt's
    # contents included, and a database error its SQL and values: of those, only the class (and
    # an AI error's HTTP status) is kept.
    def failure_message(error)
      case error
      when nil then nil
      when Failure, Ai::Error::Unavailable then error.message
      when Ai::Error::Base then [ error.class.name, ("HTTP #{error.status}" if error.status) ].compact.join(", ")
      else error.class.name
      end
    end

    # The placeholder no longer says the receipt is being read, unless the user named it.
    def rename_unread(entry)
      entry.update!(name: I18n.t("receipt_scans.failed_name")) unless entry.locked?(:name)
    end

    # The transaction this receipt ends up on: the bank's, when exactly one bank entry is this
    # payment, otherwise the placeholder. A reading no way passed (a page went unread) may hold
    # only part of the receipt, such as one page's subtotal, so it is not matched to a payment.
    def resolve_transaction
      return placeholder if blocked?
      return placeholder if @generation&.outcome&.passed? == false

      match = ReceiptScan::Matcher.new(scan, extraction).result
      case match.kind
      when :single
        bank_entry = match.entries.first
        if bank_entry.entryable_id == @candidate_id
          merge_into(bank_entry.entryable)
        else
          # Another payment than the one locked with the placeholder: the user decides.
          scan.flag!(:possible_duplicates, entry_ids: [ bank_entry.id ])
          placeholder
        end
      when :ambiguous
        scan.flag!(:possible_duplicates, entry_ids: match.entries.map(&:id))
        placeholder
      when :duplicate_receipt
        scan.flag!(:duplicate_receipt, entry_id: match.entries.first.id)
        placeholder
      else
        placeholder
      end
    end

    # What the user added to the placeholder meanwhile (tags, notes, files) moves with the receipt.
    # The bank transaction and entry are already locked (with_completion_locks); they are read
    # again here.
    def merge_into(bank_transaction)
      bank_transaction = Transaction.lock.find_by(id: bank_transaction.id)
      bank_entry = bank_transaction && Entry.lock.find_by(id: bank_transaction.entry&.id)
      return placeholder unless bank_entry

      # Checked again: the entry may no longer be this payment since the matcher picked it.
      window = ReceiptScan::MATCH_DATE_WINDOW.days
      unless bank_entry.amount == extraction.total && bank_entry.currency == extraction.currency &&
             (extraction.date - window..extraction.date + window).cover?(bank_entry.date) &&
             (!bank_entry.excluded? || bank_entry.split_parent?) && Transaction::TRANSFER_KINDS.exclude?(bank_transaction.kind)
        return placeholder
      end

      # A transaction pays for one purchase. One an order email holds may still be this receipt's
      # payment, so the user decides.
      if (other = bank_transaction.purchase)
        other.receipt? ? scan.flag!(:duplicate_receipt, entry_id: bank_entry.id) : scan.flag!(:possible_duplicates, entry_ids: [ bank_entry.id ])
        return placeholder
      end

      # The user set something on the placeholder while the receipt was read: merging would drop
      # it. The user decides which one to keep.
      if placeholder.entry.locked_field_names.any?
        scan.flag!(:possible_duplicates, entry_ids: [ bank_entry.id ])
        return placeholder
      end

      blobs = placeholder.attachments.blobs.to_a
      if bank_transaction.attachments.count + blobs.size > Transaction::MAX_ATTACHMENTS_PER_TRANSACTION
        scan.flag!(:too_many_attachments, entry_id: bank_entry.id)
        return placeholder
      end

      bank_transaction.attachments.attach(blobs)
      bank_transaction.update!(tag_ids: (bank_transaction.tag_ids + placeholder.tag_ids).uniq)
      notes = [ bank_entry.notes, placeholder.entry.notes ].compact_blank.uniq.join("\n\n")
      bank_entry.update!(notes:) if notes != bank_entry.notes.to_s
      scan.purchase.update!(linked_transaction: bank_transaction)
      scan.reset_linked_transaction
      placeholder.attachments.detach
      # Read again, so the moved purchase isn't destroyed with the placeholder.
      placeholder.reload.entry.destroy!
      bank_transaction
    end

    # Fills in what the user hasn't set themselves while the receipt was read. An amount and its
    # currency go together: unless both were read and the user set neither, the placeholder keeps
    # its own pair (a total with no known currency stays in the receipt's details). A date Entry
    # can't hold (a misread decades back) stays in the receipt's details only.
    def fill(transaction)
      entry = transaction.entry
      read = {
        name: extraction.merchant.presence || I18n.t("receipt_scans.fallback_name"),
        date: (extraction.date if extraction.date && extraction.date > Entry.min_supported_date),
        amount: extraction.total,
        currency: (extraction.currency if ReceiptScan.known_currency?(extraction.currency))
      }.compact.reject { |attribute, _| entry.locked?(attribute) }
      read.except!(:amount, :currency) unless read.key?(:amount) && read.key?(:currency)
      entry.update!(read)
      entry.lock_saved_attributes!
      entry.sync_account_later
    end

    def precision
      self.class.precision_for(ReceiptScan.known_currency?(extraction.currency) ? extraction.currency : scan.account.currency)
    end

    # A payment the user already split keeps their parts. An unmatchable reading is flagged rather
    # than split: a split counts as the user's edit, which would let a bank import claim it. A reading
    # with a negative discount isn't split: its lines can add up only because of that discount.
    def categorize(entry)
      return if extraction.total.nil? || entry.amount != extraction.total || entry.currency != extraction.currency
      return if problems.any? { _1["reason"] == "negative_discount" }
      return if entry.split_parent? || entry.entryable.category_set_by_user?

      groups = Purchase::CategoryAllocator.new(total: extraction.total, items: extraction.line_items, categories: family.categories, precision:).groups
      if groups.one?
        entry.entryable.update!(category: groups.first[:category]) if groups.first[:category]
      elsif groups.many? && entry.entryable.pending?
        # A pending transaction can't be split; the user splits it once the bank books it.
        scan.flag!(:split_after_booking)
      elsif groups.many? && unmatchable?
        scan.flag!(:split_after_review)
      elsif groups.many? && groups.all? { self.class.storable_amount?(_1[:amount]) }
        tag_ids = entry.entryable.tag_ids
        entry.split_once!(groups.map { |group| split_for(group, tag_ids:) }, lock_attributes: true)
      end
    end

    def unmatchable? = scan.review_reasons.any? { UNMATCHABLE_REASONS.include?(_1["reason"]) }

    def split_for(group, tag_ids:)
      label = group[:category]&.name || I18n.t("receipt_scans.uncategorized_split_name")
      { name: [ extraction.merchant, label ].compact.join(" — "), amount: group[:amount], category_id: group[:category]&.id, tag_ids: }
    end

    # The reading, on the scan's purchase, replacing an earlier one. What read it is kept too, so
    # results can be compared after a model or prompt change.
    def record_reading
      purchase = scan.purchase
      purchase.update!(
        document_kind: extraction.document_kind,
        merchant: extraction.merchant,
        nip: extraction.nip,
        ordered_on: storable_date(extraction.date),
        due_on: storable_date(extraction.due_date),
        total: extraction.total,
        currency: extraction.currency,
        payment_method: extraction.payment_method,
        ai_metadata: {
          "endpoint" => @route&.model&.endpoint&.name,
          "model" => @route&.model&.name,
          "prompt" => @route&.prompt.presence || Ai::Generations::ScanReceipt.prompt_key,
          "read_with" => @generation&.outcome&.way&.to_s,
          "extracted_at" => Time.current.iso8601,
          "raw_output" => extraction.to_h.as_json,
          "validation" => problems
        }
      )
      replace_items(purchase)
    end

    def replace_items(purchase)
      categories = family.categories.to_a
      purchase.items.delete_all
      extraction.line_items.each_with_index do |item, position|
        purchase.items.create!(
          name: item["name"].to_s.presence || "?",
          quantity: storable_decimal(item["quantity"]),
          # Unread when the receipt's own amount is: the discount alone is no line total.
          amount: (Purchase.storable_amount(ReceiptScan::Extraction.net(item)) if ReceiptScan::Extraction.decimal(item["amount"])),
          discount: storable_decimal(item["discount"]),
          category: Purchase::CategoryAllocator.category_named(categories, item["category_name"]),
          position:
        )
      end
    end

    def storable_decimal(value) = Purchase.storable_amount(ReceiptScan::Extraction.decimal(value))

    # PostgreSQL's calendar is proleptic Gregorian: a Julian date Ruby reads (1500-02-29) has no day there.
    def storable_date(date) = (date unless date.nil? || date.julian?)
end
