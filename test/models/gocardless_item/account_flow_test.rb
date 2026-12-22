require "test_helper"

class GocardlessItem::AccountFlowTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @item = @family.gocardless_items.create!(name: "Bank", secret_id: "id", secret_key: "key", requisition_id: "req")
    @cash = @item.gocardless_accounts.create!(account_id: "cash", name: "Current", currency: "GBP", current_balance: 42, account_type: "CACC")
    @card = @item.gocardless_accounts.create!(account_id: "card", name: "Card", currency: "GBP", current_balance: -12, account_type: "CARD")
    @flow = GocardlessItem::AccountFlow.new(family: @family, item: @item)
  end

  test "setup preserves cash and credit card balance conventions and avoids guessing a cash subtype" do
    @item.expects(:sync_later).once
    result = @flow.complete_setup!(account_types: { @cash.id => "Depository", @card.id => "CreditCard" }, account_subtypes: {})
    assert_equal 2, result.created_count
    assert_equal 42, @cash.reload.account.balance
    assert_equal 12, @card.reload.account.balance
    assert_nil @cash.account.accountable.subtype
    assert_equal CreditCard::DEFAULT_SUBTYPE, @card.account.accountable.subtype
  end

  test "account selection uses cached snapshots without another quota consuming bank request" do
    Provider::Gocardless.any_instance.expects(:get_account).never
    result = @flow.select_accounts_result(accountable_type: "Depository")
    assert result.success?
    assert_equal [ "cash" ], result.available_accounts.map { |data| data[:id] }
  end

  test "linking existing accounts uses upstream ids and cannot select another connection's account" do
    account = @family.accounts.create!(name: "Existing", balance: 0, currency: "GBP", accountable: Depository.new)
    @item.expects(:sync_later).once
    @flow.link_existing_account!(account: account, provider_account_id: "cash")
    assert_equal account, @cash.reload.account
    assert_equal "cash", @cash.gocardless_account_id

    assert_raises(ProviderItem::AccountFlow::AccountNotFoundError) do
      @flow.link_existing_account!(account: account, provider_account_id: "not-in-this-connection")
    end
  end

  test "setup cannot turn a known liability into an asset or create duplicate links" do
    result = @flow.complete_setup!(account_types: { @card.id => "Depository" }, account_subtypes: {})
    assert_equal 0, result.created_count
    assert_nil @card.reload.account_provider
    @flow.complete_setup!(account_types: { @card.id => "CreditCard" }, account_subtypes: {})
    assert_no_difference "Account.count" do
      @flow.complete_setup!(account_types: { @card.id => "CreditCard" }, account_subtypes: {})
    end
  end

  test "selection is scoped to the family and requires a choice with multiple banks" do
    other = @family.gocardless_items.create!(name: "Second bank", secret_id: "id", secret_key: "key", requisition_id: "req-2")
    assert_not GocardlessItem::AccountFlow.new(family: @family).selected?
    assert_equal other, GocardlessItem::AccountFlow.new(family: @family, item_id: other.id).item
    assert_not GocardlessItem::AccountFlow.new(family: families(:dylan_family), item_id: other.id).selected?
  end
end
