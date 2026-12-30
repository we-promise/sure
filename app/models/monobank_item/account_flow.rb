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

    # Monobank answers one client-info request a minute. A fetched list is stored in
    # the connection's own accounts, which are encrypted, and while Monobank asks to
    # wait the stored accounts are offered instead.
    def fetch_accounts
      provider = item&.monobank_provider
      raise NoApiTokenError unless provider

      provider.get_accounts.tap { |accounts| store_fetched_accounts(accounts) }
    rescue Provider::Monobank::RateLimitError
      snapshots = stored_accounts(item.monobank_accounts)
      raise if snapshots.empty?

      snapshots
    end

    # Leave the next client-info request for the first sync. A direct link
    # without all the selected snapshots still needs a fresh account list.
    def accounts_for_linking(account_ids)
      return super unless item&.credentials_configured?

      ids = account_ids.map(&:to_s)
      snapshots = stored_accounts(item.monobank_accounts.where(account_id: ids))
      return super unless (ids - snapshots.map { |snapshot| snapshot[:id].to_s }).empty?

      snapshots
    end

    def stored_accounts(scope)
      scope.select(:raw_payload).filter_map { |account| account.raw_payload.presence&.with_indifferent_access }
    end

    # The list holds card numbers and IBANs, and the cache store is not encrypted.
    def cache_fetched_accounts?
      false
    end

    # Provider::Monobank#get_accounts drops any account without an id.
    def store_fetched_accounts(accounts)
      accounts.each { |account_data| upsert_provider_account!(account_data.with_indifferent_access[:id], account_data) }
    end

    def provider_account_snapshot_changed?(monobank_account, account_data)
      monobank_account.raw_payload.to_h.deep_stringify_keys != account_data.to_h.deep_stringify_keys
    end

    def upsert_provider_account!(account_id, account_data)
      monobank_account = item.monobank_accounts.find_or_initialize_by(account_id: account_id.to_s)
      monobank_account.upsert_monobank_snapshot!(account_data)
      monobank_account
    end

    # Marks the opening balance made with the account as Monobank's, so syncs may
    # correct it (MonobankAccount::Processor) until a person sets it.
    def account_created(account)
      account.valuations.opening_anchor.sole.entry.update!(source: provider_key)
    end

    def remember_skipped_account(monobank_account)
      monobank_account.update!(ignored: true)
    end
end
