# frozen_string_literal: true

require "test_helper"

class AkahuItem::LifecycleTest < ActiveSupport::TestCase
  include ProviderItemLifecycleTests

  private
    def provider_item
      @provider_item ||= AkahuItem.create!(family: families(:dylan_family), name: "Test Akahu", app_token: "akahu-lifecycle-app", user_token: "akahu-lifecycle-user").tap do |item|
        item.akahu_accounts.create!(account_id: "acc_lifecycle_1", name: "Everyday", currency: "NZD", account_type: "CHECKING")
      end
    end

    def other_provider_account
      @other_provider_account ||= lunchflow_accounts(:investment_account)
    end

    def selectable_accountable_type
      "Depository"
    end

    def provider_api_error
      @provider_api_error ||= Provider::Akahu::AkahuError.new("Akahu is unavailable", :server_error)
    end

    def api_accounts_for(account_ids)
      account_ids.map do |id|
        AkahuItem::AccountFlow.with_kit_id({ _id: id, name: "Akahu #{id}", type: "CHECKING", balance: { currency: "NZD", current: 0 } })
      end
    end
end
