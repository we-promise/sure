# frozen_string_literal: true

require "test_helper"

class MonobankItem::LifecycleTest < ActiveSupport::TestCase
  include ProviderItemLifecycleTests

  private
    def provider_item
      @provider_item ||= MonobankItem.create!(family: families(:dylan_family), name: "Test Monobank", access_token: "mono-lifecycle-token").tap do |item|
        item.monobank_accounts.create!(account_id: "mono_lifecycle_1", name: "Black card", currency: "UAH", account_type: "black", account_kind: "card")
      end
    end

    def other_provider_account
      @other_provider_account ||= lunchflow_accounts(:investment_account)
    end

    def selectable_accountable_type
      "Depository"
    end

    def provider_api_error
      @provider_api_error ||= Provider::Monobank::Error.new("Monobank is unavailable", failure_code: :server_error)
    end

    def api_accounts_for(account_ids)
      account_ids.map do |id|
        { id: id, kind: "card", type: "black", balance: 0, creditLimit: 0, currencyCode: 980 }.with_indifferent_access
      end
    end
end
