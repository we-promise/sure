# frozen_string_literal: true

class OpenBankingIoItem::Syncer < ProviderItem::Syncer
  private

    # The importer picks each account's start date itself.
    def import_arguments(_sync, synced_at:)
      {}
    end

    # Accounts the user skipped are not awaiting setup.
    def awaiting_setup_accounts
      provider_item.open_banking_io_accounts.needs_setup
    end

    # What open-banking.io already held was still imported, so these are shown
    # without failing the sync.
    def import_result_errors(result)
      errors = super
      errors << sync_error(:payment_required, :payment_required) if result[:payment_required]
      %i[reconnect_needed accounts_missing refresh_failed].each do |key|
        errors << sync_error(key, key, count: result[key]) if result[key].to_i.positive?
      end
      errors
    end

    def credentials_error?(error)
      error.is_a?(Provider::OpenBankingIo::AuthenticationError)
    end
end
