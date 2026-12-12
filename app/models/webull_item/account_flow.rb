# frozen_string_literal: true

class WebullItem::AccountFlow < ProviderItem::AccountFlow
  def self.cache_sensitive_params
    %i[app_key app_secret]
  end

  private

    def fetch_accounts
      raise NoApiTokenError unless item&.credentials_configured?

      item.authorized_webull_provider!.list_accounts.map do |account|
        data = WebullAccount.normalize_payload(account)
        data.merge(id: data[:id].presence || data[:account_id])
      end
    end

    def resolve_item(id)
      WebullItem.resolve_for(family: family, webull_item_id: id)
    end

    def provider_error_class
      Provider::Webull::Error
    end

    def upsert_provider_account!(account_id, account_data)
      webull_account = item.webull_accounts.find_or_initialize_by(account_id: account_id.to_s)
      webull_account.upsert_from_webull!(account_data)
      webull_account
    end

    def provider_account_snapshot_changed?(webull_account, account_data)
      data = WebullAccount.normalize_payload(account_data)

      webull_account.name != WebullAccount.name_for(data) ||
        webull_account.account_type != data[:account_type] ||
        webull_account.account_number != data[:account_number]
    end
end
