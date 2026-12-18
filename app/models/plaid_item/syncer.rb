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
    returned_ids = plaid_item.import_latest_plaid_data

    # Phase 2: Process the raw Plaid data and create/update internal domain objects
    # This must happen before the linked/unlinked check because process_accounts
    # is what creates Account and AccountProvider records for new PlaidAccounts.
    sync.update!(status_text: "Processing accounts...") if sync.respond_to?(:status_text)
    mark_import_started(sync)
    results = plaid_item.process_accounts(as_of: as_of, schedule_syncs: false)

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
    processed = results.filter_map(&:ledger)
    if linked_accounts.any? || processed.any?
      sync.update!(status_text: "Calculating balances...") if sync.respond_to?(:status_text)
      plaid_item.schedule_account_syncs(
        processed: processed,
        parent_sync: sync,
        window_start_date: sync.window_start_date,
        window_end_date: sync.window_end_date
      )

      # Phase 5: Collect transaction and holdings statistics
      account_ids = linked_accounts.filter_map { |pa| pa.current_account&.id }
      collect_transaction_stats(sync, account_ids: account_ids, source: "plaid")
    end

    fetched = plaid_item.plaid_accounts.select { |account| returned_ids.nil? || returned_ids.include?(account.plaid_id) }
    collect_holdings_stats(sync, holdings_count: count_holdings(fetched))
    collect_holdings_stats(sync, holdings_count: results.sum(&:holdings_processed), label: "processed")
    errors = results.flat_map do |result|
      messages = []
      messages << { category: "holdings", message: "Plaid split holdings snapshot was not published" } if result.snapshot_rejected
      messages << { category: "transactions", message: "Plaid Transactions feed was not fully applied" } unless result.transactions_applied
      messages << { category: "investments", message: "Plaid Investments feed was not fully applied" } unless result.investments_applied
      messages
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

    def count_holdings(plaid_accounts)
      plaid_accounts.sum do |pa|
        pa.raw_holdings_payload&.dig("holdings")&.size || 0
      end
    end
end
