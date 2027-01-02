# frozen_string_literal: true

class MercuryItem::AccountFlow < ProviderItem::AccountFlow
  def self.cache_sensitive_params
    %i[token base_url]
  end

  private

    def provider_error_class
      Provider::Mercury::MercuryError
    end

    # Mercury says why it rejected a token when the user can fix it.
    def provider_error_message(error)
      case error.api_code
      when "ipNotWhitelisted"
        I18n.t("mercury_items.errors.ip_not_allowed", ip: IPAddr.new(error.ip.to_s).to_s)
      when "noTokenInDBButMaybeMalformed"
        I18n.t("mercury_items.errors.malformed_token")
      else
        super
      end
    rescue IPAddr::Error
      I18n.t("mercury_items.errors.ip_not_allowed", ip: "unknown")
    end

    def resolve_item(id)
      MercuryItem.resolve_for(family: family, mercury_item_id: id)
    end

    def fetch_accounts
      provider = item&.mercury_provider
      raise NoApiTokenError unless provider.present?

      accounts_data = provider.get_accounts
      @last_credit_error = provider.respond_to?(:last_credit_error) ? provider.last_credit_error : nil
      accounts_data[:accounts] || []
    end

    def cache_fetched_accounts?
      !transient_credit_error?
    end

    def transient_credit_error?
      @last_credit_error.present? && !@last_credit_error[:error_type].in?(%i[access_forbidden not_found])
    end

    def account_offered_as?(account, accountable_type)
      data = account.with_indifferent_access
      credit = data[:kind].to_s.casecmp?("credit") || data[:type].to_s.casecmp?("credit")
      accountable_type == "CreditCard" ? credit : !credit
    end

    def provider_account_offered_as?(provider_account, accountable_type)
      account_offered_as?(provider_account_payload(provider_account), accountable_type)
    end

    def provider_account_payload(provider_account)
      payload = provider_account.raw_payload.presence || {}
      return payload if payload.present?

      meta = provider_account.institution_metadata || {}
      { kind: meta["account_kind"], type: meta["account_type"] }.compact
    end

    def empty_selection_message(scope, key, compatible_accounts)
      if compatible_accounts.empty? && @selection_accountable_type == "CreditCard" && transient_credit_error?
        return I18n.t("mercury_items.select_accounts.credit_accounts_temporarily_unavailable")
      end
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

    # The import brings the account's history, and the balance recorded with it
    # anchors it (ProviderAccount#record_current_balance).
    def anchor_new_accounts?
      false
    end

    def account_created(account)
      AccountProvider.find_by!(account: account).provider.record_linked_balance
    end
end
