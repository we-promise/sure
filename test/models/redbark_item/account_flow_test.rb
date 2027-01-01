# frozen_string_literal: true

require "test_helper"

class RedbarkItem::AccountFlowTest < ActiveSupport::TestCase
  setup do
    # The stubs in this file are on the v2 client, so pin the version here:
    # the tests must build it even when the boot ran with REDBARK_API_VERSION=v1.
    Rails.configuration.x.redbark.stubs(:api_version).returns("v2")
    @item = redbark_items(:one)
    @item.upsert_redbark_snapshot!({ "api_version" => "v2" })
    @savings = redbark_accounts(:savings_account)
    @flow = RedbarkItem::AccountFlow.new(family: @item.family, item: @item)
  end

  test "accounts on a brokerage connection are not offered, banking and unknown ones are" do
    Provider::Redbark::V2.any_instance.stubs(:list_connections).returns([
      { id: "conn_bank", category: "banking", institutionName: "Bank", institutionLogo: "https://example.com/bank.png" },
      { id: "conn_docs", category: "documents" },
      { id: "conn_broker", category: "brokerage" }
    ])
    Provider::Redbark::V2.any_instance.stubs(:list_accounts).returns([
      { id: "acc_bank", name: "Everyday", connectionId: "conn_bank", currency: "AUD" },
      { id: "acc_docs", name: "Statement", connectionId: "conn_docs", currency: "AUD" },
      { id: "acc_broker", name: "Shares", connectionId: "conn_broker", currency: "AUD" },
      { id: "acc_unknown", name: "Mystery", connectionId: "conn_missing", currency: "AUD" }
    ])

    offered = with_memory_cache do
      @flow.select_accounts_result(accountable_type: "Depository").available_accounts.map { |account| account[:id] }
    end

    assert_equal %w[acc_bank acc_docs acc_unknown], offered.sort
  end

  # Without connections the brokerage filter cannot tell which accounts to
  # leave out, so nothing is listed, and nothing is cached for the next request.
  test "a failed connections fetch lists no accounts, caches none and is logged" do
    Provider::Redbark::V2.any_instance.stubs(:list_connections).raises(Provider::Redbark::ServerError.new("connections down", :server_error))
    Provider::Redbark::V2.any_instance.stubs(:list_accounts).returns([ { id: "acc_broker", name: "Shares", connectionId: "conn_broker", currency: "AUD" } ])

    with_memory_cache do
      result = assert_difference("DebugLogEntry.count", 1) { @flow.select_accounts_result(accountable_type: "Depository") }

      assert_equal [ :api_error, I18n.t("provider_items.provider_errors.unavailable"), [] ], [ result.status, result.message, result.available_accounts ]
      assert_nil Rails.cache.read(RedbarkItem::AccountFlow.cache_key(@item.family, @item))
    end

    entry = DebugLogEntry.order(:created_at).last
    assert_equal [ "redbark", @item.family, @item.id, "Provider::Redbark::ServerError" ],
                 [ entry.provider_key, entry.family, entry.metadata["redbark_item_id"], entry.metadata["error_class"] ]
  end

  test "a failed connections fetch in setup imports nothing and logs one entry" do
    Provider::Redbark::V2.any_instance.stubs(:list_connections).raises(Provider::Redbark::ServerError.new("connections down", :server_error))
    Provider::Redbark::V2.any_instance.stubs(:list_accounts).returns([ { id: "acc_broker", name: "Shares", connectionId: "conn_broker", currency: "AUD" } ])

    message = assert_no_difference("RedbarkAccount.count") do
      assert_difference("DebugLogEntry.count", 1) { @flow.import_accounts_with_user_facing_error }
    end

    assert_equal "API error: #{I18n.t("provider_items.provider_errors.unavailable")}", message
  end

  test "a rejected API key while fetching connections still fails the listing" do
    Provider::Redbark::V2.any_instance.stubs(:list_connections).raises(Provider::Redbark::AuthenticationError.new("bad key", :unauthorized))
    Provider::Redbark::V2.any_instance.stubs(:list_accounts).returns([ { id: "acc_bank", name: "Everyday", connectionId: "conn_bank", currency: "AUD" } ])

    result = assert_difference("DebugLogEntry.count", 1) do
      with_memory_cache { @flow.select_accounts_result(accountable_type: "Depository") }
    end

    assert_equal [ :api_error, I18n.t("provider_items.provider_errors.unauthorized") ], [ result.status, result.message ]
    assert_equal "Provider::Redbark::AuthenticationError", DebugLogEntry.order(:created_at).last.metadata["error_class"]
  end

  test "an account imported in setup keeps its connection's institution" do
    Provider::Redbark::V2.any_instance.stubs(:list_connections).returns([
      { id: "conn_bank", category: "banking", status: "active", institutionName: "Bank", institutionLogo: "https://example.com/bank.png" }
    ])
    Provider::Redbark::V2.any_instance.stubs(:list_accounts).returns([
      { id: "acc_new", name: "Everyday", connectionId: "conn_bank", currency: "AUD", type: "transaction", provider: "fiskil" }
    ])

    assert_nil @flow.import_accounts_with_user_facing_error

    imported = @item.redbark_accounts.find_by!(redbark_account_id: "acc_new")
    assert_equal({ "name" => "Bank", "logo" => "https://example.com/bank.png" }, imported.institution_metadata)
    assert_equal [ "conn_bank", "active", "Everyday" ], [ imported.connection_id, imported.account_status, imported.name ]
  end

  test "a linked account is named as the import names it" do
    RedbarkItem.any_instance.stubs(:sync_later)
    Provider::Redbark::V2.any_instance.stubs(:list_connections).returns([])
    Provider::Redbark::V2.any_instance.stubs(:list_accounts).returns([
      { id: "acc_named", name: "Everyday", institutionName: "Bank", connectionId: "conn_bank", currency: "AUD" }
    ])

    with_memory_cache do
      @flow.link_new_accounts!(account_ids: [ "acc_named" ], accountable_type: "Depository")
    end

    assert_equal "Bank - Everyday", @item.redbark_accounts.find_by!(redbark_account_id: "acc_named").account.name
  end

  # A nameless account must reach the kit's blank-name guard, not be linked
  # under its institution alone.
  test "an account without a name is not linked, even with an institution" do
    RedbarkItem.any_instance.expects(:sync_later).never
    Provider::Redbark::V2.any_instance.stubs(:list_connections).returns([])
    Provider::Redbark::V2.any_instance.stubs(:list_accounts).returns([
      { id: "acc_nameless", name: "", institutionName: "Bank", connectionId: "conn_bank", currency: "AUD" }
    ])

    result = assert_no_difference([ "Account.count", "RedbarkAccount.count" ]) do
      with_memory_cache { @flow.link_new_accounts!(account_ids: [ "acc_nameless" ], accountable_type: "Depository") }
    end

    assert_equal [ "acc_nameless" ], result.invalid_account_ids
    assert_predicate RedbarkAccount.name_for({ name: nil, institutionName: "Bank" }), :blank?
    assert_equal "Bank - Everyday", RedbarkAccount.name_for({ name: "Everyday", institutionName: "Bank" })
    assert_equal "Everyday", RedbarkAccount.name_for({ name: "Everyday" })
  end

  test "skipping an account in setup remembers it, so it stops awaiting setup" do
    assert_includes @flow.unlinked_provider_accounts, @savings

    result = assert_no_difference("Account.count") do
      @flow.complete_setup!(account_types: { @savings.id.to_s => "skip" }, account_subtypes: {})
    end

    assert_equal 1, result.skipped_count
    assert @savings.reload.ignored?
    assert_not_includes @flow.unlinked_provider_accounts, @savings
  end

  test "setup saves the chosen sync start date on the linked account" do
    RedbarkItem.any_instance.stubs(:sync_later)
    start_date = 6.months.ago.to_date

    @flow.complete_setup!(account_types: { @savings.id.to_s => "Depository" }, account_subtypes: {},
                          account_extras: { @savings.id.to_s => { "sync_start_date" => start_date.to_s } })

    assert_equal start_date, @savings.reload.sync_start_date
    assert @savings.account_provider.present?
  end

  test "setup creates no account when the sync start date is out of range" do
    result = assert_no_difference([ "Account.count", "AccountProvider.count" ]) do
      @flow.complete_setup!(account_types: { @savings.id.to_s => "Depository" }, account_subtypes: {},
                            account_extras: { @savings.id.to_s => { "sync_start_date" => 8.years.ago.to_date.to_s } })
    end

    assert_equal 1, result.failed_count
    assert_nil @savings.reload.sync_start_date
  end

  test "only the sync start date is a setup extra, and only the api key is cache-sensitive" do
    assert_equal %i[sync_start_date], RedbarkItem::AccountFlow.setup_extra_fields
    assert_equal %i[api_key], RedbarkItem::AccountFlow.cache_sensitive_params
  end

  test "a rejected API key while fetching accounts in setup asks for new credentials" do
    Provider::Redbark::V2.any_instance.stubs(:list_connections).raises(Provider::Redbark::AuthenticationError.new("bad key", :unauthorized))

    message = @flow.import_accounts_with_user_facing_error

    assert_equal "API error: #{I18n.t("provider_items.provider_errors.unauthorized")}", message
    assert @item.reload.requires_update?
  end

  test "a server error while fetching accounts leaves the connection's status alone" do
    Provider::Redbark::V2.any_instance.stubs(:list_connections).raises(Provider::Redbark::ServerError.new("connections down", :server_error))

    @flow.import_accounts_with_user_facing_error

    assert_not @item.reload.requires_update?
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
