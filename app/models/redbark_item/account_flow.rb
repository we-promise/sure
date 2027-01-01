# frozen_string_literal: true

class RedbarkItem::AccountFlow < ProviderItem::AccountFlow
  # Banking and documents connections serve transactions; a brokerage
  # connection's accounts are not offered. Mirrors RedbarkItem::Importer.
  TRANSACTABLE_CATEGORIES = %w[banking documents].freeze

  def self.cache_sensitive_params
    %i[api_key]
  end

  def self.setup_extra_fields
    %i[sync_start_date]
  end

  # Accounts the user skipped stay out of setup, and so do stored ones Redbark
  # now lists as closed. None is offered when it recognised no stored account.
  def unlinked_provider_accounts
    return super.none if @accounts_changed

    super.where(ignored: false).where.not(redbark_account_id: @closed_account_ids.to_a)
  end

  private

    def provider_error_class
      Provider::Redbark::Error
    end

    def provider_error_message(error)
      error.try(:error_type) == :accounts_changed ? error.message : super
    end

    def resolve_item(id)
      return credentialed_items.find_by(id: id) if id.present?

      credentialed_items.first if credentialed_items.one?
    end

    def fetch_accounts
      provider = item&.redbark_provider
      raise NoApiTokenError unless provider.present?

      # Without connections the brokerage filter cannot apply, so a failed
      # fetch fails the listing; the kit records it in the debug log.
      @connections_by_id = provider.list_connections.index_by { |connection| connection[:id].to_s }
      accounts = provider.list_accounts
      item.verify_redbark_accounts_recognised!(accounts)
      closed, open = accounts.partition { |account| account[:accountStatus] == "unavailable" }
      @closed_account_ids = closed.map { |account| account[:id].to_s }
      open.select { |account| transactable_connection?(connection_for(account)) }
    rescue Provider::Redbark::AuthenticationError
      item.update!(status: :requires_update)
      raise
    rescue Provider::Redbark::Error => e
      @accounts_changed = e.error_type == :accounts_changed
      raise
    end

    def provider_account_snapshot_changed?(redbark_account, account_data)
      redbark_account.raw_payload.to_h.deep_stringify_keys != account_data.to_h.deep_stringify_keys
    end

    def upsert_provider_account!(account_id, account_data)
      redbark_account = item.redbark_accounts.find_or_initialize_by(redbark_account_id: account_id.to_s)
      redbark_account.upsert_from_redbark!(account_data, connection_data: connection_for(account_data))
      redbark_account
    end

    def remember_skipped_account(redbark_account)
      redbark_account.update!(ignored: true)
    end

    # The import brings the account's history and today's balance, which
    # anchors it; an opening anchor dated before that history would reset
    # the balance part way through it.
    def anchor_new_accounts?
      false
    end

    def connection_for(account_data)
      @connections_by_id.to_h[account_data.with_indifferent_access[:connectionId].to_s]
    end

    # An unknown connection, or one without a category, is offered.
    def transactable_connection?(connection)
      return true if connection.nil?

      category = connection[:category].to_s
      category.blank? || TRANSACTABLE_CATEGORIES.include?(category)
    end
end
