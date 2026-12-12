# frozen_string_literal: true

require "test_helper"

class CoverflexItem::AccountFlowTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @item = @family.coverflex_items.create!(
      name: "Coverflex", email: "person@example.com",
      session_blob: { token: "access", refresh_token: "refresh" }.to_json
    )
    @flow = CoverflexItem::AccountFlow.new(family: @family, item: @item)
  end

  test "does not reuse or write cached account snapshots" do
    cache = ActiveSupport::Cache::MemoryStore.new
    Rails.stubs(:cache).returns(cache)
    key = CoverflexItem::AccountFlow.cache_key(@family, @item)
    cache.write(key, [])
    @item.coverflex_accounts.create!(account_id: "meal-pocket", name: "Meals", currency: "EUR", current_balance: 10)

    preload = @flow.preload_payload
    assert_equal [], cache.read(key)
    selection = @flow.select_accounts_result(accountable_type: "Depository")
    assert_equal [], cache.read(key)

    assert preload[:success]
    assert preload[:has_accounts]
    assert_not preload[:cached]
    assert_equal :success, selection.status
    assert_equal "meal-pocket", selection.available_accounts.sole[:id]
  end

  test "does not link a pocket marked missing while acquiring the new-account lock" do
    pocket = @item.coverflex_accounts.create!(
      account_id: "meal-pocket", name: "Meals", currency: "EUR", current_balance: 10
    )
    mark_missing_at_lock(pocket)

    result = @flow.link_new_accounts!(account_ids: [ "meal-pocket" ], accountable_type: "Depository")

    assert_empty result.created_accounts
    assert_empty @family.accounts
    assert pocket.reload.missing_from_provider?
  end

  test "does not link a pocket marked missing while acquiring the existing-account lock" do
    pocket = @item.coverflex_accounts.create!(
      account_id: "meal-pocket", name: "Meals", currency: "EUR", current_balance: 10
    )
    account = Account.create!(
      family: @family, name: "Meals", accountable: Depository.new(subtype: "checking"),
      balance: 0, currency: "EUR"
    )
    mark_missing_at_lock(pocket)

    assert_raises(ProviderItem::AccountFlow::AccountNotFoundError) do
      @flow.link_existing_account!(account: account, provider_account_id: "meal-pocket")
    end

    assert_empty account.account_providers
    assert pocket.reload.missing_from_provider?
  end

  private

    def mark_missing_at_lock(pocket)
      assert_equal "meal-pocket", @flow.select_accounts_result(accountable_type: "Depository").available_accounts.sole[:id]
      @item.coverflex_accounts.load
      original_lock = @item.method(:with_session_lock)
      @item.define_singleton_method(:with_session_lock) do |**options, &block|
        original_lock.call(**options) do
          CoverflexAccount.find(pocket.id).update_sync_metadata!("missing" => true)
          block.call
        end
      end
    end
end
