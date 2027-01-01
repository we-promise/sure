# frozen_string_literal: true

class OpenBankingIoItem::AccountFlow < ProviderItem::AccountFlow
  def self.cache_sensitive_params
    %i[api_key private_key]
  end

  # Accounts the user skipped stay out of setup, which lists them by name.
  def unlinked_provider_accounts
    super.where(ignored: false).order(:name)
  end

  private

    def provider_error_class
      Provider::OpenBankingIo::Error
    end

    def resolve_item(id)
      return credentialed_items.find_by(id: id) if id.present?

      credentialed_items.first if credentialed_items.one?
    end

    def fetch_accounts
      item.open_banking_io_provider.get_accounts(max_wait: 0)
    end

    # Account numbers and balances stay out of the cache store, which is not encrypted.
    def cache_fetched_accounts?
      false
    end

    def provider_account_snapshot_changed?(open_banking_io_account, account_data)
      open_banking_io_account.raw_payload != account_data
    end

    def upsert_provider_account!(account_id, account_data)
      item.open_banking_io_accounts.find_or_initialize_by(account_id: account_id).tap do |open_banking_io_account|
        open_banking_io_account.upsert_open_banking_io_snapshot!(account_data)
      end
    end

    def remember_skipped_account(open_banking_io_account)
      open_banking_io_account.update!(ignored: true)
    end

    # The import anchors today's balance. An opening anchor two years back would
    # reset the balance part way through a longer history.
    def anchor_new_accounts?
      false
    end
end
