# frozen_string_literal: true

class WiseItem::Syncer
  include SyncStats::Collector

  SafeSyncError = Class.new(StandardError)

  attr_reader :wise_item

  def initialize(wise_item)
    @wise_item = wise_item
  end

  def perform_sync(sync)
    sync_errors = []

    # Phase 1: Import balances and transactions from Wise API
    update_status(sync, :importing_accounts)
    import_result = wise_item.import_latest_wise_data(sync_start_date: sync.window_start_date)
    sync_errors.concat(import_result_errors(import_result))

    # Phase 2: Collect setup statistics
    update_status(sync, :checking_account_configuration)

    linked_count = wise_item.linked_accounts_count
    unlinked_count = wise_item.unlinked_accounts_count
    total_count = linked_count + unlinked_count

    collect_wise_setup_stats(sync, total_count: total_count, linked_count: linked_count, unlinked_count: unlinked_count)

    if unlinked_count.positive?
      wise_item.update!(pending_account_setup: true)
      update_status(sync, :accounts_need_setup, count: unlinked_count)
    else
      wise_item.update!(pending_account_setup: false)
    end

    # Phase 3: Process transactions for linked accounts
    if linked_count.positive?
      update_status(sync, :processing_transactions)
      mark_import_started(sync)
      process_results = wise_item.process_accounts(import_complete: import_complete?(import_result))
      sync_errors.concat(result_failure_errors(process_results, category: :account_processing_error, message_key: :account_processing_failed))
      capture_transaction_processing_summary(process_results)
      collect_wise_prune_stats(sync, process_results)

      wise_item.link_jar_transfers!
      categorize_card_refunds(process_results)

      # Phase 4: Schedule balance calculations
      update_status(sync, :calculating_balances)
      schedule_results = wise_item.schedule_account_syncs(
        parent_sync: sync,
        window_start_date: sync.window_start_date,
        window_end_date: sync.window_end_date
      )
      sync_errors.concat(result_failure_errors(schedule_results, category: :account_sync_error, message_key: :account_sync_failed))

      # Phase 5: Collect transaction statistics
      account_ids = wise_item.wise_accounts
                             .joins(:account_provider)
                             .includes(account_provider: :account)
                             .filter_map { |wa| wa.current_account&.id }
      collect_transaction_stats(sync, account_ids: account_ids, source: "wise")
    end

    collect_health_stats(sync, errors: sync_errors.presence)
  rescue => e
    safe_message = user_safe_error_message(e)
    Rails.logger.error "WiseItem::Syncer - sync failed for item #{wise_item.id}: #{e.class} - #{e.message}"
    Rails.logger.error Array(e.backtrace).first(10).join("\n")
    Sentry.capture_exception(e) { |s| s.set_tags(wise_item_id: wise_item.id) }
    collect_health_stats(sync, errors: [ { message: safe_message, category: "sync_error" } ])
    # cause: nil keeps the raw error, already reported above, off Sync's own report.
    raise SafeSyncError.new(safe_message), cause: nil
  end

  def perform_post_sync
    # no-op
  end

  private

    # Only on the balances that booked every row (WiseItem.fully_booked?);
    # the others wait for the next sync. Balance calculations run either way.
    def categorize_card_refunds(process_results)
      booked_ids = Array(process_results).select { |r| r[:success] && WiseItem.fully_booked?(r[:result]) }.map { |r| r[:wise_account_id] }
      accounts = wise_item.wise_accounts.where(id: booked_ids).filter_map(&:current_account)
      wise_item.categorize_card_refunds!(accounts: accounts) if accounts.any?
    end

    def update_status(sync, key, **options)
      return unless sync.respond_to?(:status_text)

      sync.update!(status_text: I18n.t("wise_items.syncer.#{key}", **options))
    end

    def collect_wise_setup_stats(sync, total_count:, linked_count:, unlinked_count:)
      return unless sync.respond_to?(:sync_stats)

      merge_sync_stats(sync, {
        "total_accounts" => total_count,
        "linked_accounts" => linked_count,
        "unlinked_accounts" => unlinked_count
      })
    end

    def import_result_errors(result)
      return [] if result.is_a?(Hash) && result[:success]

      return [ sync_error(:import_error, :import_failed) ] unless result.is_a?(Hash)

      errors = []
      errors << sync_error(:account_import_error, :accounts_failed, count: result[:accounts_failed]) if result[:accounts_failed].to_i.positive?
      errors << sync_error(:transaction_import_error, :transactions_failed, count: result[:transactions_failed]) if result[:transactions_failed].to_i.positive?
      errors << sync_error(:fetch_error, :fetch_failed, count: result[:fetch_failures]) if result[:fetch_failures].to_i.positive?
      errors << sync_error(:import_error, :import_failed) if errors.empty?
      errors
    end

    # Only an import that fetched every source may drive steps that delete
    # or rewrite entries.
    def import_complete?(result)
      result.is_a?(Hash) && result[:complete] == true
    end

    def result_failure_errors(results, category:, message_key:)
      failed = Array(results).count { |r| r.is_a?(Hash) && r[:success] == false }
      return [] unless failed.positive?

      [ sync_error(category, message_key, count: failed) ]
    end

    # Stale Wise entries the processing deleted (see
    # WiseAccount::Transactions::Processor), summed over the accounts.
    def collect_wise_prune_stats(sync, results)
      return unless sync.respond_to?(:sync_stats)

      merge_sync_stats(sync, { "wise_pruned_entries" => pruned_entry_count(results) })
    end

    def pruned_entry_count(results)
      Array(results).sum { |result| result.is_a?(Hash) && result[:result].is_a?(Hash) ? result[:result][:pruned].to_i : 0 }
    end

    def capture_transaction_processing_summary(results)
      account_results = Array(results)
      transaction_results = account_results.filter_map { |result| result[:result] if result.is_a?(Hash) }
      failed_accounts = account_results.count { |result| result.is_a?(Hash) && result[:success] == false }
      imported = transaction_results.sum { |result| result[:imported].to_i }
      skipped = transaction_results.sum { |result| result[:skipped].to_i }
      failed = transaction_results.sum { |result| result[:failed].to_i } + failed_accounts
      level = failed.positive? ? "warn" : "info"
      message = "WiseItem::Syncer - Transaction processing completed: #{imported} imported, #{skipped} skipped, #{failed} failed"

      Rails.logger.public_send(level, message)
      DebugLogEntry.capture(
        category: failed.positive? ? "provider_sync_error" : "provider_sync",
        level: level,
        message: message,
        source: self.class.name,
        provider_key: "wise",
        family: wise_item.family,
        metadata: {
          wise_item_id: wise_item.id,
          processed_account_count: account_results.size,
          imported_transaction_count: imported,
          skipped_transaction_count: skipped,
          failed_transaction_count: failed,
          pruned_entry_count: pruned_entry_count(account_results)
        }
      )
    rescue => e
      Rails.logger.warn "WiseItem::Syncer - Failed to capture transaction processing summary: #{e.message}"
    end

    def sync_error(category, message_key, **options)
      {
        message: I18n.t("wise_items.syncer.#{message_key}", **options),
        category: category.to_s
      }
    end

    def user_safe_error_message(error)
      if error.is_a?(Provider::Wise::WiseError) && error.error_type.in?([ :unauthorized, :access_forbidden ])
        I18n.t("wise_items.syncer.credentials_invalid")
      else
        I18n.t("wise_items.syncer.failed")
      end
    end
end
