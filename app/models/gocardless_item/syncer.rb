# frozen_string_literal: true

class GocardlessItem::Syncer < ProviderItem::Syncer
  def perform_sync(sync)
    @current_sync = sync
    @partial_import_failure = false
    super
    # Do not advance last_synced_at after a partial import, even though the
    # successfully fetched accounts have been processed by the shared syncer.
    raise SafeSyncError, I18n.t("gocardless_items.syncer.import_failed") if @partial_import_failure
  ensure
    @current_sync = nil
  end

  private

    def import_result_errors(result)
      merge_sync_stats(@current_sync, result[:stats]) if result.is_a?(Hash) && result[:stats].is_a?(Hash)
      @partial_import_failure = !result.is_a?(Hash) || !result[:success]
      super
    end

    def credentials_error?(error)
      error.is_a?(Provider::Gocardless::AuthenticationError) || error.is_a?(GocardlessItem::Importer::CredentialsError)
    end
end
