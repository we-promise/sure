# frozen_string_literal: true

require "test_helper"

class OpenfeedItemsProviderKitTest < ActionDispatch::IntegrationTest
  include ProviderItemsControllerTests

  private
    def provider_item
      @provider_item ||= openfeed_items(:one)
    end
end
