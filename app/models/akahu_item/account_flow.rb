# frozen_string_literal: true

class AkahuItem::AccountFlow < ProviderItem::AccountFlow
  def self.cache_sensitive_params
    %i[app_token user_token]
  end

  # Akahu names an account's id `_id`; the kit reads `id`.
  def self.with_kit_id(account_data)
    data = account_data.with_indifferent_access
    data[:_id].present? ? data.merge(id: data[:_id]) : data
  end

  # Accounts the user skipped stay out of setup, which lists them by name.
  def unlinked_provider_accounts
    super.where(ignored: false).order(:name)
  end

  private

    def provider_error_class
      Provider::Akahu::AkahuError
    end

    def resolve_item(id)
      return credentialed_items.find_by(id: id) if id.present?

      credentialed_items.first if credentialed_items.one?
    end

    def fetch_accounts
      provider = item&.akahu_provider
      raise NoApiTokenError unless provider

      provider.get_accounts.map { |account_data| self.class.with_kit_id(account_data) }
    end

    # Akahu's account numbers and balances stay out of the cache store, which is not encrypted.
    def cache_fetched_accounts?
      false
    end

    def provider_account_snapshot_changed?(akahu_account, account_data)
      akahu_account.raw_payload.to_h.deep_stringify_keys != reported_snapshot(account_data).deep_stringify_keys
    end

    def upsert_provider_account!(account_id, account_data)
      akahu_account = item.akahu_accounts.find_or_initialize_by(account_id: account_id.to_s)
      akahu_account.upsert_akahu_snapshot!(reported_snapshot(account_data))
      akahu_account
    end

    def remember_skipped_account(akahu_account)
      akahu_account.update!(ignored: true)
    end

    # The account as Akahu reported it, without the id added for the kit.
    def reported_snapshot(account_data)
      data = account_data.with_indifferent_access
      data[:_id].present? ? data.except(:id) : data
    end
end
