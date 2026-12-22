# frozen_string_literal: true

require "test_helper"
require_relative "../support/financekit_test_helper"

class ProviderConnectionStatusTest < ActiveSupport::TestCase
  include FinancekitTestHelper

  test "only the replacement FinanceKit device lists shared linked account IDs after activation" do
    financekit_setup
    account = @source.account
    enrollment = @enrollment.merge("enrollment_id" => SecureRandom.uuid, "replaces_connection_id" => @item.id)
    replacement = Financekit::Enrollment.create!(@user, enrollment).item
    FinancekitAccount.map!(replacement, @source_id,
      @mapping_input.except("booked_balance", "observed_at").merge(
        "action" => "link", "account_id" => account.id, "lineage_id" => @source.financekit_account_lineage_id))

    replacement.activate!

    statuses = ProviderConnectionStatus.for_family(@family, user: @user).index_by { |status| status[:id] }
    old_status = statuses.fetch(@item.id)
    new_status = statuses.fetch(replacement.id)
    assert_equal "revoked", old_status[:status]
    assert_empty old_status.dig(:accounts, :linked_account_ids)
    assert_equal "active", new_status[:status]
    assert_equal [ account.id ], new_status.dig(:accounts, :linked_account_ids)
    assert_equal 1, old_status.dig(:accounts, :linked_count)
    assert_equal 1, new_status.dig(:accounts, :linked_count)
  end

  test "legacy Plaid links are counted and returned without per-account queries" do
    provider = ProviderConnectionStatus::PROVIDERS.find { |entry| entry[:key] == "plaid" }
    item = plaid_items(:one)
    ActiveRecord::Associations::Preloader.new(records: [ item ], associations: { plaid_accounts: [ :account_provider, :account ] }).call
    account_id = accounts(:connected).id
    status = nil

    assert_no_queries do
      status = ProviderConnectionStatus.new(provider, item, { syncing: false }, Set[account_id]).to_h
    end

    assert_equal [ accounts(:connected).id ], status.dig(:accounts, :linked_account_ids)
    assert_equal 1, status.dig(:accounts, :linked_count)
    assert_equal 0, status.dig(:accounts, :unlinked_count)
  end

  test "legacy SimpleFIN links and modern links are deduplicated with modern precedence" do
    item = SimplefinItem.create!(family: families(:dylan_family), name: "SimpleFIN", access_url: "https://example.com/access")
    first = item.simplefin_accounts.create!(name: "Checking", account_id: "first", account_type: "checking", currency: "USD", current_balance: 100)
    second = item.simplefin_accounts.create!(name: "Savings", account_id: "second", account_type: "savings", currency: "USD", current_balance: 100)
    accounts(:depository).update_column(:simplefin_account_id, first.id)
    provider = ProviderConnectionStatus::PROVIDERS.find { |entry| entry[:key] == "simplefin" }
    ids = Set[accounts(:depository).id, accounts(:other_asset).id]
    status = ProviderConnectionStatus.new(provider, item.reload, {}, ids).to_h
    assert_equal [ accounts(:depository).id ], status.dig(:accounts, :linked_account_ids)
    assert_equal 1, status.dig(:accounts, :linked_count)
    assert_equal 1, status.dig(:accounts, :unlinked_count)

    AccountProvider.create!(account: accounts(:other_asset), provider: first)
    accounts(:other_asset).update_column(:simplefin_account_id, second.id)
    status = ProviderConnectionStatus.new(provider, item.reload, {}, ids).to_h
    assert_equal [ accounts(:other_asset).id ], status.dig(:accounts, :linked_account_ids)
    assert_equal 2, status.dig(:accounts, :linked_count)
    assert_equal 0, status.dig(:accounts, :unlinked_count)
  end

  test "provider registry covers syncable family provider item associations" do
    expected_registry = Family.reflect_on_all_associations(:has_many).filter_map do |association|
      next unless association.name.to_s.end_with?("_items")
      next unless association.klass.included_modules.include?(Syncable)

      { association: association.name, type: association.klass.name }
    end

    registered_registry = ProviderConnectionStatus::PROVIDERS.map do |provider|
      { association: provider[:association], type: provider[:type] }
    end

    assert_equal expected_registry.sort_by { |entry| entry[:association].to_s },
                 registered_registry.sort_by { |entry| entry[:association].to_s }
  end

  test "status summary is computed without calling provider item summary" do
    provider = ProviderConnectionStatus::PROVIDERS.find { |entry| entry[:association] == :mercury_items }
    item = mercury_items(:one)
    completed_sync = item.syncs.create!(
      status: "completed",
      created_at: 1.hour.ago,
      completed_at: 1.hour.ago,
      sync_stats: {
        total_accounts: 2,
        linked_accounts: 1,
        unlinked_accounts: 1
      }
    )
    failed_sync = item.syncs.create!(
      status: "failed",
      created_at: Time.current,
      failed_at: Time.current,
      sync_stats: {
        total_accounts: 9,
        linked_accounts: 9,
        unlinked_accounts: 0
      }
    )

    item.expects(:sync_status_summary).never

    status = ProviderConnectionStatus.new(
      provider,
      item,
      latest_sync: failed_sync,
      latest_completed_sync: completed_sync,
      syncing: false
    ).to_h

    assert_equal "1 synced, 1 need setup", status.dig(:sync, :status_summary)
    assert_equal failed_sync.id, status.dig(:sync, :latest, :id)
  end

  test "account counts use provider account links instead of linked account fallback" do
    provider = ProviderConnectionStatus::PROVIDERS.find { |entry| entry[:association] == :mercury_items }
    item = mercury_items(:one)
    linked_provider_account = item.mercury_accounts.create!(
      account_id: "merc_acc_savings_2",
      name: "Mercury Savings",
      currency: "USD"
    )
    AccountProvider.create!(
      account: accounts(:other_asset),
      provider: linked_provider_account
    )

    item.association(:mercury_accounts).reset

    status = ProviderConnectionStatus.new(provider, item, syncing: false).to_h

    assert_equal 2, status.dig(:accounts, :total_count)
    assert_equal 1, status.dig(:accounts, :linked_count)
    assert_equal 1, status.dig(:accounts, :unlinked_count)
  end

  # From eToro's adapter declaration, with the counts its connection card shows.
  test "etoro provider status counts the connection's accounts without credential fields" do
    item = etoro_items(:configured_item)
    item.etoro_accounts.create!(name: "eToro copy", etoro_account_id: "etoro_status_copy", currency: "USD")
    etoro_accounts(:main_account).ensure_account_provider!(accounts(:investment))

    status = ProviderConnectionStatus.for_family(families(:dylan_family)).find { |entry| entry[:provider] == "etoro" && entry[:id] == item.id }

    assert_equal "EtoroItem", status[:provider_type]
    assert_equal({ total_count: item.total_accounts_count, linked_count: item.linked_accounts_count, unlinked_count: item.unlinked_accounts_count },
                 status[:accounts].except(:linked_account_ids))
    assert_equal [ 2, 1, 1 ], status[:accounts].values_at(:total_count, :linked_count, :unlinked_count)
    refute_includes status.keys, :api_key
    refute_includes status.keys, :user_key
  end

  test "kraken provider status is included without credential fields" do
    statuses = ProviderConnectionStatus.for_family(families(:dylan_family))
    kraken_status = statuses.find { |status| status[:provider] == "kraken" }

    assert kraken_status
    assert_equal "KrakenItem", kraken_status[:provider_type]
    refute_includes kraken_status.keys, :api_key
    refute_includes kraken_status.keys, :api_secret
    assert_equal true, kraken_status[:credentials_configured]
  end

  test "simplefin provider status does not require setup token after partial account sync" do
    family = families(:dylan_family)
    item = SimplefinItem.create!(
      family: family,
      name: "SimpleFIN",
      access_url: "https://example.com/access",
      status: :requires_update,
      pending_account_setup: true
    )
    completed_sync = item.syncs.create!(
      status: "completed",
      created_at: Time.current,
      completed_at: Time.current,
      sync_stats: {
        total_accounts: 18,
        linked_accounts: 17,
        unlinked_accounts: 1,
        error_buckets: { auth: 1 }
      }
    )
    provider = ProviderConnectionStatus::PROVIDERS.find { |entry| entry[:association] == :simplefin_items }

    item.expects(:syncs).never

    status = ProviderConnectionStatus.new(
      provider,
      item,
      latest_sync: completed_sync,
      latest_completed_sync: completed_sync,
      syncing: false
    ).to_h

    assert_equal "good", status[:status]
    assert_equal false, status[:requires_update]
    assert_equal true, status[:pending_account_setup]
    assert_equal "17 synced, 1 need setup", status.dig(:sync, :status_summary)
  end

  test "trade republic provider status requires an update once its session ended" do
    item = trade_republic_items(:configured_item)
    item.update_columns(status: "good", session_expires_at: 1.minute.ago)
    provider = ProviderConnectionStatus::PROVIDERS.find { |entry| entry[:association] == :trade_republic_items }

    status = ProviderConnectionStatus.new(provider, item, syncing: false).to_h

    assert_equal "requires_update", status[:status]
    assert_equal true, status[:requires_update]

    item.update_columns(session_expires_at: 1.hour.from_now)
    status = ProviderConnectionStatus.new(provider, item.reload, syncing: false).to_h

    assert_equal "good", status[:status]
    assert_equal false, status[:requires_update]
  end
end
