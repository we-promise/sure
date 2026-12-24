# frozen_string_literal: true

require "test_helper"

class AkahuItemsProviderKitTest < ActionDispatch::IntegrationTest
  include ProviderItemsControllerTests

  private
    def provider_item
      @provider_item ||= AkahuItem.create!(family: families(:dylan_family), name: "Test Akahu", app_token: "akahu-kit-app", user_token: "akahu-kit-user").tap do |item|
        item.akahu_accounts.create!(account_id: "acc_kit_1", name: "Akahu Everyday", currency: "NZD", account_type: "CHECKING")
      end
    end
end
