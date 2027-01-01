# Syncs one provider item: import, count linked and unlinked provider accounts,
# process the linked ones and schedule their balance syncs. Status text and
# errors come from `<key>_items.syncer.*`; a subclass names its credential
# errors in #credentials_error? and may override the hooks #import_arguments,
# #process_arguments, #import_result_errors, #collect_import_stats and
# #awaiting_setup_accounts.
class ProviderItem::Syncer
  include SyncStats::Collector

  # Raised once the syncer has sent the raw error to Sentry itself, so Sync does
  # not report it again.
  class SafeSyncError < StandardError
    def reported?
      true
    end
  end

  # An import result that prevents the sync from continuing.
  class ImportFailedError < StandardError; end

  # An account that failed processing, for a provider whose balances need
  # complete transactions.
  class ProcessingFailedError < StandardError; end

  attr_reader :provider_item

  def initialize(provider_item)
    @provider_item = provider_item
  end

  def perform_sync(sync)
    sync_errors = []
    # One reading of the clock for the whole sync, given to both the import
    # and the processing hooks.
    synced_at = Time.current

    # Phase 1: Import data from the provider API
    update_status(sync, :importing_accounts)
    import_result = provider_item.public_send(:"import_latest_#{provider_key}_data", **import_arguments(sync, synced_at: synced_at))
    collect_import_stats(sync, import_result)
    sync_errors.concat(import_result_errors(import_result))
    raise ImportFailedError, (sync_errors.first || sync_error(:import_error, :import_failed))[:message] if import_failed?(import_result)

    # Phase 2: Collect setup statistics
    update_status(sync, :checking_account_configuration)

    total_count, linked_count = provider_item.provider_accounts.left_joins(:account_provider)
                                             .pick(Arel.sql("COUNT(*)"), Arel.sql("COUNT(account_providers.id)"))
    unlinked_count = awaiting_setup_accounts&.count || total_count - linked_count
    collect_provider_setup_stats(
      sync,
      total_count: total_count,
      linked_count: linked_count,
      unlinked_count: unlinked_count
    )

    # Set pending_account_setup if there are unlinked accounts
    if unlinked_count.positive?
      provider_item.update!(pending_account_setup: true)
      update_status(sync, :accounts_need_setup, count: unlinked_count)
    else
      provider_item.update!(pending_account_setup: false)
    end

    # Phase 3: Process transactions for linked accounts only
    if linked_count.positive?
      linked_accounts = provider_item.provider_accounts.joins(:account_provider)
      update_status(sync, :processing_transactions)
      mark_import_started(sync)
      Rails.logger.info "#{self.class.name} - Processing #{linked_count} linked accounts"
      process_results = provider_item.process_accounts(**process_arguments(synced_at: synced_at))
      processing_errors = result_failure_errors(process_results, category: :account_processing_error, message_key: :account_processing_failed)
      sync_errors.concat(processing_errors)
      raise ProcessingFailedError, processing_errors.first[:message] if requires_complete_transactions? && processing_errors.any?
      Rails.logger.info "#{self.class.name} - Finished processing accounts"
      collect_processing_warnings(sync, linked_accounts)

      # Phase 4: Schedule balance calculations for linked accounts
      update_status(sync, :calculating_balances)
      schedule_results = provider_item.schedule_account_syncs(
        parent_sync: sync,
        window_start_date: sync.window_start_date,
        window_end_date: sync.window_end_date
      )
      sync_errors.concat(result_failure_errors(schedule_results, category: :account_sync_error, message_key: :account_sync_failed))

      # Phase 5: Collect transaction statistics
      account_ids = linked_accounts
                    .includes(account_provider: :account)
                    .filter_map { |provider_account| provider_account.current_account&.id }
      collect_transaction_stats(sync, account_ids: account_ids, source: provider_key)
    else
      Rails.logger.info "#{self.class.name} - No linked accounts to process"
    end

    # Mark sync health
    collect_health_stats(sync, errors: sync_errors.presence)
  rescue ImportFailedError => e
    DebugLogEntry.capture(
      category: "provider_sync_error",
      level: "error",
      message: "Import failed",
      source: self.class.name,
      provider_key: provider_key,
      family: provider_item.family,
      metadata: { "#{provider_key}_item_id": provider_item.id, error_message: import_result[:error].presence || e.message }
    )
    collect_health_stats(sync, errors: sync_errors)
    raise SafeSyncError.new(e.message), cause: nil
  rescue ProcessingFailedError => e
    collect_health_stats(sync, errors: sync_errors)
    raise SafeSyncError.new(e.message), cause: nil
  rescue => e
    safe_message = user_safe_error_message(e)
    Rails.logger.error "#{self.class.name} - sync failed for #{provider_item.class.name} #{provider_item.id}: #{e.class} - #{e.message}"
    Rails.logger.error Array(e.backtrace).first(10).join("\n")
    DebugLogEntry.capture(
      category: "provider_sync_error",
      level: "error",
      message: "Sync failed",
      source: self.class.name,
      provider_key: provider_key,
      family: provider_item.family,
      metadata: { "#{provider_key}_item_id": provider_item.id, error_class: e.class.name, error_message: e.message }
    )
    Sentry.capture_exception(e) do |scope|
      scope.set_tags("#{provider_key}_item_id": provider_item.id, sync_id: sync.try(:id))
    end
    collect_health_stats(sync, errors: [ { message: safe_message, category: "sync_error" } ])
    # cause: nil keeps the raw error, reported above, out of the safe error.
    raise SafeSyncError.new(safe_message), cause: nil
  end

  def perform_post_sync
    # no-op
  end

  private

    def update_status(sync, key, **options)
      return unless sync.respond_to?(:status_text)

      sync.update!(status_text: I18n.t("#{provider_key}_items.syncer.#{key}", **options))
    end

    def collect_provider_setup_stats(sync, total_count:, linked_count:, unlinked_count:)
      return {} unless sync.respond_to?(:sync_stats)

      setup_stats = {
        "total_accounts" => total_count,
        "linked_accounts" => linked_count,
        "unlinked_accounts" => unlinked_count
      }

      merge_sync_stats(sync, setup_stats)
      setup_stats
    end

    # The keyword arguments for `import_latest_<key>_data`.
    def import_arguments(sync, synced_at:)
      { sync_start_date: sync.window_start_date }
    end

    # The keyword arguments for `process_accounts`.
    def process_arguments(synced_at:)
      {}
    end

    # Sync stats from the import result, recorded before a failed import stops
    # the sync, so they are kept either way. collect_data_quality_stats replaces
    # the sync's notices and details rather than adding to them, so a provider
    # that also reports them from #collect_processing_warnings must combine both.
    def collect_import_stats(_sync, _import_result)
    end

    # The unlinked provider accounts still awaiting setup, or nil to count every
    # unlinked one. A provider that remembers a skipped account narrows it.
    def awaiting_setup_accounts
      nil
    end

    # The sync errors an import result reports. A provider whose import
    # reports failures another way overrides this.
    def import_result_errors(result)
      return [] if result.is_a?(Hash) && result[:success]

      unless result.is_a?(Hash)
        return [ sync_error(:import_error, :import_failed) ]
      end

      errors = []
      accounts_failed = result[:accounts_failed].to_i
      transactions_failed = result[:transactions_failed].to_i

      errors << sync_error(:account_import_error, :accounts_failed, count: accounts_failed) if accounts_failed.positive?
      errors << sync_error(:transaction_import_error, :transactions_failed, count: transactions_failed) if transactions_failed.positive?
      balances_failed = result[:balances_failed].to_i
      errors << sync_error(:balance_import_error, :balances_failed, count: balances_failed) if balances_failed.positive?
      if errors.empty?
        errors << (result[:error].present? ? sync_error(:import_error, :import_failed_with_error, error: result[:error]) : sync_error(:import_error, :import_failed))
      end
      errors
    end

    def import_failed?(result)
      return false unless result.is_a?(Hash) && result[:success] == false
      return true if requires_complete_transactions? && result[:transactions_failed].to_i.positive?

      # No individual failures means the import failed as a whole.
      %i[accounts_failed transactions_failed balances_failed].all? { |key| result[key].to_i.zero? }
    end

    # Some providers cannot safely process balances or advance the sync date
    # when a transaction fetch or an account's processing fails, even for a
    # single account.
    def requires_complete_transactions?
      false
    end

    def result_failure_errors(results, category:, message_key:)
      failed_count = Array(results).count { |result| result.is_a?(Hash) && result[:success] == false }
      return [] unless failed_count.positive?

      [ sync_error(category, message_key, count: failed_count) ]
    end

    def sync_error(category, message_key, **options)
      {
        message: I18n.t("#{provider_key}_items.syncer.#{message_key}", **options),
        category: category.to_s
      }
    end

    def user_safe_error_message(error)
      key = credentials_error?(error) ? :credentials_invalid : :failed
      I18n.t("#{provider_key}_items.syncer.#{key}")
    end

    def credentials_error?(_error)
      false
    end

    # Data quality warnings about the linked provider accounts just processed.
    def collect_processing_warnings(_sync, _linked_provider_accounts)
    end

    def provider_key
      provider_item.provider_key
    end
end
