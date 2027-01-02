# frozen_string_literal: true

class RedbarkItem::Syncer < ProviderItem::Syncer
  private

    def credentials_error?(error)
      error.is_a?(Provider::Redbark::AuthenticationError)
    end

    # Trying again can't help here, so the user is told what does.
    def user_safe_error_message(error)
      error.try(:error_type) == :accounts_changed ? error.message : super
    end

    # ONE clock for the whole sync. The import stamps the account-details
    # snapshot with it, and the processing phase dates its findings by it, so
    # the freshness gate in RedbarkAccount::LoanDetailsProcessor compares a
    # clock against itself. A sync that fetches at 23:59 and processes at 00:00
    # would otherwise discard the snapshot it has just stored.
    def import_arguments(sync, synced_at:)
      { sync: sync, fetched_at: synced_at }
    end

    def process_arguments(synced_at:)
      { as_of: provider_item.family.local_date(synced_at) }
    end

    # Accounts the user skipped are not awaiting setup.
    def awaiting_setup_accounts
      provider_item.redbark_accounts.needs_setup
    end

    # Redbark's import returns its stats, listing each failure under "errors".
    # A result in the kit's own shape, with :success, is read as the kit reads it.
    def import_result_errors(result)
      return super if result.is_a?(Hash) && result.key?(:success)

      Array(result.is_a?(Hash) ? result["errors"] : nil)
    end
end
