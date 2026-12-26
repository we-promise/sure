# frozen_string_literal: true

require "test_helper"

class UpItemsProviderKitTest < ActionDispatch::IntegrationTest
  include ProviderItemsControllerTests

  private
    def provider_item
      @provider_item ||= UpItem.create!(family: families(:dylan_family), name: "Test Up", access_token: "up-kit-token").tap do |item|
        item.up_accounts.create!(account_id: "up_kit_1", name: "Up Spending", currency: "AUD", account_type: "TRANSACTIONAL")
      end
    end
end
