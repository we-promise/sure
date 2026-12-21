# frozen_string_literal: true

class MonobankItem::AccountFlow < ProviderItem::AccountFlow
  def self.cache_sensitive_params
    %i[access_token]
  end

  # Accounts the user skipped stay out of setup, which lists them by name.
  def unlinked_provider_accounts
    super.where(ignored: false).order(:name)
  end

  private

    def provider_error_class
      Provider::Monobank::Error
    end

    def resolve_item(id)
      return credentialed_items.find_by(id: id) if id.present?

      credentialed_items.first if credentialed_items.one?
    end

    # Monobank answers one client-info request a minute, so a list fetched in the
    # last few minutes is reused, and while Monobank asks to wait the accounts the
    # last sync stored are offered instead.
    def fetch_accounts
      provider = item&.monobank_provider
      raise NoApiTokenError unless provider

      Rails.cache.read(cache_key) || provider.get_accounts
    rescue Provider::Monobank::RateLimitError
      stored_accounts = item.monobank_accounts.filter_map { |monobank_account| monobank_account.raw_payload.presence&.with_indifferent_access }
      raise if stored_accounts.empty?

      @offered_stored_accounts = true
      stored_accounts
    end

    def cache_fetched_accounts?
      !@offered_stored_accounts
    end

    def provider_account_snapshot_changed?(monobank_account, account_data)
      monobank_account.raw_payload.to_h.deep_stringify_keys != account_data.to_h.deep_stringify_keys
    end

    def upsert_provider_account!(account_id, account_data)
      monobank_account = item.monobank_accounts.find_or_initialize_by(account_id: account_id.to_s)
      monobank_account.upsert_monobank_snapshot!(account_data)
      monobank_account
    end

    def remember_skipped_account(monobank_account)
      monobank_account.update!(ignored: true)
    end
end
