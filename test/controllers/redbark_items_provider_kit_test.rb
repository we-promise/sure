# frozen_string_literal: true

require "test_helper"

class RedbarkItemsProviderKitTest < ActionDispatch::IntegrationTest
  include ProviderItemsControllerTests

  private
    def provider_item
      @provider_item ||= redbark_items(:one)
    end
end
