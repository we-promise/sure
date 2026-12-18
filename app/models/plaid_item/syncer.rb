class PlaidItem::Syncer
  include SyncStats::Collector

  attr_reader :plaid_item

  def initialize(plaid_item)
    @plaid_item = plaid_item
  end

  def perform_sync(sync)
    # The one "today" for this sync, handed to every account's processing. It
    # is the family's date, not the job's: a sync at 06:00 in Sydney is still
    # the previous day in UTC.
    as_of = plaid_item.family.local_date

    # Phase 1: Import data from Plaid API
    sync.update!(status_text: "Importing accounts from Plaid...") if sync.respond_to?(:status_text)
    batch = plaid_item.import_latest_plaid_data

    # Phase 2: Process the raw Plaid data and create/update internal domain objects
    # This must happen before the linked/unlinked check because process_accounts
    # is what creates Account and AccountProvider records for new PlaidAccounts.
    sync.update!(status_text: "Processing accounts...") if sync.respond_to?(:status_text)
    mark_import_started(sync)
    outcomes = plaid_item.process_accounts(as_of: as_of, unreadable_ids: batch&.unreadable_ids)
    acknowledge_transactions(batch, outcomes) if batch&.cursor.present?
    results = outcomes.values

    # Phase 3: Collect setup statistics (now that accounts have been processed)
    sync.update!(status_text: "Checking account configuration...") if sync.respond_to?(:status_text)
    plaid_item.plaid_accounts.reload
    collect_setup_stats(sync, provider_accounts: plaid_item.plaid_accounts)

    # Check for unlinked accounts and update pending_account_setup flag
    unlinked_count = plaid_item.plaid_accounts.count { |pa| pa.current_account.nil? }
    if unlinked_count > 0
      plaid_item.update!(pending_account_setup: true) if plaid_item.respond_to?(:pending_account_setup=)
      sync.update!(status_text: "#{unlinked_count} accounts need setup...") if sync.respond_to?(:status_text)
    else
      plaid_item.update!(pending_account_setup: false) if plaid_item.respond_to?(:pending_account_setup=)
    end

    # Phase 4: Schedule balance calculations for linked accounts
    linked_accounts = plaid_item.plaid_accounts.select { |pa| pa.current_account.present? }
    if linked_accounts.any?
      sync.update!(status_text: "Calculating balances...") if sync.respond_to?(:status_text)
      plaid_item.schedule_account_syncs(
        parent_sync: sync,
        window_start_date: sync.window_start_date,
        window_end_date: sync.window_end_date
      )

      # Phase 5: Collect transaction and holdings statistics
      account_ids = linked_accounts.filter_map { |pa| pa.current_account&.id }
      collect_transaction_stats(sync, account_ids: account_ids, source: "plaid")
      collect_holdings_stats(sync, holdings_count: count_holdings(linked_accounts), label: "processed")
    end

    errors = []
    if results.any? { |result| !result.transactions_applied } || PlaidTransactionRetry.exists?(plaid_account_id: outcomes.keys.map(&:id))
      errors << { category: "transactions", message: "Plaid transaction changes are pending retry" }
    end
    collect_health_stats(sync, errors: errors)
  rescue => e
    collect_health_stats(sync, errors: [ { message: e.message, category: "sync_error" } ])
    raise
  end

  def perform_post_sync
    # no-op
  end

  private

    def acknowledge_transactions(batch, outcomes)
      # Omitted accounts still retry cached work, but it isn't part of the
      # new cursor. Retain failed work before advancing the other accounts.
      failed = outcomes.reject { |feed, result| result.transactions_applied || batch.unreadable_ids.include?(feed.plaid_id) }
      current, omitted = failed.partition { |account, _| batch.returned_ids.include?(account.plaid_id) }

      mismatch = nil
      PlaidItem.transaction do
        mismatch = ledger_mismatch(outcomes)
        next if mismatch

        advance = current.empty? && batch.routable
        omitted.each do |account, result|
          PlaidTransactionRetry.retain!(account, result.ledger_id, clear_cache: advance)
        end
        cursor = advance ? batch.cursor : plaid_item.next_cursor
        # Older workers process cached rows even for omitted feeds and ignore
        # replay receipts. Retire the batch atomically with acknowledgement.
        if advance
          outcomes.each do |feed, result|
            feed.update!(raw_transactions_payload: {}) if result.transactions_applied && feed.raw_transactions_payload.present?
          end
        end
        pending = PlaidTransactionRetry.exists?(plaid_account_id: outcomes.keys.map(&:id))
        # A failed gap read leaves the older checkpoint in place. Fresh
        # changes may advance independently, but replay must still wait.
        checkpoint = plaid_item.retry_cursor
        checkpoint = cursor if checkpoint.blank? || checkpoint == plaid_item.next_cursor
        plaid_item.update!(next_cursor: cursor, retry_cursor: pending ? checkpoint : nil)
      end

      return unless mismatch

      # Record the refusal outside the acknowledgement transaction.
      message = "Plaid ledger changed during import"
      DebugLogEntry.capture(
        category: "provider_sync", level: "error", source: self.class.name, provider_key: "plaid",
        message: message, family: plaid_item.family, account_provider_id: mismatch[:account_provider_id],
        metadata: mismatch
      )
      raise PlaidAccount::Processor::LinkChanged, message
    end

    # An earlier account can be relinked while later accounts are processed.
    # Recheck the destinations under lock before acknowledging the Item.
    def ledger_mismatch(outcomes)
      outcomes.each do |account, result|
        next unless result.ledger_id

        link = AccountProvider.lock.find_by(provider: account)
        destination = link ? link.account_id : Account.lock.find_by(plaid_account_id: account.id)&.id
        next if destination == result.ledger_id

        return { plaid_item_id: plaid_item.id, plaid_account_id: account.id, account_provider_id: link&.id,
                 expected_account_id: result.ledger_id, actual_account_id: destination }
      end
      nil
    end

    def count_holdings(plaid_accounts)
      plaid_accounts.sum do |pa|
        pa.raw_holdings_payload&.dig("holdings")&.size || 0
      end
    end
end
