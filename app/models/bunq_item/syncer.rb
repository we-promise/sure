# frozen_string_literal: true

class BunqItem::Syncer
  include SyncStats::Collector

  attr_reader :bunq_item

  def initialize(bunq_item)
    @bunq_item = bunq_item
  end

  def perform_sync(sync)
    Rails.logger.info "BunqItem::Syncer - Starting sync for item #{bunq_item.id}"
    sync_errors = []

    # Phase 1: Import data from provider API
    sync.update!(status_text: I18n.t("bunq_items.sync.status.importing")) if sync.respond_to?(:status_text)
    import_result = bunq_item.import_latest_bunq_data(sync: sync)
    sync_errors.concat(import_errors(import_result))

    # Phase 2: Collect setup statistics
    finalize_setup_counts(sync)

    # Phase 3: Process data for linked accounts
    linked_bunq_accounts = bunq_item.linked_bunq_accounts.includes(account_provider: :account)
    if linked_bunq_accounts.any?
      sync.update!(status_text: I18n.t("bunq_items.sync.status.processing")) if sync.respond_to?(:status_text)
      mark_import_started(sync)
      # An account whose payments partly failed is not a success: the ledger is
      # missing rows, and the sync's health has to say so instead of reporting
      # zero errors.
      process_results = bunq_item.process_accounts
      process_errors = failed_process_errors(process_results)

      sync_errors.concat(process_errors)

      # Both legs of a move between the item's own accounts exist only once every linked
      # account has been processed, which happens in process_accounts — so the linker runs
      # after it, never with the fetch that merely stored the payloads.
      link_self_transfers(sync)

      # Phase 4: Schedule balance calculations
      sync.update!(status_text: I18n.t("bunq_items.sync.status.calculating")) if sync.respond_to?(:status_text)
      schedule_results = bunq_item.schedule_account_syncs(
        parent_sync: sync,
        window_start_date: sync.window_start_date,
        window_end_date: sync.window_end_date
      )
      # A balance job that could not be queued leaves that account's figures stale;
      # the sync must say so rather than report a clean run.
      sync_errors.concat(schedule_errors(schedule_results))

      # Phase 5: Collect statistics
      account_ids = linked_bunq_accounts.filter_map { |pa| pa.current_account&.id }
      collect_transaction_stats(sync, account_ids: account_ids, source: "bunq")
    end

    # Mark sync health
    collect_health_stats(sync, errors: sync_errors.presence)
    # A connection that refused its credentials is only healthy again once a sync
    # that used them has actually succeeded.
    bunq_item.update!(status: :good) if bunq_item.requires_update?
  rescue Provider::Bunq::AuthenticationError => e
    bunq_item.update!(status: :requires_update)
    collect_health_stats(sync, errors: [ { message: e.message, category: "auth_error" } ])
    raise
  rescue Provider::Bunq::IpNotWhitelistedError => e
    # bunq refuses the key from this address (typically a moved server or a rotated key
    # whose installation still belongs to the old one). Retrying cannot help: the user
    # has to allow the IP in the bunq app or reconnect, so fail now and say so.
    bunq_item.update!(status: :requires_update)
    collect_health_stats(sync, errors: [ { message: e.message, category: "ip_not_whitelisted" } ])
    raise
  rescue => e
    collect_health_stats(sync, errors: [ { message: e.message, category: "sync_error" } ])
    raise
  end

  # Public: called by Sync after finalization
  def perform_post_sync
    # Override for post-sync cleanup if needed
  end

  private

    # The accounts whose processing reported a failure, in the shape
    # `collect_health_stats` records.
    def failed_process_errors(results)
      Array(results)
        .reject { |result| result.is_a?(Hash) ? result.fetch(:success, true) : true }
        .map do |result|
          {
            message: I18n.t("bunq_items.syncer.account_processing_failed",
                            name: result[:name] || result[:bunq_account_id]),
            category: "account_processing_error"
          }
        end
    end

    # Whatever the provider calls left behind: a payment fetch that failed, an account
    # whose bookings could not be imported.
    def import_errors(result)
      return [] unless result.is_a?(Hash)

      Array(result[:errors]).map do |entry|
        { message: entry[:message] || entry["message"], category: "import_error" }
      end
    end

    def schedule_errors(results)
      Array(results)
        .select { |result| result.is_a?(Hash) && result[:success] == false }
        .map do |result|
          {
            message: I18n.t("bunq_items.syncer.account_sync_failed"),
            category: "account_sync_error"
          }
        end
    end

    def mark_import_started(sync)
      # Mark that we're now processing imported data
      sync.update!(status_text: I18n.t("bunq_items.sync.status.importing_data")) if sync.respond_to?(:status_text)
    end

    # A move between two of the connection's own accounts arrives as one payment per
    # account, and the counterparty IBAN is what proves the two legs belong together. The
    # peer account may only be imported later, so this runs on every sync and links
    # whatever has become linkable; a pair a person rejected stays unlinked.
    def link_self_transfers(sync)
      link_stats = {}
      BunqItem::SelfTransferLinker.new(bunq_item, stats: link_stats).link!
      return if link_stats.empty? || !sync.respond_to?(:sync_stats)

      sync.update!(sync_stats: (sync.sync_stats || {}).merge(link_stats))
    end

    def finalize_setup_counts(sync)
      sync.update!(status_text: I18n.t("bunq_items.sync.status.checking_setup")) if sync.respond_to?(:status_text)

      unlinked_count = bunq_item.unlinked_accounts_count

      if unlinked_count > 0
        bunq_item.update!(pending_account_setup: true)
        sync.update!(status_text: I18n.t("bunq_items.sync.status.needs_setup", count: unlinked_count)) if sync.respond_to?(:status_text)
      else
        bunq_item.update!(pending_account_setup: false)
      end

      # Collect setup stats
      collect_setup_stats(sync, provider_accounts: bunq_item.bunq_accounts)
    end
end
