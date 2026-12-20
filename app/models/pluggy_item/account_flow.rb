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

      accounts = item.pluggy_provider.get_accounts.map { |account| account.to_h.with_indifferent_access }
      @fetched_accounts = accounts + local_investment_containers(accounts)
    end

    # The investment container the importer synthesizes when /accounts lists
    # no investment account exists only here, so it is offered from its
    # stored payload.
    def local_investment_containers(accounts)
      listed_ids = accounts.map { |account| account[:id].to_s }
      item.pluggy_accounts.where("pluggy_accounts.account_id LIKE ?", "synthetic-investment-%")
          .where.not(account_id: listed_ids)
          .filter_map { |container| container.raw_payload.presence&.to_h&.with_indifferent_access }
    end

    def account_offered_as?(account, accountable_type)
      offered_as?(account.with_indifferent_access[:type], accountable_type)
    end

    def provider_account_offered_as?(provider_account, accountable_type)
      offered_as?(provider_account.account_type, accountable_type)
    end

    # Pluggy types an account BANK or CREDIT, and an investment container
    # INVESTMENT: a card is offered only as a credit card, a container only
    # as an investment, and a bank account as anything else.
    def offered_as?(pluggy_type, accountable_type)
      case pluggy_type.to_s.downcase
      when "credit" then accountable_type == "CreditCard"
      when "investment" then accountable_type == "Investment"
      else !accountable_type.in?(%w[CreditCard Investment])
      end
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
