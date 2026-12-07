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
    key = CoverflexItem::AccountFlow.cache_key(@family, @item)
    Rails.cache.write(key, [])
    @item.coverflex_accounts.create!(account_id: "meal-pocket", name: "Meals", currency: "EUR", current_balance: 10)

    preload = @flow.preload_payload
    selection = @flow.select_accounts_result(accountable_type: "Depository")

    assert preload[:success]
    assert preload[:has_accounts]
    assert_not preload[:cached]
    assert_equal :success, selection.status
    assert_equal "meal-pocket", selection.available_accounts.sole[:id]
  ensure
    Rails.cache.delete(key) if key
  end
end
