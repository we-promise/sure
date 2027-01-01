# frozen_string_literal: true

require "test_helper"

class OpenBankingIoItem::AccountFlowTest < ActiveSupport::TestCase
  include OpenBankingIoConnection

  setup do
    @item = create_open_banking_io_item
    @flow = OpenBankingIoItem::AccountFlow.new(family: @item.family, item: @item)
    Provider::OpenBankingIo.any_instance.stubs(:get_accounts).returns([ open_banking_io_account_data("a1") ])
  end

  test "a skipped account is remembered and not offered for setup again" do
    skipped = @item.open_banking_io_accounts.create!(account_id: "a1", name: "Skipped", currency: "DKK")
    waiting = @item.open_banking_io_accounts.create!(account_id: "a2", name: "Waiting", currency: "DKK")

    @flow.complete_setup!(account_types: { skipped.id => "skip" }, account_subtypes: {})

    assert skipped.reload.ignored?
    assert_equal [ waiting ], @flow.unlinked_provider_accounts.to_a
  end

  test "a new account gets no opening balance of its own" do
    provider_account = @item.open_banking_io_accounts.create!(account_id: "a1", name: "Daily", currency: "DKK", current_balance: 100)

    @flow.complete_setup!(account_types: { provider_account.id => "Depository" }, account_subtypes: {})

    assert_empty provider_account.reload.account.valuations
  end

  test "account numbers never reach the cache, and a page does not wait for a retry" do
    Provider::OpenBankingIo.any_instance.expects(:get_accounts).with(max_wait: 0).returns([ open_banking_io_account_data("a1") ])
    original = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new

    assert_equal 1, @flow.select_accounts_result(accountable_type: "Depository").available_accounts.size
    assert_nil Rails.cache.read(OpenBankingIoItem::AccountFlow.cache_key(@item.family, @item))
  ensure
    Rails.cache = original
  end
end
