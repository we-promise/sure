# frozen_string_literal: true

class OpenfeedItem::AccountFlow < ProviderItem::AccountFlow
  def self.cache_sensitive_params
    %i[client_id]
  end

  def self.setup_extra_fields
    %i[sync_start_date]
  end

  def unlinked_provider_accounts
    super.where(ignored: false)
  end

  private

    def provider_error_class
      Provider::Openfeed::Error
    end

    def provider_error_message(error)
      case error
      when Provider::Openfeed::AuthenticationError
        I18n.t("openfeed_items.syncer.credentials_invalid")
      when Provider::Openfeed::CreditsExhaustedError
        I18n.t("openfeed_items.syncer.credits_exhausted")
      else
        super
      end
    end

    def resolve_item(id)
      return credentialed_items.find_by(id: id) if id.present?

      credentialed_items.first if credentialed_items.one?
    end

    def fetch_accounts
      provider = item&.openfeed_provider
      raise NoApiTokenError unless provider

      provider.list_accounts.map { |account| account.merge("id" => account["accountId"]) }
    rescue Provider::Openfeed::AuthenticationError
      item.mark_sign_in_ended!
      raise
    end

    # openfeed's account names and masked numbers stay out of the cache store, which is not encrypted.
    def cache_fetched_accounts?
      false
    end

    def account_offered_as?(account, accountable_type)
      OpenfeedAccount.accountable_type_for(account).in?([ nil, accountable_type ])
    end

    def provider_account_snapshot_changed?(openfeed_account, account_data)
      openfeed_account.raw_payload != account_data.except("id")
    end

    def upsert_provider_account!(account_id, account_data)
      openfeed_account = item.openfeed_accounts.find_or_initialize_by(account_id: account_id.to_s)
      openfeed_account.upsert_from_openfeed!(account_data.except("id"))
      openfeed_account
    end

    def remember_skipped_account(openfeed_account)
      openfeed_account.update!(ignored: true)
    end

    # The import anchors today's balance. An opening anchor as well would reset the balance
    # part way through the imported history.
    def anchor_new_accounts?
      false
    end
end
