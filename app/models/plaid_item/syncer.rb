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
    holdings_found = plaid_item.import_latest_plaid_data

    # Phase 2: Process the raw Plaid data and create/update internal domain objects
    # This must happen before the linked/unlinked check because process_accounts
    # is what creates Account and AccountProvider records for new PlaidAccounts.
    sync.update!(status_text: "Processing accounts...") if sync.respond_to?(:status_text)
    mark_import_started(sync)
    results = []
    plaid_item.process_accounts(as_of: as_of, schedule_syncs: false) { |result| results << result }

    # Schedule committed ledgers before setup statistics can fail.
    processed = results.filter_map(&:ledger)
    if processed.any? || plaid_item.accounts.any?
      plaid_item.schedule_account_syncs(
        processed: processed,
        parent_sync: sync,
        window_start_date: sync.window_start_date,
        window_end_date: sync.window_end_date
      )
    end

    # Collect setup statistics now that accounts have been processed.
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

    # Collect transaction and holdings statistics.
    linked_accounts = plaid_item.plaid_accounts.select { |pa| pa.current_account.present? }
    if linked_accounts.any? || processed.any?
      account_ids = linked_accounts.filter_map { |pa| pa.current_account&.id }
      collect_transaction_stats(sync, account_ids: account_ids, source: "plaid")
    end

    report_results(sync, holdings_found, results)
  rescue => e
    report_results(sync, holdings_found, results || [], failure: e)
    raise
  end

  def perform_post_sync
    # no-op
  end

  private
    def report_results(sync, holdings_found, results, failure: nil)
      collect_holdings_stats(sync, holdings_count: holdings_found) unless holdings_found.nil?
      collect_holdings_stats(sync, holdings_count: results.sum(&:holdings_processed), label: "processed")
      errors = results.flat_map do |result|
        messages = []
        messages << { category: "holdings", message: "Plaid split holdings snapshot was not published" } if result.snapshot_rejected
        messages << { category: "transactions", message: "Plaid Transactions feed was not fully applied" } unless result.transactions_applied
        messages << { category: "investments", message: "Plaid Investments feed was not fully applied" } unless result.investments_applied
        messages
      end
      errors << { message: failure.message, category: "sync_error" } if failure
      collect_health_stats(sync, errors: errors)
    end
end
