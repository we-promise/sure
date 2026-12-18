class EnableBankingItem::Syncer
  include SyncStats::Collector

  attr_reader :enable_banking_item

  def initialize(enable_banking_item)
    @enable_banking_item = enable_banking_item
  end

  def perform_sync(sync)
    # Local only and needs no session, so it also runs when the session has
    # expired or the bank rejects it. Runs before the import's early fetch, so
    # a payload fetched in this sync is never deleted.
    EnableBankingItem::Importer.new(enable_banking_item, enable_banking_provider: nil).purge_stale_unlinked_transactions

    # An expired/missing session is an expected state that needs user action, not a
    # hard failure. Mark the connection requires_update and finish the sync
    # gracefully so the UI surfaces the "Reconnect" CTA instead of a red sync error.
    unless enable_banking_item.session_valid?
      sync.update!(status_text: "Session expired - re-authorization required") if sync.respond_to?(:status_text)
      enable_banking_item.update!(status: :requires_update)
      collect_health_stats(sync, errors: nil)
      return
    end

    # Phase 1: Import data from Enable Banking API
    sync.update!(status_text: "Importing accounts from Enable Banking...") if sync.respond_to?(:status_text)
    import_result = enable_banking_item.import_latest_enable_banking_data
    # Before the failure check: a cut-short fetch is not retried, so it is
    # reported even when another account fails in the same sync.
    collect_import_warnings(sync, import_result)

    unless import_result[:success]
      # A session-level auth failure detected mid-import flips the item to
      # requires_update — surface that as a graceful reconnect state, not a red
      # error. Transient/per-account failures leave status good and fall through
      # to a normal sync error that retries next time.
      if enable_banking_item.requires_update?
        sync.update!(status_text: "Re-authorization required") if sync.respond_to?(:status_text)
        collect_health_stats(sync, errors: nil)
        return
      end

      error_msg = import_result[:error]
      if error_msg.blank? && (import_result[:accounts_failed].to_i > 0 || import_result[:transactions_failed].to_i > 0)
        parts = []
        parts << "#{import_result[:accounts_failed]} #{'account'.pluralize(import_result[:accounts_failed])} failed" if import_result[:accounts_failed].to_i > 0
        parts << "#{import_result[:transactions_failed]} #{'transaction'.pluralize(import_result[:transactions_failed])} failed" if import_result[:transactions_failed].to_i > 0
        error_msg = parts.join(", ")
      end
      raise StandardError.new(error_msg.presence || "Import failed")
    end

    # Phase 2: Check account setup status and collect sync statistics
    sync.update!(status_text: "Checking account configuration...") if sync.respond_to?(:status_text)
    collect_setup_stats(sync, provider_accounts: enable_banking_item.enable_banking_accounts.includes(:account_provider, :account))

    unlinked_accounts = enable_banking_item.enable_banking_accounts.needs_setup

    if unlinked_accounts.any?
      enable_banking_item.update!(pending_account_setup: true)
      sync.update!(status_text: "#{unlinked_accounts.count} accounts need setup...") if sync.respond_to?(:status_text)
    else
      enable_banking_item.update!(pending_account_setup: false)
    end

    # Phase 3: Process transactions for linked and visible accounts only
    eligible = enable_banking_item.enable_banking_accounts
    eligible = eligible.where(id: import_result[:bound_account_ids]) if import_result[:bound_account_ids]
    linked_account_ids = eligible
      .joins(:account_provider)
      .joins(:account)
      .merge(Account.visible)
      .pluck("accounts.id")

    if linked_account_ids.any?
      sync.update!(status_text: "Processing transactions...") if sync.respond_to?(:status_text)
      enable_banking_item.process_accounts(account_ids: linked_account_ids)

      # Collect transaction statistics
      collect_transaction_stats(sync, account_ids: linked_account_ids, source: "enable_banking")

      # Phase 4: Schedule balance calculations for linked accounts
      sync.update!(status_text: "Calculating balances...") if sync.respond_to?(:status_text)
      enable_banking_item.schedule_account_syncs(
        account_ids: linked_account_ids,
        parent_sync: sync,
        window_start_date: sync.window_start_date,
        window_end_date: sync.window_end_date
      )
    end

    collect_health_stats(sync, errors: nil)
  rescue => e
    collect_health_stats(sync, errors: [ { message: e.message, category: "sync_error" } ])
    raise
  end

  # An authorization that completes while a sync runs reuses that sync
  # through sync_later. While a full-history request newer than the latest
  # sync is open, run one more sync while the bank still serves full history.
  # That covers a request that arrived after the sync's last read of it, and
  # one the sync read but whose early fetch failed (one retry). Read from the
  # database, since the callback writes it from another process.
  #
  # Post-sync runs inside the sync's finalization transaction, which holds the
  # sync row lock. The check runs once that transaction has committed: then
  # sync_later doesn't take the item row lock while the sync row is locked (a
  # deadlock with a sync that holds the item lock and waits for the sync row),
  # and a callback whose sync_later still reused this sync has committed its
  # request before the read. A later callback finds no running sync and
  # starts its own.
  #
  # The block runs outside Sync#perform_post_sync's rescue, so it handles its
  # own errors: one that escaped would skip finalizing the parent sync.
  def perform_post_sync
    ActiveRecord.after_all_transactions_commit do
      queue_sync_for_late_full_history_request
    rescue => e
      Rails.logger.error("Error queueing the follow-up sync for EnableBankingItem (#{enable_banking_item.id}): #{e.message}")
      Sentry.capture_exception(e)
    end
  end

  private

    def queue_sync_for_late_full_history_request
      requested_at = EnableBankingItem.where(id: enable_banking_item.id).pick(:full_history_fetch_requested_at)
      return unless requested_at && requested_at > EnableBankingItem::Importer::FULL_HISTORY_REQUEST_WINDOW.ago

      latest_sync = enable_banking_item.syncs.ordered.first
      enable_banking_item.sync_later if latest_sync.nil? || requested_at > latest_sync.created_at
    end

    # Report skipped accounts alongside incomplete histories.
    def collect_import_warnings(sync, result)
      counts = {
        enable_banking_history_truncated: result[:transactions_truncated].to_i,
        enable_banking_setup_skipped: result[:setup_skipped].to_i,
        enable_banking_unmatched: result[:accounts_unmatched].to_i
      }
      return if counts.values.sum.zero?

      details = counts.filter_map do |key, count|
        next unless count.positive?

        { message: I18n.t("provider_warnings.#{key}", count: count), severity: "warning" }
      end
      collect_data_quality_stats(sync, warnings: counts.values.sum, details: details)
    end
end
