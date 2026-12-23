# frozen_string_literal: true

require "test_helper"

# The flow matches the provider's account ids against the column the provider
# account class declares. Lunch Flow stores its id in `account_id`; these tests
# declare another string column in its place, holding the id the API reports,
# so a flow that still reads `account_id` sees a different value.
class ProviderItem::AccountFlowTest < ActiveSupport::TestCase
  setup do
    @item = lunchflow_items(:one)
    @item.lunchflow_accounts.destroy_all
    @flow = LunchflowItem::AccountFlow.new(family: @item.family, item: @item)
    LunchflowAccount.stubs(:external_id_column).returns(:account_type)
  end

  test "accounts default to the account_id column" do
    LunchflowAccount.unstub(:external_id_column)

    assert_equal :account_id, LunchflowAccount.external_id_column
    assert_equal :account_id, MercuryAccount.external_id_column
  end

  test "selection leaves out an account already linked under the declared column" do
    linked = @item.lunchflow_accounts.create!(account_type: "api-linked", account_id: "stored-elsewhere", name: "Linked", currency: "USD")
    AccountProvider.create!(account: @item.family.accounts.create!(name: "Manual", balance: 0, currency: "USD", accountable: Depository.new), provider: linked)
    LunchflowItem::AccountFlow.any_instance.stubs(:fetch_accounts).returns(
      [ { id: "api-linked", name: "Linked", currency: "USD" }, { id: "api-free", name: "Free", currency: "USD" } ]
    )

    offered = with_memory_cache do
      @flow.select_accounts_result(accountable_type: "Depository").available_accounts.map { |account| account[:id] }
    end

    assert_equal [ "api-free" ], offered
  end

  test "setup recognises an unchanged account stored under the declared column" do
    payload = { "id" => "api-stored", "name" => "Stored", "currency" => "USD" }
    @item.lunchflow_accounts.create!(account_type: "api-stored", account_id: "stored-elsewhere", name: "Stored", currency: "USD", raw_payload: payload)
    LunchflowItem::AccountFlow.any_instance.stubs(:fetch_accounts).returns([ payload ])
    LunchflowItem::AccountFlow.any_instance.expects(:upsert_provider_account!).never

    assert_nil @flow.import_accounts_from_api
  end

  private
    def with_memory_cache
      original = Rails.cache
      Rails.cache = ActiveSupport::Cache::MemoryStore.new
      yield
    ensure
      Rails.cache = original
    end
end
