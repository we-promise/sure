class MonobankItem::Syncer < ProviderItem::Syncer
  private

    # Monobank's importer pages each account's statements from its own sync markers.
    def import_arguments(_sync, synced_at:)
      {}
    end

    # The import moves a statement's marker to a later time, so a marker before
    # this one means the statement was not fetched in this sync.
    def process_arguments(synced_at:)
      { synced_at: synced_at }
    end

    # A new balance without its statement would change past balances.
    def requires_complete_transactions?
      true
    end

    # Accounts the user skipped are not awaiting setup.
    def awaiting_setup_accounts
      provider_item.monobank_accounts.needs_setup
    end

    # Accounts the import left for a later sync (request budget used up, or Monobank
    # throttled) still let the sync complete, so record them where the connection card
    # and the sync summary can say so instead of reporting a plain success. The notices
    # count accounts per reason rather than naming them: the summary is shown to anyone
    # who can see every account still on the connection, which can include an account
    # unlinked since this sync. The rate-limit flag is written here too, because the
    # health stats only ever add it, so no later error path clears it.
    def collect_import_stats(sync, import_result)
      return unless import_result.is_a?(Hash)

      result = import_result.with_indifferent_access
      skipped = Array(result[:skipped_accounts]).map(&:with_indifferent_access)
      return if skipped.empty?

      reasons = skipped.map { |entry| entry[:reason].to_s }.tally
      stats = { "accounts_skipped" => skipped.size, "accounts_skipped_reasons" => reasons }
      if result[:rate_limited_at].present?
        stats["rate_limited"] = true
        stats["rate_limited_at"] = result[:rate_limited_at].iso8601
      end
      merge_sync_stats(sync, stats)

      collect_data_quality_stats(sync,
        notices: skipped.size,
        details: reasons.map do |reason, count|
          { message: I18n.t("provider_warnings.monobank_accounts_skipped.#{reason}", count: count), severity: "info" }
        end
      )
    end
end
