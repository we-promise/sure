# frozen_string_literal: true

require "test_helper"

class UpItem::LifecycleTest < ActiveSupport::TestCase
  include ProviderItemLifecycleTests

  private
    def provider_item
      @provider_item ||= UpItem.create!(family: families(:dylan_family), name: "Test Up", access_token: "up-lifecycle-token").tap do |item|
        item.up_accounts.create!(account_id: "up_lifecycle_1", name: "Spending", currency: "AUD", account_type: "TRANSACTIONAL")
      end
    end

    def other_provider_account
      @other_provider_account ||= lunchflow_accounts(:investment_account)
    end

    def selectable_accountable_type
      "Depository"
    end

    def provider_api_error
      @provider_api_error ||= Provider::Up::UpError.new("Up is unavailable", :server_error)
    end

    def api_accounts_for(account_ids)
      account_ids.map do |id|
        { id: id, displayName: "Up #{id}", accountType: "TRANSACTIONAL", balance: { currencyCode: "AUD", value: "0.00" } }
      end
    end
end
