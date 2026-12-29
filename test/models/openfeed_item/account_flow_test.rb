# frozen_string_literal: true

require "test_helper"

class OpenfeedItem::AccountFlowTest < ActiveSupport::TestCase
  EVERYDAY = { "accountId" => "acc_everyday", "displayName" => "Everyday", "providerName" => "ANZ", "productCategory" => "TRANS_AND_SAVINGS_ACCOUNTS" }.freeze
  MORTGAGE = { "accountId" => "acc_loan", "displayName" => "Home Loan", "providerName" => "ANZ", "productCategory" => "RESIDENTIAL_MORTGAGES" }.freeze
  UNCATEGORISED = { "accountId" => "acc_other", "displayName" => "Something else", "providerName" => "ANZ" }.freeze

  setup do
    @item = openfeed_items(:one)
    @item.update!(OpenfeedTestHelper.keys)
    @everyday = openfeed_accounts(:everyday)
    @flow = OpenfeedItem::AccountFlow.new(family: @item.family)
    Provider::Openfeed.any_instance.stubs(:list_accounts).returns([ EVERYDAY, MORTGAGE, UNCATEGORISED ])
  end

  test "offers each account only as its own type" do
    assert_equal %w[acc_everyday acc_other], offered_ids("Depository")
    assert_equal %w[acc_other], offered_ids("CreditCard")
    assert_equal %w[acc_loan acc_other], offered_ids("Loan")
  end

  test "does not offer accounts already linked" do
    link(@everyday)

    assert_equal %w[acc_other], offered_ids("Depository")
  end

  test "linking an account creates it with openfeed's name and currency" do
    OpenfeedItem.any_instance.expects(:sync_later).once

    result = assert_difference("AccountProvider.count", 1) do
      @flow.link_new_accounts!(account_ids: [ "acc_everyday" ], accountable_type: "Depository")
    end

    account = result.created_accounts.sole
    assert_equal [ "Everyday", "AUD", "Depository" ], [ account.name, account.currency, account.accountable_type ]
    assert_equal account, @everyday.reload.account
    assert_equal EVERYDAY, @everyday.raw_payload
  end

  test "linking a mortgage creates a loan with the mortgage subtype" do
    OpenfeedItem.any_instance.stubs(:sync_later)

    @flow.link_new_accounts!(account_ids: [ "acc_loan" ], accountable_type: "Loan")

    assert_equal "mortgage", openfeed_accounts(:home_loan).account.loan.subtype
  end

  test "linking saves the chosen start date on the account" do
    OpenfeedItem.any_instance.stubs(:sync_later)
    start_date = 6.months.ago.to_date

    @flow.link_new_accounts!(account_ids: [ "acc_everyday" ], accountable_type: "Depository",
                             account_extras: { "acc_everyday" => { "sync_start_date" => start_date.to_s } })

    assert_equal start_date, @everyday.reload.sync_start_date
  end

  # An opening balance dated before the imported history would reset the balance part way through it
  test "a linked account gets no opening balance" do
    OpenfeedItem.any_instance.stubs(:sync_later)

    @flow.link_new_accounts!(account_ids: [ "acc_everyday" ], accountable_type: "Depository")

    assert_empty @everyday.account.entries
  end

  test "a connection that is not signed in asks for setup" do
    @item.update!(refresh_token: nil)
    assert_predicate select_accounts, :setup_required?

    @item.update!(refresh_token: "test-refresh", grant_id: nil)
    assert_predicate select_accounts, :setup_required?
  end

  test "asks which connection to use only when several are signed in" do
    second = @item.family.openfeed_items.create!(name: "openfeed", app_id: "a2", client_id: "app-a2")
    assert_equal @item, select_accounts.item

    second.update!(refresh_token: "test-refresh", grant_id: "g2")
    assert_equal :select_connection, select_accounts.status
    assert_equal second, select_accounts(item_id: second.id).item
  end

  test "never uses another family's connection" do
    @item.update!(family: families(:empty))

    assert_not OpenfeedItem::AccountFlow.new(family: families(:dylan_family), item_id: @item.id).selected?
  end

  test "asks openfeed for the accounts each time and caches none" do
    store = ActiveSupport::Cache::MemoryStore.new
    Rails.stubs(:cache).returns(store)
    assert_includes offered_ids("Depository"), "acc_other"
    assert_nil store.read(OpenfeedItem::AccountFlow.cache_key(@item.family, @item))

    Provider::Openfeed.any_instance.stubs(:list_accounts).returns([ EVERYDAY ])
    assert_equal %w[acc_everyday], offered_ids("Depository")
  end

  test "a sign-in that has ended marks the connection" do
    Provider::Openfeed.any_instance.stubs(:list_accounts).raises(Provider::Openfeed::AuthenticationError.new("sign-in ended", :unauthorized))

    assert_equal [ :api_error, I18n.t("openfeed_items.syncer.credentials_invalid") ], select_accounts.to_h.values_at(:status, :message)
    assert_predicate @item.reload, :requires_update?
  end

  test "a sign-in finished while the accounts were listed stays good" do
    Provider::Openfeed.any_instance.stubs(:list_accounts)
      .with { OpenfeedItem.find(@item.id).update!(access_token: "new-access") }
      .raises(Provider::Openfeed::GrantRequiredError.new("revoked", :grant_required))

    assert_equal :api_error, select_accounts.status
    assert_predicate @item.reload, :good?
  end

  test "a revoked grant tells the user to reconnect" do
    Provider::Openfeed.any_instance.stubs(:list_accounts).raises(Provider::Openfeed::GrantRequiredError.new("revoked", :grant_required))

    assert_equal I18n.t("openfeed_items.syncer.credentials_invalid"), select_accounts.message
  end

  test "used-up credits tell the user to add more" do
    Provider::Openfeed.any_instance.stubs(:list_accounts).raises(Provider::Openfeed::CreditsExhaustedError.new("openfeed answered 402", :credits_exhausted))

    assert_equal I18n.t("openfeed_items.syncer.credits_exhausted"), select_accounts.message
  end

  test "linking with used-up credits alerts with only openfeed's advice" do
    Provider::Openfeed.any_instance.stubs(:list_accounts).raises(Provider::Openfeed::CreditsExhaustedError.new("openfeed answered 402", :credits_exhausted))

    result = @flow.link_new_accounts_result(account_ids: [ "acc_everyday" ], accountable_type: "Depository")

    assert_equal "openfeed error: #{I18n.t("openfeed_items.syncer.credits_exhausted")}", result.message
  end

  test "a refusal the user cannot fix says to try again later" do
    Provider::Openfeed.any_instance.unstub(:list_accounts)
    Provider::Openfeed::Connection.stubs(:sleep)
    OpenfeedItem.any_instance.stubs(:fresh_access_token).returns("new")

    { 401 => { code: "unauthorized" }.to_json, 403 => "" }.each do |status, body|
      stub_request(:get, "#{Provider::Openfeed::API_URL}/v1/banking/accounts").to_return(status: status, body: body)

      assert_equal I18n.t("provider_items.provider_errors.unavailable"), select_accounts.message, status
      assert_predicate @item.reload, :good?
    end
  end

  test "an openfeed error is shown, not raised" do
    Provider::Openfeed.any_instance.stubs(:list_accounts).raises(Provider::Openfeed::Error.new("openfeed answered 500", :unexpected_response))

    result = select_accounts

    assert_predicate result, :provider_error?
    assert_equal I18n.t("provider_items.provider_errors.unavailable"), result.message
    assert_no_match(/openfeed answered 500/, result.message)
    assert_not @item.reload.requires_update?
  end

  test "skipping an account in setup remembers it, so it stops awaiting setup" do
    assert_includes @flow.unlinked_provider_accounts, @everyday

    assert_no_difference("Account.count") do
      @flow.complete_setup!(account_types: { @everyday.id.to_s => "skip" }, account_subtypes: {})
    end

    assert_predicate @everyday.reload, :ignored?
    assert_not_includes @flow.unlinked_provider_accounts, @everyday
  end

  test "an account skipped in setup can still be added later" do
    @everyday.update!(ignored: true)
    OpenfeedItem.any_instance.stubs(:sync_later)

    assert_includes offered_ids("Depository"), "acc_everyday"
    @flow.link_new_accounts!(account_ids: [ "acc_everyday" ], accountable_type: "Depository")

    assert_equal "Everyday", @everyday.reload.account.name
  end

  private
    def select_accounts(item_id: nil, accountable_type: "Depository")
      OpenfeedItem::AccountFlow.new(family: @item.family, item_id: item_id).select_accounts_result(accountable_type: accountable_type)
    end

    def offered_ids(accountable_type)
      select_accounts(accountable_type: accountable_type).available_accounts.map { |account| account["id"] }
    end

    def link(openfeed_account)
      account = @item.family.accounts.create!(name: "Linked", balance: 0, currency: "AUD", accountable: Depository.new)
      AccountProvider.create!(account: account, provider: openfeed_account)
    end
end
