# frozen_string_literal: true

require "test_helper"

class OpenBankingIoItem::LifecycleTest < ActiveSupport::TestCase
  include ProviderItemLifecycleTests, OpenBankingIoConnection

  test "needs one of the two private keys, and the post-quantum one alone is enough" do
    items = families(:dylan_family).open_banking_io_items

    assert_predicate items.create!(name: "Mine", api_key: "test-api-key", private_key_v3: "key"), :credentials_configured?
    assert_equal [ :private_key ], items.new(name: "Mine", api_key: "test-api-key").tap(&:validate).errors.attribute_names
  end

  private
    def provider_item
      @provider_item ||= create_open_banking_io_item.tap do |item|
        item.open_banking_io_accounts.create!(account_id: "lifecycle-1", name: "Everyday", currency: "DKK", account_type: "CACC")
      end
    end

    def other_provider_account
      @other_provider_account ||= lunchflow_accounts(:investment_account)
    end

    def selectable_accountable_type
      "Depository"
    end

    def provider_api_error
      @provider_api_error ||= Provider::OpenBankingIo::Error.new("open-banking.io is unavailable", :server_error)
    end

    def api_accounts_for(account_ids)
      account_ids.map { |id| open_banking_io_account_data(id) }
    end
end
