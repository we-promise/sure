# frozen_string_literal: true

class PluggyItem::AccountFlow < ProviderItem::AccountFlow
  def self.cache_sensitive_params
    %i[client_id client_secret pluggy_item_id]
  end

  private

    def provider_error_class
      Provider::Pluggy::Error
    end

    def resolve_item(id)
      PluggyItem.resolve_for(family: family, pluggy_item_id: id)
    end

    def fetch_accounts
      raise NoApiTokenError unless item&.credentials_configured? && item.pluggy_item_id.present?

      @fetched_accounts = item.pluggy_provider.get_accounts.map { |account| account.to_h.with_indifferent_access }
    end

    # Pluggy types an account BANK or CREDIT; a CREDIT account is a card.
    def account_offered_as?(account, accountable_type)
      credit = account.with_indifferent_access[:type].to_s.casecmp?("credit")
      accountable_type == "CreditCard" ? credit : !credit
    end

    def provider_account_offered_as?(provider_account, accountable_type)
      credit = provider_account.account_type.to_s.casecmp?("credit")
      accountable_type == "CreditCard" ? credit : !credit
    end

    def provider_account_snapshot_changed?(pluggy_account, account_data)
      pluggy_account.raw_payload.to_h.deep_stringify_keys != account_data.to_h.deep_stringify_keys
    end

    # Under the name the importer offers it by, not the one Pluggy reports,
    # which takes the connection's other accounts, as just read.
    def upsert_provider_account!(_account_id, account_data)
      name = PluggyItem::Importer.new(item, pluggy_provider: item.pluggy_provider).account_name(account_data, @fetched_accounts || accounts)
      PluggyAccount.upsert_from_pluggy!(account_data, pluggy_item: item, name: name)
    end
end
