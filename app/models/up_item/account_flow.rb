# frozen_string_literal: true

class UpItem::AccountFlow < ProviderItem::AccountFlow
  def self.cache_sensitive_params
    %i[access_token]
  end

  # Accounts the user skipped stay out of setup, which lists them by name.
  def unlinked_provider_accounts
    super.where(ignored: false).order(:name)
  end

  private

    def provider_error_class
      Provider::Up::UpError
    end

    def resolve_item(id)
      return credentialed_items.find_by(id: id) if id.present?

      credentialed_items.first if credentialed_items.one?
    end

    def fetch_accounts
      provider = item&.up_provider
      raise NoApiTokenError unless provider

      provider.get_accounts
    end

    # Up's account names and balances stay out of the cache store, which is not encrypted.
    def cache_fetched_accounts?
      false
    end

    def provider_account_snapshot_changed?(up_account, account_data)
      up_account.raw_payload.to_h.deep_stringify_keys != account_data.to_h.deep_stringify_keys
    end

    def upsert_provider_account!(account_id, account_data)
      up_account = item.up_accounts.find_or_initialize_by(account_id: account_id.to_s)
      up_account.upsert_up_snapshot!(account_data)
      up_account
    end

    def remember_skipped_account(up_account)
      up_account.update!(ignored: true)
    end

    # The import brings the account's history, and the balance recorded with it
    # anchors it (ProviderAccount#record_current_balance).
    def anchor_new_accounts?
      false
    end

    def account_created(account)
      # Up's new accounts already start with the balance Up listed.
      AccountProvider.find_by!(account: account).provider.record_linked_balance(account.balance)
    end
end
