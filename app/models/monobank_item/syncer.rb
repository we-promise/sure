class MonobankItem::Syncer
  include SyncStats::Collector

  SafeSyncError = Class.new(StandardError)

  # Error carrying the structured per-stage sync errors for health reporting.
  class SyncError < StandardError
    attr_reader :sync_errors

    # Build the error with a +message+ and the collected +sync_errors+.
    def initialize(message, sync_errors:)
      super(message)
      @sync_errors = sync_errors
    end
  end

  attr_reader :monobank_item

  # Build a syncer for the given +monobank_item+.
  def initialize(monobank_item)
    @monobank_item = monobank_item
  end

  # Run the full sync: import, account setup detection, transaction processing,
  # balance sync scheduling, and stats/health collection. Raises on failures.
  def perform_sync(sync)
    sync.update!(status_text: I18n.t("monobank_item.sync.status.importing")) if sync.respond_to?(:status_text)
    import_result = monobank_item.import_latest_monobank_data
    # Before the failure check: accounts left for a later sync are still worth
    # reporting when another account's import failed outright.
    collect_skipped_account_stats(sync, import_result)
    raise_if_failed_result!(import_result, stage: "Monobank import")

    sync.update!(status_text: I18n.t("monobank_item.sync.status.checking_setup")) if sync.respond_to?(:status_text)
    collect_setup_stats(sync, provider_accounts: monobank_item.monobank_accounts)

    linked_accounts = monobank_item.monobank_accounts.joins(:account_provider)
    unlinked_accounts = monobank_item.monobank_accounts.needs_setup

    if unlinked_accounts.any?
      monobank_item.update!(pending_account_setup: true)
      sync.update!(status_text: I18n.t("monobank_item.sync.status.needs_setup", count: unlinked_accounts.count)) if sync.respond_to?(:status_text)
    else
      monobank_item.update!(pending_account_setup: false)
    end

    if linked_accounts.any?
      sync.update!(status_text: I18n.t("monobank_item.sync.status.processing")) if sync.respond_to?(:status_text)
      mark_import_started(sync)
      process_results = monobank_item.process_accounts
      raise_if_failed_results!(process_results, stage: "Monobank account processing")

      sync.update!(status_text: I18n.t("monobank_item.sync.status.calculating")) if sync.respond_to?(:status_text)
      schedule_results = monobank_item.schedule_account_syncs(
        parent_sync: sync,
        window_start_date: sync.window_start_date,
        window_end_date: sync.window_end_date
      )
      raise_if_failed_results!(schedule_results, stage: "Monobank account sync scheduling")

      account_ids = linked_accounts.includes(:account_provider).filter_map { |ua| ua.current_account&.id }
      collect_transaction_stats(sync, account_ids: account_ids, source: "monobank")
    else
      Rails.logger.info "MonobankItem::Syncer - No linked accounts to process"
    end

    collect_health_stats(sync, errors: nil, **rate_limit_stats)
  rescue SyncError => e
    collect_health_stats(sync, errors: e.sync_errors, **rate_limit_stats)
    raise
  rescue => e
    safe_message = I18n.t("monobank_item.errors.sync_failed")
    DebugLogEntry.capture(
      category: "provider_sync_error",
      level: "error",
      message: "Unexpected sync error",
      source: self.class.name,
      provider_key: "monobank",
      family: monobank_item.family,
      metadata: { monobank_item_id: monobank_item.id, error_class: e.class.name, error_message: e.message }
    )
    collect_health_stats(sync, errors: [ { message: safe_message, category: "sync_error" } ], **rate_limit_stats)
    raise SafeSyncError.new(safe_message), cause: nil
  end

  # Post-sync hook (no work required for Monobank).
  def perform_post_sync
    # no-op
  end

  private

    # Accounts the import left for a later sync (request budget used up, or Monobank
    # throttled) still let the sync complete, so record them where the connection card
    # and the sync summary can say so instead of reporting a plain success. The notices
    # count accounts per reason rather than naming them: the summary is shown to anyone
    # who can see every account still on the connection, which can include an account
    # unlinked since this sync.
    def collect_skipped_account_stats(sync, import_result)
      skipped = Array(import_result.with_indifferent_access[:skipped_accounts]).map(&:with_indifferent_access)
      return if skipped.empty?

      @rate_limited_at = import_result.with_indifferent_access[:rate_limited_at]
      reasons = skipped.map { |entry| entry[:reason].to_s }.tally

      merge_sync_stats(sync, {
        "accounts_skipped" => skipped.size,
        "accounts_skipped_reasons" => reasons
      })

      collect_data_quality_stats(sync,
        notices: skipped.size,
        details: reasons.map do |reason, count|
          { message: I18n.t("provider_warnings.monobank_accounts_skipped.#{reason}", count: count), severity: "info" }
        end
      )
    end

    # Health-stat arguments flagging a throttled sync, empty when Monobank did not throttle.
    def rate_limit_stats
      return {} if @rate_limited_at.blank?

      { rate_limited: true, rate_limited_at: @rate_limited_at }
    end

    # Raise a SyncError if a single result hash indicates failure.
    def raise_if_failed_result!(result, stage:)
      return unless failed_result?(result)

      errors = errors_from_result(result, stage: stage)
      raise SyncError.new(error_message(stage, errors), sync_errors: errors)
    end

    # Raise a SyncError if any result in the collection indicates failure.
    def raise_if_failed_results!(results, stage:)
      errors = Array(results).filter_map do |result|
        next unless failed_result?(result)

        errors_from_result(result, stage: stage).first
      end

      return if errors.empty?

      raise SyncError.new(error_message(stage, errors), sync_errors: errors)
    end

    # True when +result+ is a hash explicitly flagged success: false.
    def failed_result?(result)
      result.is_a?(Hash) && result.with_indifferent_access[:success] == false
    end

    # Normalize a failed result into an array of { message:, category: } errors.
    def errors_from_result(result, stage:)
      data = result.with_indifferent_access
      messages = []
      messages << data[:error] if data[:error].present?
      messages << "#{data[:accounts_failed]} accounts failed" if data[:accounts_failed].to_i.positive?
      messages << "#{data[:transactions_failed]} transactions failed" if data[:transactions_failed].to_i.positive?
      messages.concat(Array(data[:errors]).map { |error| error_message_value(error) }.compact)
      messages << "#{stage} failed" if messages.empty?

      messages.map { |message| { message: "#{stage}: #{message}", category: "sync_error" } }
    end

    # Join the error messages into a single stage summary string.
    def error_message(stage, errors)
      messages = errors.map { |error| error[:message] || error["message"] }.compact
      messages.presence&.join(", ") || "#{stage} failed"
    end

    # Extract a human-readable message from a heterogeneous error value.
    def error_message_value(error)
      return error[:message].presence || error["message"].presence || error[:error].presence || error["error"].presence if error.is_a?(Hash)

      error.to_s.presence
    end
end
