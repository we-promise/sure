# frozen_string_literal: true

class CoverflexItem::AccountFlow < ProviderItem::AccountFlow
  def self.cache_sensitive_params
    %i[session_blob]
  end

  def unlinked_provider_accounts
    item.setup_provider_accounts.left_joins(:account_provider).where(account_providers: { id: nil })
  end

  def link_new_accounts!(account_ids:, accountable_type:)
    with_item_session_lock { super(account_ids: account_ids, accountable_type: accountable_type) }
  end

  def link_existing_account!(account:, provider_account_id:)
    with_item_session_lock { super(account: account, provider_account_id: provider_account_id) }
  end

  private

    def with_item_session_lock
      item.with_session_lock do
        item.coverflex_accounts.reset
        item.class.uncached { yield }
      end
    end

    def cache_accounts?
      false
    end

    def provider_error_class
      Provider::Coverflex::Error
    end

    def resolve_item(id)
      items = family.coverflex_items.active.with_credentials.ordered
      id.present? ? items.find_by(id: id) : items.first if items.one? || id.present?
    end

    def fetch_accounts
      item.coverflex_accounts.reject(&:missing_from_provider?).map do |account|
        {
          id: account.account_id,
          name: account.name,
          currency: account.currency,
          current_balance: account.current_balance,
          raw_payload: account.raw_payload
        }
      end
    end

    def provider_account_offered_as?(provider_account, _accountable_type)
      !provider_account.missing_from_provider?
    end

    def provider_account_snapshot_changed?(coverflex_account, account_data)
      coverflex_account.raw_payload.to_h.deep_stringify_keys != account_data[:raw_payload].to_h.deep_stringify_keys
    end

    def upsert_provider_account!(account_id, account_data)
      coverflex_account = item.coverflex_accounts.find_or_initialize_by(account_id: account_id.to_s)
      coverflex_account.assign_attributes(
        name: account_data[:name],
        currency: account_data[:currency],
        current_balance: account_data[:current_balance],
        raw_payload: account_data[:raw_payload]
      )
      coverflex_account.save!
      coverflex_account
    end
end
