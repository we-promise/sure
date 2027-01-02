require "test_helper"
require Rails.root.join("test/support/saxo_test_helper").to_s

class SaxoItem::AccountFlowTest < ActiveSupport::TestCase
  include SaxoTestHelper
  setup do
    Setting.saxo_app_key = "test-key"
    Setting.saxo_app_secret = "test-secret"
    @family = families(:dylan_family)
    @item = @family.saxo_items.create!(refresh_token: "refresh")
    @pea = { "AccountId" => "1", "AccountKey" => "k1", "ClientKey" => "c", "Currency" => "EUR", "AccountSubType" => "PEA", "DisplayName" => "PEA" }
    @dollars = { "AccountId" => "2", "AccountKey" => "k2", "ClientKey" => "c", "Currency" => "USD", "AccountSubType" => "Normal", "DisplayName" => "USD" }
    Provider::Saxo.any_instance.stubs(:accounts).returns([ @pea, @dollars ])
    SaxoItem.any_instance.stubs(:sync_later)
    @flow = SaxoItem::AccountFlow.new(family: @family, item: @item)
    @euros = @family.accounts.create!(name: "Brokerage", currency: "EUR", balance: 0, accountable: Investment.new(subtype: "brokerage"))
  end

  teardown do
    Setting.saxo_app_key = nil
    Setting.saxo_app_secret = nil
  end

  test "an existing account is offered only the Saxo accounts in its currency" do
    result = @flow.select_existing_account_result(account: @euros)

    assert result.success?
    assert_equal [ "1" ], result.available_accounts.map { |account| account["id"] }
  end

  test "an existing account cannot be linked to a Saxo account in another currency" do
    result = @flow.link_existing_account_result(account: @euros, provider_account_id: "2")

    assert_equal :alert, result.flash_type
    assert_nil @euros.reload.account_providers.first
  end

  test "linking an account imports its whole history, even after an earlier link" do
    provider_account = @item.upsert_saxo_account!(@pea)
    provider_account.update!(history_synced_on: Date.yesterday)

    @flow.link_existing_account!(account: @euros, provider_account_id: "1")

    assert_equal @euros, provider_account.reload.account
    assert_nil provider_account.history_synced_on
  end

  test "new accounts take Saxo's subtype" do
    result = @flow.link_new_accounts!(account_ids: [ "1", "2" ], accountable_type: "Investment")

    assert_equal %w[brokerage pea], result.created_accounts.map { |account| account.investment.subtype }.sort
  end

  test "setup defaults a PEA to the PEA subtype and imports its whole history" do
    provider_account = @item.upsert_saxo_account!(@pea)
    provider_account.update!(history_synced_on: Date.yesterday)

    result = @flow.complete_setup!(account_types: { provider_account.id.to_s => "Investment" }, account_subtypes: {})

    assert_equal 1, result.created_count
    assert_equal "pea", provider_account.reload.account.investment.subtype
    assert_nil provider_account.history_synced_on
  end

  test "an account another connection of the family has linked is not offered again" do
    other = @family.saxo_items.create!(refresh_token: "other")
    link_saxo_account(other.upsert_saxo_account!(@pea))

    assert_equal [ "2" ], @flow.select_accounts_result(accountable_type: "Investment").available_accounts.map { |account| account["id"] }
    @flow.import_accounts_from_api
    assert_equal [ "2" ], @item.saxo_accounts.pluck(:account_id)
    assert_no_difference "AccountProvider.count" do
      @flow.link_new_accounts!(account_ids: [ "1" ], accountable_type: "Investment")
    end
  end

  test "an account Saxo no longer reports is withdrawn from setup and never linked" do
    withdrawn = @item.upsert_saxo_account!(@pea.merge("AccountId" => "9", "AccountKey" => "k9"))

    result = @flow.complete_setup!(account_types: { withdrawn.id.to_s => "Investment" }, account_subtypes: {})

    assert_equal 0, result.created_count
    assert_not SaxoAccount.exists?(withdrawn.id)
    assert_equal %w[1 2], @item.saxo_accounts.order(:account_id).pluck(:account_id)
  end
end
