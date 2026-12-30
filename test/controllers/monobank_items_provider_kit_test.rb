# frozen_string_literal: true

require "test_helper"

class MonobankItemsProviderKitTest < ActionDispatch::IntegrationTest
  include ProviderItemsControllerTests

  private
    def provider_item
      @provider_item ||= MonobankItem.create!(family: families(:dylan_family), name: "Test Monobank", access_token: "mono-kit-token").tap do |item|
        item.monobank_accounts.create!(account_id: "mono_kit_1", name: "Black card", currency: "UAH", account_kind: "card", account_type: "black")
      end
    end
end
