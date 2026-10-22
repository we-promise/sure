require "test_helper"
require Rails.root.join("test/support/saxo_test_helper").to_s

class SaxoItem::SyncerTest < ActiveSupport::TestCase
  include SaxoTestHelper
  test "history validation details reach the sync diagnostic" do
    item = families(:dylan_family).saxo_items.create!
    provider_account = item.saxo_accounts.create!(account_id: "123", name: "Saxo", currency: "EUR")
    link_saxo_account(provider_account)
    diagnostic = { account_provider_id: provider_account.account_provider.id, stage: "history", location: "transaction", asset_type: "Fund", uic_present: true, currency_valid: false }
    error = Provider::Saxo::Error.new("Saxo instrument type is not supported", diagnostic: diagnostic)
    SaxoItem::Importer.any_instance.stubs(:import).raises(error)
    syncer = SaxoItem::Syncer.new(item)
    syncer.stubs(:collect_health_stats)

    assert_difference "DebugLogEntry.count", 1 do
      assert_raises(Provider::Saxo::Error) { syncer.perform_sync(Object.new) }
    end

    entry = DebugLogEntry.order(:created_at).last
    assert_equal provider_account.account_provider, entry.account_provider
    assert_equal item.family, entry.family
    assert_equal "saxo", entry.provider_key
    assert_equal diagnostic.stringify_keys.merge("saxo_item_id" => item.id), entry.metadata
  end

  test "an authorization failure leaves a session stored by a reconnect in place" do
    item = families(:dylan_family).saxo_items.create!(access_token: "new", refresh_token: "new", status: :good)
    SaxoItem::Importer.any_instance.stubs(:import).raises(Provider::Saxo::AuthenticationError, "Saxo authorization expired; reconnect")
    syncer = SaxoItem::Syncer.new(item)
    syncer.stubs(:collect_health_stats)

    assert_raises(Provider::Saxo::AuthenticationError) { syncer.perform_sync(Object.new) }
    assert item.reload.good?
  end

  test "imports of one connection hold its import lock" do
    item = families(:dylan_family).saxo_items.create!
    held = nil
    SaxoItem::Importer.any_instance.stubs(:import).with do
      held = ActiveRecord::Base.connection.select_value(<<~SQL.squish)
        SELECT COUNT(*) FROM pg_locks WHERE locktype = 'advisory' AND classid = #{SaxoItem::IMPORT_LOCK_NAMESPACE}
          AND objid = (SELECT hashtext('#{item.id}')::oid) AND pid = pg_backend_pid()
      SQL
      true
    end
    syncer = SaxoItem::Syncer.new(item)
    syncer.stubs(:collect_setup_stats)
    syncer.stubs(:collect_transaction_stats)
    syncer.stubs(:collect_trades_stats)
    syncer.stubs(:collect_health_stats)

    syncer.perform_sync(Object.new)

    assert_equal 1, held
    assert_equal 0, ActiveRecord::Base.connection.select_value("SELECT COUNT(*) FROM pg_locks WHERE locktype = 'advisory' AND classid = #{SaxoItem::IMPORT_LOCK_NAMESPACE} AND pid = pg_backend_pid()")
  end
end
