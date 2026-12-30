class EnableBankingAccount::Transactions::Processor
  attr_reader :enable_banking_account

  def initialize(enable_banking_account)
    @enable_banking_account = enable_banking_account
  end

  def process
    # Once the account is linked, rows stored by an early fetch are kept even
    # if it is unlinked later (see EnableBankingItem::Importer).
    if enable_banking_account.early_fetched_at && enable_banking_account.current_account.present?
      enable_banking_account.update_columns(early_fetched_at: nil)
    end

    unless enable_banking_account.raw_transactions_payload.present?
      Rails.logger.info "EnableBankingAccount::Transactions::Processor - No transactions in raw_transactions_payload for enable_banking_account #{enable_banking_account.id}"
      return { success: true, total: 0, imported: 0, failed: 0, errors: [] }
    end

    total_count = enable_banking_account.raw_transactions_payload.count
    Rails.logger.info "EnableBankingAccount::Transactions::Processor - Processing #{total_count} transactions for enable_banking_account #{enable_banking_account.id}"

    imported_count = 0
    skipped_count = 0
    failed_count = 0
    errors = []

    # The first fetch can store more history than the user asked for (it runs with
    # strategy=longest, possibly before the setup modal sets sync_start_date), so
    # rows before sync_start_date are kept raw but not imported. Read from the
    # database: the setup modal can set the date while a sync that loaded the
    # item earlier is still running.
    sync_start_date = EnableBankingItem.where(id: enable_banking_account.enable_banking_item_id).pick(:sync_start_date)
    timezone = enable_banking_account.current_account&.family&.timezone

    shared_adapter = if enable_banking_account.current_account.present?
      Account::ProviderImportAdapter.new(enable_banking_account.current_account)
    end

    # Fetch once per sync batch rather than once per transaction (each row gets its
    # own Processor instance below) -- avoids repeating the same family-scoped
    # merchant queries for every imported row.
    shared_known_merchant_names = enable_banking_account.current_account&.family&.known_merchant_names || []

    # Same reasoning: read once per sync batch. Scoped to the rows stored under a
    # synthesised content hash, which are the only ones a later identifier can
    # claim, so this does not grow with the account's history.
    shared_identifierless_external_ids =
      EnableBankingEntry::Processor.identifierless_external_ids_for(enable_banking_account.current_account)

    # Pre-fetch external_ids that must not be re-imported.
    # One query per category per sync; O(1) Set lookup per transaction — avoids N+1.
    excluded_ids = if enable_banking_account.current_account
      account_id = enable_banking_account.current_account.id

      # 1. Manually merged: pending entries the user explicitly merged into a posted transaction.
      #    Uses a lateral join to extract merged_from_external_id from the manual_merge JSON
      #    (handles both Array current format and legacy Hash format via jsonb_typeof).
      manually_merged_ids = Transaction.joins(:entry)
                                       .where(entries: { account_id: account_id })
                                       .where("transactions.extra ? 'manual_merge'")
                                       .joins(
                                         Arel.sql(<<~SQL.squish)
                                           CROSS JOIN LATERAL jsonb_array_elements(
                                             CASE jsonb_typeof(transactions.extra->'manual_merge')
                                             WHEN 'array'  THEN transactions.extra->'manual_merge'
                                             WHEN 'object' THEN jsonb_build_array(transactions.extra->'manual_merge')
                                             ELSE '[]'::jsonb
                                             END
                                           ) AS merge_elem
                                         SQL
                                       )
                                       .pluck(Arel.sql("merge_elem->>'merged_from_external_id'"))
                                       .compact
                                       .to_set

      # 2. Auto-claimed: pending entries that were automatically matched to a booked transaction
      #    by the amount/date heuristic. Their old external_ids are stored in
      #    extra["auto_claimed_pending_ids"] so they are not re-imported as new pending entries
      #    on subsequent syncs (the stored raw payload still contains the old pending data).
      auto_claimed_ids = Transaction.joins(:entry)
                                    .where(entries: { account_id: account_id })
                                    .where("transactions.extra ? 'auto_claimed_pending_ids'")
                                    .joins(
                                      Arel.sql(<<~SQL.squish)
                                        CROSS JOIN LATERAL jsonb_array_elements_text(
                                          transactions.extra->'auto_claimed_pending_ids'
                                        ) AS claimed_id
                                      SQL
                                    )
                                    .pluck(Arel.sql("claimed_id"))
                                    .compact
                                    .to_set

      # 3. Superseded: rows whose synthesised external_id was claimed by the same
      #    movement arriving later with an identifier the ASPSP had not yet
      #    assigned. The stored raw payload still holds the identifierless row, so
      #    without this it would be reimported as a separate transaction.
      superseded_ids = Transaction.joins(:entry)
                                  .where(entries: { account_id: account_id })
                                  .where("transactions.extra ? 'superseded_external_ids'")
                                  .joins(
                                    Arel.sql(<<~SQL.squish)
                                      CROSS JOIN LATERAL jsonb_array_elements_text(
                                        transactions.extra->'superseded_external_ids'
                                      ) AS superseded_id
                                    SQL
                                  )
                                  .pluck(Arel.sql("superseded_id"))
                                  .compact
                                  .to_set

      manually_merged_ids | auto_claimed_ids | superseded_ids
    else
      Set.new
    end

    pending_external_ids = open_pending_external_ids

    rows_in_settlement_order(pending_external_ids).each do |transaction_data, index|
      begin
        ext_id = external_ids[index]

        if ext_id && excluded_ids.include?(ext_id)
          Rails.logger.info("EnableBankingAccount::Transactions::Processor - Skipping re-import of manually merged pending transaction: #{ext_id}")
          skipped_count += 1
          next
        end

        if sync_start_date && EnableBankingEntry::Processor.transaction_date(transaction_data, timezone) < sync_start_date &&
           !updates_imported_purchase?(transaction_data, ext_id, pending_external_ids)
          skipped_count += 1
          next
        end

        result = EnableBankingEntry::Processor.new(
          transaction_data,
          enable_banking_account: enable_banking_account,
          import_adapter: shared_adapter,
          known_merchant_names: shared_known_merchant_names,
          identifierless_external_ids: shared_identifierless_external_ids,
          excluded_external_ids: excluded_ids,
          external_id: ext_id,
          pending_external_ids: pending_external_ids
        ).process

        if result.nil?
          failed_count += 1
          errors << { index: index, transaction_id: transaction_data[:transaction_id], error: "No linked account" }
        else
          imported_count += 1

          # An identifierless row just stored under its content hash becomes
          # claimable by the same movement appearing later in this very batch
          # carrying the identifier the ASPSP has since assigned. Pending rows stay
          # out, as they do in identifierless_external_ids_for: their settlement
          # belongs to ProviderImportAdapter's pending->booked reconciliation.
          if ext_id && EnableBankingEntry::Processor.identifierless?(transaction_data) &&
             !EnableBankingEntry::Processor.pending_payload?(transaction_data)
            shared_identifierless_external_ids.add(ext_id)
          end
        end
      rescue ArgumentError => e
        failed_count += 1
        transaction_id = transaction_data.try(:[], :transaction_id) || transaction_data.try(:[], "transaction_id") || "unknown"
        error_message = "Validation error: #{e.message}"
        Rails.logger.error "EnableBankingAccount::Transactions::Processor - #{error_message} (transaction #{transaction_id})"
        errors << { index: index, transaction_id: transaction_id, error: error_message }
      rescue => e
        failed_count += 1
        transaction_id = transaction_data.try(:[], :transaction_id) || transaction_data.try(:[], "transaction_id") || "unknown"
        error_message = "#{e.class}: #{e.message}"
        Rails.logger.error "EnableBankingAccount::Transactions::Processor - Error processing transaction #{transaction_id}: #{error_message}"
        Rails.logger.error e.backtrace.join("\n")
        errors << { index: index, transaction_id: transaction_id, error: error_message }
      end
    end

    result = {
      success: failed_count == 0,
      total: total_count,
      imported: imported_count,
      skipped: skipped_count,
      failed: failed_count,
      errors: errors
    }

    if failed_count > 0
      Rails.logger.warn "EnableBankingAccount::Transactions::Processor - Completed with #{failed_count} failures out of #{total_count} transactions"
    else
      Rails.logger.info "EnableBankingAccount::Transactions::Processor - Successfully processed #{imported_count} transactions"
    end

    result
  end

  private

    def external_ids
      @external_ids ||= EnableBankingEntry::Processor.external_ids_for(
        enable_banking_account.raw_transactions_payload, account: enable_banking_account.current_account
      )
    end

    # A purchase imported under its value_date can turn out to be from before
    # sync_start_date once its card is recognised. Its row still updates that
    # entry, for example to settle it. Without an entry, it is skipped like any
    # other row from before the start date.
    def updates_imported_purchase?(transaction_data, external_id, pending_external_ids)
      return false unless transaction_data.with_indifferent_access[:_purchase_dated]

      imported_purchase_ids.include?(external_id) ||
        EnableBankingEntry::Processor.settled_pending_external_id(
          transaction_data, pending_external_ids, external_id: external_id
        ).present?
    end

    def imported_purchase_ids
      @imported_purchase_ids ||= begin
        rows = enable_banking_account.raw_transactions_payload
        ids = rows.zip(external_ids).filter_map { |row, id| id if row.with_indifferent_access[:_purchase_dated] }
        account = enable_banking_account.current_account
        account ? account.entries.where(source: "enable_banking", external_id: ids).pluck(:external_id).to_set : Set.new
      end
    end

    # Rows keeping their plain id go first, so a pending entry under a shared
    # transaction_id settles into the row that keeps that id, not a same-amount sibling.
    def rows_in_import_order
      enable_banking_account.raw_transactions_payload.each_with_index.sort_by do |data, index|
        [ external_ids[index] == EnableBankingEntry::Processor.compute_external_id(data) ? 0 : 1, index ]
      end
    end

    # External ids of the account's stored pending entries.
    #
    # @return [Set<String>]
    def open_pending_external_ids
      account = enable_banking_account.current_account
      return Set.new if account.blank?

      Transaction.pending
                 .joins(:entry)
                 .where(entries: { account_id: account.id, source: "enable_banking" })
                 .pluck("entries.external_id")
                 .compact
                 .to_set
    end

    # A booked row that identifies a stored pending entry, by its own external_id
    # or by its entry_reference, settles that entry. Importing those rows first
    # keeps another booked row of the same amount from claiming the entry
    # through ProviderImportAdapter's amount-based pending match, which would
    # move the pending entry's notes and edits onto the wrong operation.
    #
    # An identifierless booked copy of a settling row still goes ahead of it, so
    # the settling row claims that copy's entry as its predecessor instead of
    # the copy importing as a second entry.
    #
    # A settling row whose content key raises is left out of that match:
    # processing it raises again inside its own rescue, which records the
    # failure against that row. Within each group, rows keep
    # rows_in_import_order. Indexes remain those of the stored payload, for
    # error reporting.
    #
    # @return [Array<Array(Hash, Integer)>]
    def rows_in_settlement_order(pending_external_ids)
      rows = rows_in_import_order
      return rows if pending_external_ids.empty?

      settling, others = rows.partition do |transaction_data, index|
        EnableBankingEntry::Processor.settled_pending_external_id(
          transaction_data, pending_external_ids, external_id: external_ids[index]
        ).present?
      end
      return rows if settling.empty?

      settling_content_ids = settling.filter_map do |transaction_data, _index|
        EnableBankingEntry::Processor.content_external_id(transaction_data)
      rescue StandardError
        nil
      end.to_set

      predecessors, others = others.partition do |transaction_data, _index|
        EnableBankingEntry::Processor.identifierless?(transaction_data) &&
          !EnableBankingEntry::Processor.pending_payload?(transaction_data) &&
          settling_content_ids.include?(EnableBankingEntry::Processor.content_external_id(transaction_data))
      end
      predecessors + settling + others
    end
end
