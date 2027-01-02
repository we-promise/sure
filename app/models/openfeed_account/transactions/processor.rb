# frozen_string_literal: true

class OpenfeedAccount::Transactions::Processor
  include CurrencyNormalizable, OpenfeedAccount::DataHelpers

  attr_reader :openfeed_account

  def initialize(openfeed_account)
    @openfeed_account = openfeed_account
  end

  def process
    stored_rows = openfeed_account.raw_transactions_payload # nil until a fetch succeeds
    rows = stored_rows || []
    imported = 0
    skipped = 0
    errors = []

    # Posted rows go first, so a pending row still listed recreates its entry if a posted row claims it
    pending, posted = rows.partition { |row| pending_row?(row) }
    (posted + pending).each do |row|
      process_transaction(row) ? imported += 1 : skipped += 1
    rescue => e
      errors << { transaction_id: row["transactionId"], error_class: e.class.name, error: e.message }
    end

    # A posted row that failed may be the one that settles a pending entry
    pruned_count = stored_rows && errors.empty? ? settle_pending_entries(rows) : 0

    result = {
      success: errors.empty?,
      total: rows.size,
      imported: imported,
      skipped: skipped,
      failed: errors.size,
      pruned_pending: pruned_count,
      errors: errors
    }

    capture_incomplete(result) if skipped.positive? || errors.any?
    trim_stored_transactions(rows) if errors.empty?

    result
  end

  private

    def account
      openfeed_account.current_account
    end

    def import_adapter
      @import_adapter ||= Account::ProviderImportAdapter.new(account)
    end

    # Returns nil for a row that is skipped
    def process_transaction(row)
      return unless usable_row?(row)

      import_adapter.import_transaction(
        external_id: external_id(row),
        amount: -parse_decimal(row["amount"]), # openfeed reports money out as negative
        currency: parse_currency(row["currency"]) || openfeed_account.currency,
        date: transaction_date(row, time_zone: openfeed_account.openfeed_item.time_zone),
        name: name_for(row),
        source: "openfeed",
        merchant: merchant_for(row),
        notes: row["reference"].presence,
        extra: { "openfeed" => metadata_for(row) },
        # A hold can be released, which deletes its entry, so it never claims one the user entered
        allow_heuristic_matching: !pending_row?(row),
        replace_extra_namespaces: [ "openfeed" ]
      )
    end

    def external_id(row)
      "openfeed_#{row["transactionId"]}"
    end

    # Runs after the import, when an entry claimed by its posted version is no longer pending.
    def settle_pending_entries(rows)
      clear_posted_pending_flags(rows)
      prune_stale_pending_entries(rows)
    end

    # The import leaves an excluded entry as it is, so its flag outlives the pending row
    def clear_posted_pending_flags(rows)
      posted_ids = rows.filter_map { |row| external_id(row) unless pending_row?(row) }

      pending_entries.where(external_id: posted_ids).find_each do |entry|
        with_locked_pending_entry(entry) { clear_pending_flag(entry) }
      end
    end

    def prune_stale_pending_entries(rows)
      stale = pending_entries.where.not(external_id: rows.map { |row| external_id(row) })
      outcomes = stale.map { |entry| settle_stale_entry(entry) }.tally
      capture_kept_entries(outcomes[:kept]) if outcomes[:kept]

      outcomes.fetch(:deleted, 0)
    end

    def settle_stale_entry(entry)
      with_locked_pending_entry(entry) do
        if !holds_user_work?(entry)
          entry.destroy!
          :deleted
        # An entry with an open duplicate suggestion stays pending, because only a pending entry can be merged.
        elsif !entry.transaction.potential_duplicate_entry
          clear_pending_flag(entry)
          :kept
        end
      end
    end

    # Yields under both row locks, so a change saved since the entry was selected counts.
    # A row locked elsewhere is left for the next sync: attaching a file and analyzing it
    # lock the two rows in opposite orders, so waiting here could deadlock with one of them.
    def with_locked_pending_entry(entry)
      Entry.transaction do
        Transaction.lock("FOR UPDATE SKIP LOCKED").find(entry.entryable_id)
        entry.lock!("FOR UPDATE SKIP LOCKED")
        yield if entry.transaction.pending?
      end
    rescue ActiveRecord::RecordNotFound
      nil # Locked elsewhere, or deleted since it was selected
    end

    # What deleting the entry would lose. Its transaction's own locks don't count, because
    # automatic categorization sets those too.
    def holds_user_work?(entry)
      entry.protected_from_sync? || entry.locked_attributes.present? || entry.transaction.attachments.attached?
    end

    def clear_pending_flag(entry)
      extra = entry.transaction.extra
      entry.transaction.update!(extra: extra.merge("openfeed" => extra["openfeed"].except("pending")))
    end

    def pending_entries
      account.entries
        .joins("INNER JOIN transactions ON transactions.id = entries.entryable_id AND entries.entryable_type = 'Transaction'")
        .where(source: "openfeed")
        .where(Transaction.pending_sql("transactions", providers: [ "openfeed" ]))
    end

    def name_for(row)
      name = row.values_at("merchantName", "description").compact_blank.uniq.join(" - ").presence ||
        row["transactionType"].presence ||
        I18n.t("transactions.unknown_name")
      name.first(255)
    end

    def merchant_for(row)
      merchant_name = row["merchantName"].to_s.strip
      return if merchant_name.blank?

      import_adapter.find_or_create_merchant(
        provider_merchant_id: "openfeed_merchant_#{Digest::SHA256.hexdigest(merchant_name.downcase)[0, 32]}",
        name: merchant_name,
        source: "openfeed"
      )
    rescue ActiveRecord::RecordInvalid => e
      openfeed_account.openfeed_item.capture_debug_log(
        "Failed to store an openfeed merchant",
        level: "warn",
        source: self.class.name,
        openfeed_account: openfeed_account,
        transaction_id: row["transactionId"],
        error_class: e.class.name,
        error: e.message
      )
      nil
    end

    def metadata_for(row)
      {
        "pending" => pending_row?(row),
        "transaction_type" => row["transactionType"],
        "merchant_category_code" => row["merchantCategoryCode"],
        "reference" => row["reference"],
        "biller_code" => row["billerCode"],
        "biller_name" => row["billerName"],
        "apca_number" => row["apcaNumber"]
      }.compact_blank
    end

    # Every sync reprocesses the stored rows, so imported ones older than the overlap are dropped.
    # The newest posted row always stays, because the importer counts back from it.
    # Pending rows stay too, because an entry stops being pending once its row is not stored.
    def trim_stored_transactions(rows)
      dates = rows.map { |row| transaction_date(row, time_zone: "UTC") unless pending_row?(row) }
      newest = dates.compact.max
      return if newest.nil?

      cutoff = newest - OpenfeedItem::Importer::INCREMENTAL_OVERLAP_DAYS.days
      kept = rows.zip(dates).filter_map { |row, date| row if date.nil? || date >= cutoff }
      openfeed_account.upsert_openfeed_transactions_snapshot!(kept) if kept.size < rows.size
    end

    def capture_kept_entries(count)
      openfeed_account.openfeed_item.capture_debug_log(
        "Kept openfeed transactions the user changed that are no longer listed as pending",
        level: "info",
        source: self.class.name,
        openfeed_account: openfeed_account,
        kept: count
      )
    end

    def capture_incomplete(result)
      openfeed_account.openfeed_item.capture_debug_log(
        "openfeed transaction processing completed with skipped or failed rows",
        level: result[:success] ? "info" : "warn",
        source: self.class.name,
        openfeed_account: openfeed_account,
        **result.slice(:total, :imported, :skipped, :failed, :pruned_pending),
        errors: result[:errors].first(10)
      )
    end
end
