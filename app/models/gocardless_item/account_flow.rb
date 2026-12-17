# frozen_string_literal: true

class GocardlessItem::AccountFlow < ProviderItem::AccountFlow
  def self.cache_sensitive_params
    %i[secret_id secret_key requisition_id]
  end

  private

    def provider_error_class
      Provider::Gocardless::GocardlessError
    end

    def resolve_item(id)
      items = credentialed_items.where.not(requisition_id: nil)
      id.present? ? items.find_by(id: id) : (items.first if items.one?)
    end

    # Sync owns API fetching and IBAN remapping. Reading the stored accounts
    # here avoids spending the bank's daily quota again on every setup screen.
    def fetch_accounts
      raise NoApiTokenError unless item&.credentials_configured? && item.requisition_id.present?

      item.gocardless_accounts.map do |account|
        { id: account.account_id, name: account.name, currency: account.currency, account_type: account.account_type }
      end
    end

    def cache_fetched_accounts?
      false
    end

    def provider_account_snapshot_changed?(_account, _data)
      false
    end

    def upsert_provider_account!(account_id, _data)
      item.gocardless_accounts.find_by!(account_id: account_id)
    end

    def account_offered_as?(data, type)
      mapped = GocardlessAccount.accountable_type_for(data.with_indifferent_access[:account_type])
      mapped.nil? || mapped == type
    end

    def provider_account_offered_as?(account, type)
      account_offered_as?({ account_type: account.account_type }, type)
    end

    # CACC identifies a cash account, not necessarily a checking account.
    def selected_subtype_for(selected_type:, submitted_subtype:)
      return nil if selected_type == "Depository" && submitted_subtype.blank?

      super
    end
end
