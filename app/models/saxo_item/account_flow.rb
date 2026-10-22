# frozen_string_literal: true

# Saxo's accounts on the provider kit: Investment accounts only, linked to an
# existing account only in the same currency, with a PEA subtype for PEA
# accounts. Saxo reports `AccountId`, which the kit reads as `id`.
class SaxoItem::AccountFlow < ProviderItem::AccountFlow
  # The accounts list does not depend on the session tokens, which rotate.
  def self.cache_sensitive_params
    %i[application_key_digest]
  end

  def select_existing_account_result(account:)
    @target_currency = account&.currency
    super
  end

  def link_existing_account_result(account:, provider_account_id:)
    @target_currency = account&.currency
    super
  end

  def link_new_accounts!(account_ids:, accountable_type:)
    super.tap { |result| result.created_accounts.each { |account| apply_subtype(account) } }
  end

  def import_accounts_from_api
    raise NoApiTokenError unless item&.credentials_configured?

    item.refresh_saxo_accounts!(item.saxo_provider.accounts)
    nil
  end

  # Links only accounts Saxo still reports, and imports each one's whole
  # history, even an account linked before.
  def complete_setup!(account_types:, account_subtypes:, **options)
    import_accounts_from_api
    submitted = item.saxo_accounts.where(id: account_types.keys)
    submitted.left_joins(:account_provider).where(account_providers: { id: nil }).update_all(history_synced_on: nil)
    defaults = submitted.to_h { |provider_account| [ provider_account.id.to_s, provider_account.subtype ] }
    super(account_types: account_types, account_subtypes: defaults.merge(account_subtypes.compact_blank), **options)
  end

  private
    def provider_error_class
      Provider::Saxo::Error
    end

    def resolve_item(id)
      SaxoItem.resolve_for(family: family, saxo_item_id: id)
    end

    # Without the accounts another connection of the family has linked.
    def fetch_accounts
      taken = item.linked_elsewhere_account_ids
      item.saxo_provider.accounts.reject { |raw| taken.include?(raw["AccountId"]) }.map { |raw| raw.merge("id" => raw["AccountId"]) }
    end

    def account_offered_as?(account, _accountable_type)
      @target_currency.nil? || account["Currency"] == @target_currency
    end

    def upsert_provider_account!(_account_id, account_data)
      item.upsert_saxo_account!(account_data.except("id"))
    end

    def apply_subtype(account)
      provider_account = account.account_providers.first&.provider
      account.accountable.update!(subtype: provider_account.subtype) if provider_account
    end
end
