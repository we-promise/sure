# frozen_string_literal: true

require "test_helper"

# A failure to list a provider's accounts is recorded in the debug log once,
# whichever account-selection or linking request hit it.
class ProviderItem::AccountFlowLoggingTest < ActiveSupport::TestCase
  setup do
    @item = lunchflow_items(:one)
    @flow = LunchflowItem::AccountFlow.new(family: @item.family, item: @item)
    @error = Provider::Lunchflow::LunchflowError.new("Lunch Flow is down", :server_error)
    LunchflowItem::AccountFlow.any_instance.stubs(:fetch_accounts).raises(@error)
    @account = @item.family.accounts.create!(name: "Existing", balance: 0, currency: "USD", accountable: Depository.new)
  end

  test "listing accounts to link logs one entry per failure" do
    assert_logged_once { assert_equal :api_error, @flow.select_accounts_result(accountable_type: "Depository").status }
    assert_logged_once { assert_equal :api_error, @flow.select_existing_account_result(account: @account).status }
  end

  test "an unexpected failure listing accounts logs one entry" do
    LunchflowItem::AccountFlow.any_instance.stubs(:fetch_accounts).raises(RuntimeError, "unexpected")

    assert_logged_once(error_class: "RuntimeError", error_message: "unexpected") { assert_equal :unexpected_error, @flow.select_accounts_result(accountable_type: "Depository").status }
  end

  test "linking accounts logs one entry per listing failure" do
    assert_logged_once { @flow.link_new_accounts_result(account_ids: [ "any" ], accountable_type: "Depository") }
    assert_logged_once { @flow.link_existing_account_result(account: @account, provider_account_id: "any") }
  end

  private
    def with_memory_cache
      original = Rails.cache
      Rails.cache = ActiveSupport::Cache::MemoryStore.new
      yield
    ensure
      Rails.cache = original
    end

    def assert_logged_once(error_class: @error.class.name, error_message: @error.message, &block)
      assert_difference("DebugLogEntry.count", 1) { with_memory_cache(&block) }

      entry = DebugLogEntry.order(:created_at).last
      assert_equal [ "provider_sync", "lunchflow", @item.family, @item.id, error_class ],
                   [ entry.category, entry.provider_key, entry.family, entry.metadata["lunchflow_item_id"], entry.metadata["error_class"] ]
      assert_equal error_message, entry.metadata["error"]
    end
end
