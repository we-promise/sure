# frozen_string_literal: true

class BunqItem::Importer
  include SyncStats::Collector
  include BunqAccount::DataHelpers

  attr_reader :bunq_item, :bunq_provider, :sync

  def initialize(bunq_item, bunq_provider:, sync: nil)
    @bunq_item = bunq_item
    @bunq_provider = bunq_provider
    @sync = sync
  end

  class CredentialsError < StandardError; end

  def import
    Rails.logger.info "BunqItem::Importer - Starting import for item #{bunq_item.id}"

    credentials = bunq_item.bunq_credentials
    unless credentials
      raise CredentialsError, "No Bunq credentials configured for item #{bunq_item.id}"
    end

    # Step 1: Fetch and store all accounts
    import_accounts

    # Step 2: For LINKED accounts only, fetch data
    # Unlinked accounts just need basic info (name, balance) for the setup modal
    linked_accounts = BunqAccount
      .where(bunq_item_id: bunq_item.id)
      .joins(:account_provider)

    Rails.logger.info "BunqItem::Importer - Found #{linked_accounts.count} linked accounts to process"

    linked_accounts.each do |bunq_account|
      Rails.logger.info "BunqItem::Importer - Processing linked account #{bunq_account.id}"
      import_account_data(bunq_account)
    end

    # Update raw payload on the item
    bunq_item.upsert_bunq_snapshot!(stats)

    # A fetch that failed leaves a hole the next sync would step over: the watermark
    # moves to now, and the next window starts a week before it. Asking for a full
    # resync re-reads the whole chosen range instead. Truncation is deliberately not
    # in here: the same range fails the same way, so a resync would loop forever.
    request_full_resync! if fetch_failures.any?

    import_result
  rescue Provider::Bunq::AuthenticationError, Provider::Bunq::IpNotWhitelistedError
    # Both need the user: a bad key, or a key that is not permitted from this address.
    # The sync job surfaces the message; nothing is retried here.
    bunq_item.update!(status: :requires_update)
    raise
  end

  private

    def stats
      @stats ||= {}
    end

    # The date a payment books on, in the family's timezone: the same date the
    # processor imports it under. Reading it as a UTC date drops a payment created
    # late in the day at a start-date boundary, because the processor books it on
    # the next local day.
    def payment_date_of(payment)
      data = sdk_object_to_hash(payment)
      parse_date(data[:created] || data["created"], family: bunq_item.family)
    end

    def persist_stats!
      return unless sync&.respond_to?(:sync_stats)
      merged = (sync.sync_stats || {}).merge(stats)
      sync.update_columns(sync_stats: merged)
    end

    def import_accounts
      Rails.logger.info "BunqItem::Importer - Fetching accounts"

      accounts_data = bunq_provider.list_monetary_accounts

      stats["api_requests"] = stats.fetch("api_requests", 0) + 1
      stats["total_accounts"] = accounts_data.size

      # Every account bunq reported, known before any of them is imported: an
      # account that fails to import still exists upstream, and pruning it would
      # detach the Sure account it is linked to for a failure that says nothing
      # about the account being gone.
      upstream_account_ids = accounts_data.filter_map do |account_data|
        account_data.with_indifferent_access[:id].to_s.presence
      end

      accounts_data.each do |account_data|
        begin
          import_account(account_data)
        rescue => e
          Rails.logger.error "BunqItem::Importer - Failed to import account: #{e.message}"
          stats["accounts_skipped"] = stats.fetch("accounts_skipped", 0) + 1
          register_error(e, account_data: account_data)
        end
      end

      persist_stats!

      # Clean up accounts that no longer exist upstream
      prune_removed_accounts(upstream_account_ids)
    end

    def import_account(account_data)
      data = account_data.with_indifferent_access
      bunq_account_id = data[:id].to_s
      return nil if bunq_account_id.blank?

      bunq_account = bunq_item.bunq_accounts.find_or_initialize_by(
        bunq_account_id: bunq_account_id
      )
      bunq_account.upsert_from_bunq!(account_data)

      stats["accounts_imported"] = stats.fetch("accounts_imported", 0) + 1
      bunq_account
    end

    def import_account_data(bunq_account)
      # Import transactions
      import_transactions(bunq_account)
    end

    def import_transactions(bunq_account)
      Rails.logger.info "BunqItem::Importer - Fetching transactions for account #{bunq_account.id}"

      begin
        # bunq has no date filter on the payment listing, so the window is what
        # stops the paging: pages are newest-first and stop at the first one that
        # holds nothing newer than the start date.
        start_date = calculate_transaction_start_date(bunq_account)

        transactions_data = bunq_provider.list_payments(
          bunq_account.bunq_account_id,
          since: start_date
        )

        stats["api_requests"] = stats.fetch("api_requests", 0) + 1

        # bunq pages newest-first and the paging stops at the first page with nothing
        # newer than `since`, so a page can still carry payments older than the window.
        transactions_data = transactions_data.select do |payment|
          payment_date_of(payment).nil? || payment_date_of(payment) >= start_date
        end

        if transactions_data.any?
          # The payload is the current snapshot of the sync window, not an
          # append-only log: the processor deduplicates on bunq's payment id, and
          # keeping only the window stops an encrypted jsonb column growing forever.
          transactions_hashes = transactions_data.map { |t| sdk_object_to_hash(t) }
          bunq_account.upsert_bunq_transactions_snapshot!(transactions_hashes)
          stats["transactions_found"] = stats.fetch("transactions_found", 0) + transactions_data.size
        end
      rescue Provider::Bunq::AuthenticationError, Provider::Bunq::IpNotWhitelistedError
        # Both need the person, not a retry: #import's handler marks the connection
        # for an update. Swallowing them here reported a healthy connection whose
        # payments never arrive.
        raise
      rescue Provider::Bunq::HistoryTruncatedError => e
        # Not a hole a resync can step over: the range holds more payments than one
        # import can page through, and a full resync re-reads that same range and
        # fails identically. The sync reports it so the person can choose a shorter
        # range instead of the importer re-queueing full syncs forever.
        Rails.logger.warn "BunqItem::Importer - Payment history too large: #{e.message}"
        truncated_account_ids << bunq_account.id
        register_error(e, context: "transactions_truncated", account_id: bunq_account.id)
      rescue => e
        Rails.logger.warn "BunqItem::Importer - Failed to fetch transactions: #{e.message}"
        fetch_failures << { account_id: bunq_account.id, message: e.message }
        register_error(e, context: "transactions", account_id: bunq_account.id)
      end
    end

    # Where this sync starts reading. The date a person chose in the setup form is
    # where the history begins, not a window that is re-read on every sync: once that
    # range has been imported, later syncs only walk back a week, floored at the
    # chosen date.
    def calculate_transaction_start_date(bunq_account)
      # A stored snapshot means this account has been imported at least once. Its size
      # is not the test: an incremental window replaces the snapshot with fewer rows,
      # and reading the size would send the next sync back over the whole history.
      imported_before = bunq_account.raw_transactions_payload.present?
      incremental_from = (bunq_item.last_synced_at - 7.days).to_date if imported_before && bunq_item.last_synced_at.present?

      user_start = bunq_account.sync_start_date.presence || bunq_item.sync_start_date.presence
      if user_start.present?
        start = user_start.to_date
        return incremental_from ? [ start, incremental_from ].max : start
      end

      incremental_from || 90.days.ago.to_date
    end

    def prune_removed_accounts(upstream_account_ids)
      return if upstream_account_ids.empty?

      # Find accounts that exist locally but not upstream
      removed = bunq_item.bunq_accounts
        .where.not(bunq_account_id: upstream_account_ids)

      if removed.any?
        Rails.logger.info "BunqItem::Importer - Pruning #{removed.count} removed accounts"
        removed.destroy_all
      end
    end

    # What the sync reports about this import: the failures a provider call left,
    # so the sync's health can carry them instead of swallowing them.
    def import_result
      {
        success: fetch_failures.empty? && truncated_account_ids.empty? && stats.fetch("accounts_skipped", 0).zero?,
        errors: Array(stats["errors"]).map { |entry| { message: entry[:message], category: "import_error" } },
        fetch_failures: fetch_failures
      }
    end

    def fetch_failures
      @fetch_failures ||= []
    end

    # Accounts whose window is too large to read, reported as failures but kept out
    # of fetch_failures: re-reading them repeats the same truncated request.
    def truncated_account_ids
      @truncated_account_ids ||= []
    end

    def request_full_resync!
      running = sync
      return if running.nil? || !running.respond_to?(:full_resync_requested)

      running.update!(full_resync_requested: true)
    rescue ActiveRecord::ActiveRecordError => e
      Rails.logger.warn "BunqItem::Importer - Could not request a full resync: #{e.message}"
    end

    def register_error(error, **context)
      stats["errors"] ||= []
      stats["errors"] << {
        message: error.message,
        context: context.to_s,
        timestamp: Time.current.iso8601
      }
    end
end
