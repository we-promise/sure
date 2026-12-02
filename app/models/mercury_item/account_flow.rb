# frozen_string_literal: true

class MercuryItem::AccountFlow < ProviderItem::AccountFlow
  def self.cache_sensitive_params
    %i[token base_url]
  end

  private

    def provider_error_class
      Provider::Mercury::MercuryError
    end

    def resolve_item(id)
      MercuryItem.resolve_for(family: family, mercury_item_id: id)
    end

    def fetch_accounts
      provider = item&.mercury_provider
      raise NoApiTokenError unless provider.present?

      provider.get_accounts[:accounts] || []
    end

    def account_offered_as?(account, accountable_type)
      data = account.with_indifferent_access
      credit = data[:kind].to_s.casecmp?("credit") || data[:type].to_s.casecmp?("credit")
      accountable_type == "CreditCard" ? credit : !credit
    end

    def empty_selection_message(scope, key, compatible_accounts)
      return I18n.t("mercury_items.select_accounts.no_accounts_found") if compatible_accounts.empty?

      super
    end

    def provider_account_snapshot_changed?(mercury_account, account_data)
      mercury_account.raw_payload.to_h.deep_stringify_keys != account_data.to_h.deep_stringify_keys
    end

    def upsert_provider_account!(account_id, account_data)
      mercury_account = item.mercury_accounts.find_or_initialize_by(account_id: account_id.to_s)
      mercury_account.upsert_mercury_snapshot!(account_data)
      mercury_account
    end
end
