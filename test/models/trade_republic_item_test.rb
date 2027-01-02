require "test_helper"

class TradeRepublicItemTest < ActiveSupport::TestCase
  include TradeRepublicSessionTestHelper, ActiveJob::TestHelper

  test "database enforces one account of each kind per item" do
    item = trade_republic_items(:configured_item)

    assert_raises ActiveRecord::RecordNotUnique do
      item.trade_republic_accounts.create!(
        kind: "portfolio",
        name: "Duplicate portfolio",
        currency: "EUR"
      )
    end
  end

  test "database enforces one active connection per family per brokerage account" do
    family = trade_republic_items(:configured_item).family
    family.trade_republic_items.create!(
      name: "Trade Republic", currency: "EUR", status: :good, session_blob: "a", brokerage_account_id: "DE1234"
    )

    assert_raises ActiveRecord::RecordNotUnique do
      family.trade_republic_items.create!(
        name: "Trade Republic", currency: "EUR", status: :good, session_blob: "b", brokerage_account_id: "DE1234"
      )
    end
  end

  test "a connection scheduled for deletion does not block reconnecting the same brokerage account" do
    family = trade_republic_items(:configured_item).family
    deleted = family.trade_republic_items.create!(
      name: "Trade Republic", currency: "EUR", status: :good, session_blob: "a", brokerage_account_id: "DE1234",
      scheduled_for_deletion: true
    )

    reconnected = family.trade_republic_items.create!(
      name: "Trade Republic", currency: "EUR", status: :good, session_blob: "b", brokerage_account_id: "DE1234"
    )

    assert_not_equal deleted.id, reconnected.id
  end

  test "syncable scope requires a stored session" do
    items = TradeRepublicItem.syncable

    assert_includes items, trade_republic_items(:configured_item)
    assert_not_includes items, trade_republic_items(:no_session_item)
  end

  test "syncable scope excludes reauthentication and pending login states" do
    item = trade_republic_items(:configured_item)
    item.update!(status: :requires_update)
    assert_not_includes TradeRepublicItem.syncable, item

    item.update!(status: :good, pending_login_state: "pending")
    assert_not_includes TradeRepublicItem.syncable, item
  end

  test "syncable scope excludes an ended session but keeps one without a known end" do
    item = trade_republic_items(:configured_item)
    item.update_columns(session_expires_at: 1.minute.ago)
    assert_not_includes TradeRepublicItem.syncable, item

    item.update_columns(session_expires_at: nil)
    assert_includes TradeRepublicItem.syncable, item

    item.update_columns(session_expires_at: 1.hour.from_now)
    assert_includes TradeRepublicItem.syncable, item
  end

  test "session_configured? reflects stored session" do
    assert_predicate trade_republic_items(:configured_item), :session_configured?
    assert_not_predicate trade_republic_items(:no_session_item), :session_configured?
  end

  test "credentials_configured? only needs the phone number" do
    assert_predicate trade_republic_items(:no_session_item), :credentials_configured?
  end

  test "a QR-authenticated item may be good without a phone number" do
    item = TradeRepublicItem.new(
      family: families(:dylan_family),
      name: "Trade Republic QR Connection",
      currency: "EUR",
      status: :good,
      session_blob: "qr-session"
    )

    assert_predicate item, :valid?
    assert_predicate item, :credentials_configured?
  end

  test "PIN is transient and is not a persisted attribute" do
    item = trade_republic_items(:configured_item)

    assert_not_includes TradeRepublicItem.column_names, "pin"
    item.pin = "1234"

    assert_nil item.reload.pin
  end

  test "sync_status_summary counts linked and unlinked accounts" do
    item = trade_republic_items(:configured_item)
    item.trade_republic_accounts.destroy_all

    assert_match(/discovered yet/i, item.sync_status_summary)
    assert_equal 0, item.total_accounts_count

    linked = item.trade_republic_accounts.create!(
      name: "Summary Linked",
      trade_republic_account_id: "DESUMM",
      currency: "EUR"
    )
    item.trade_republic_accounts.create!(
      kind: "cash",
      name: "Summary Unlinked",
      trade_republic_account_id: "DESUMM2",
      currency: "EUR"
    )
    family_account = item.family.accounts.create!(
      name: "Summary Linked Account",
      balance: 0,
      currency: "EUR",
      accountable: Investment.new
    )
    linked.ensure_account_provider!(family_account)
    linked.reload

    assert_match(/1 linked, 1 need setup/i, item.reload.sync_status_summary)
  end

  test "data_quality_summary dedupes portfolio and cash timeline events" do
    item = trade_republic_items(:configured_item)
    item.trade_republic_accounts.destroy_all

    shared = {
      "id" => "evt_shared",
      "eventType" => "CARD_TRANSACTION",
      "category" => "POC_CREATED",
      "status" => "EXECUTED"
    }
    cash_only = {
      "id" => "evt_cash_only",
      "eventType" => "PAYMENT_INBOUND",
      "category" => "PAYMENT_RECEIVED"
    }
    admin = {
      "id" => "evt_admin",
      "eventType" => "CARD_VERIFICATION",
      "title" => "Card verification"
    }
    legal_docs = {
      "id" => "evt_legal",
      "title" => "Legal documents",
      "subtitle" => "Accepted"
    }
    order_created = {
      "id" => "evt_order_created",
      "eventType" => "TRADING_ORDER_CREATED",
      "title" => "SanDisk",
      "subtitle" => "Limit buy created"
    }
    mapping_gap = {
      "id" => "evt_gap",
      "eventType" => "BRAND_NEW_MAPPING_GAP",
      "title" => "Mystery"
    }

    item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio",
      trade_republic_account_id: "DE-DQ-P",
      currency: "EUR",
      raw_timeline_payload: [ shared, admin, legal_docs, order_created, mapping_gap ]
    )
    item.trade_republic_accounts.create!(
      kind: "cash",
      name: "Cash",
      trade_republic_account_id: "DE-DQ-C",
      currency: "EUR",
      raw_timeline_payload: [ shared, cash_only, admin ]
    )

    summary = item.data_quality_summary

    assert_equal 6, summary[:events]
    assert_equal 1, summary[:unknown_events]
  end

  test "process_accounts processes portfolio before cash even when cash was created first" do
    item = trade_republic_items(:configured_item)
    item.trade_republic_accounts.destroy_all

    cash = item.trade_republic_accounts.create!(
      kind: "cash",
      name: "Cash First",
      trade_republic_account_id: "DE-ORD-C",
      currency: "EUR"
    )
    portfolio = item.trade_republic_accounts.create!(
      kind: "portfolio",
      name: "Portfolio Second",
      trade_republic_account_id: "DE-ORD-P",
      currency: "EUR"
    )

    cash_sure = item.family.accounts.create!(
      name: "TR Cash Order",
      balance: 0,
      cash_balance: 0,
      currency: "EUR",
      accountable: Depository.new
    )
    portfolio_sure = item.family.accounts.create!(
      name: "TR Portfolio Order",
      balance: 0,
      cash_balance: 0,
      currency: "EUR",
      accountable: Investment.new
    )
    cash.ensure_account_provider!(cash_sure)
    portfolio.ensure_account_provider!(portfolio_sure)

    processed_kinds = []
    fake_processor = Object.new
    fake_processor.define_singleton_method(:process) { true }
    TradeRepublicAccount::Processor.stubs(:new).with { |tr_account|
      processed_kinds << tr_account.kind
      true
    }.returns(fake_processor)

    item.process_accounts

    assert_equal %w[portfolio cash], processed_kinds
  end

  test "gives each connection its own device ID" do
    assert_not_equal trade_republic_items(:configured_item).device_id, trade_republic_items(:requires_update_item).device_id
  end

  test "a new connection logs in with its device ID right away" do
    item = TradeRepublicItem.create!(family: families(:dylan_family), phone_number: "+491700000000")

    assert item.device_id.present?
    Provider::TradeRepublicClient.expects(:new).with(has_entry(device_id: item.device_id))
    item.trade_republic_provider(pin: "1234")
  end

  test "a new session records when it expires and plans a sync before then" do
    item = trade_republic_items(:configured_item)
    expires_at = 23.hours.from_now.change(usec: 0)

    assert_enqueued_with job: TradeRepublicPreExpirySyncJob, at: expires_at - TradeRepublicPreExpirySyncJob::LEAD_TIME do
      item.update!(session_blob: trade_republic_session_blob(expires_at: expires_at))
    end
    assert_equal expires_at, item.reload.session_expires_at
  end

  test "a refreshed session with the same expiry plans no extra sync" do
    item = trade_republic_items(:configured_item)
    expires_at = 23.hours.from_now.change(usec: 0)
    item.update!(session_blob: trade_republic_session_blob(expires_at: expires_at))

    assert_no_enqueued_jobs only: TradeRepublicPreExpirySyncJob do
      item.update!(session_blob: trade_republic_session_blob(expires_at: expires_at).sub("session", "renewed"))
    end
  end

  test "an expired session needs a new login" do
    item = trade_republic_items(:configured_item)
    item.update!(session_blob: trade_republic_session_blob(expires_at: 1.minute.ago))

    assert item.good?
    assert item.session_expired?
    assert item.needs_login?
    assert_not item.ready_for_sync?
  end

  test "clearing the session forgets its expiry" do
    item = trade_republic_items(:configured_item)
    item.update!(session_blob: trade_republic_session_blob(expires_at: 5.hours.from_now))

    item.update!(session_blob: nil, status: :requires_update)

    assert_nil item.reload.session_expires_at
  end

  test "a new session of the main connection reaches its joint accounts" do
    parent = trade_republic_items(:configured_item)
    joint = parent.subject_items.create!(
      family: parent.family, name: "Joint", currency: "EUR", status: :requires_update,
      subject_id: "CUSTOMER-JOINT", session_blob: "old"
    )
    blob = trade_republic_session_blob(expires_at: 1.day.from_now)

    parent.update!(session_blob: blob)

    assert_equal blob, joint.reload.session_blob
    assert joint.good?
    assert_equal "CUSTOMER-JOINT", joint.subject_id
  end

  test "a joint account does not hand its session on" do
    parent = trade_republic_items(:configured_item)
    joint = parent.subject_items.create!(
      family: parent.family, name: "Joint", currency: "EUR", status: :good,
      subject_id: "CUSTOMER-JOINT", session_blob: parent.session_blob
    )

    assert_no_changes -> { parent.reload.session_blob } do
      joint.update!(session_blob: trade_republic_session_blob(expires_at: 1.day.from_now))
    end
  end

  test "a main connection that loses its session puts its joint accounts on hold" do
    parent = trade_republic_items(:configured_item)
    joint = parent.subject_items.create!(
      family: parent.family, name: "Joint", currency: "EUR", status: :good,
      subject_id: "CUSTOMER-JOINT", session_blob: parent.session_blob
    )

    parent.update!(session_blob: nil, status: :requires_update)

    assert joint.reload.requires_update?
    assert_nil joint.session_blob
  end

  test "the first sync connects the joint account and syncs it" do
    parent = trade_republic_items(:configured_item)
    provider = mock
    provider.expects(:joint_subject_ids).once.returns([ "CUSTOMER-JOINT" ])
    parent.stubs(:trade_republic_provider).returns(provider)
    parent.stubs(:has_completed_initial_setup?).returns(false)
    TradeRepublicItem.any_instance.expects(:sync_later).once

    2.times { parent.discover_joint_accounts }

    assert_equal "CUSTOMER-JOINT", parent.subject_items.sole.subject_id
  end

  test "a failed session asks for a new login unless it has been replaced" do
    item = trade_republic_items(:configured_item)
    failed = item.session_blob
    TradeRepublicItem.find(item.id).update!(session_blob: "renewed")

    item.require_login!(failed_session: failed)
    assert item.good?

    item.require_login!(failed_session: "renewed")
    assert item.reload.requires_update?
  end

  test "a login syncs the joint accounts with the main connection" do
    parent = trade_republic_items(:configured_item)
    parent.subject_items.create!(family: parent.family, name: "Joint", currency: "EUR", status: :good,
                                 subject_id: "CUSTOMER-JOINT", session_blob: parent.session_blob)

    assert_difference "Sync.where(syncable_type: 'TradeRepublicItem').count", 2 do
      parent.sync_after_login
    end
  end

  test "a login follows up on a joint sync that still runs on the old session" do
    parent = trade_republic_items(:configured_item)
    joint = parent.subject_items.create!(family: parent.family, name: "Joint", currency: "EUR", status: :good,
                                         subject_id: "CUSTOMER-JOINT", session_blob: parent.session_blob)
    running = joint.syncs.create!(status: "syncing")

    assert_no_difference -> { joint.syncs.count } do
      parent.sync_after_login
    end

    assert running.reload.full_resync_requested?
  end

  test "a joint account gets the session refreshed during the lookup" do
    parent = trade_republic_items(:configured_item)
    parent.update!(session_blob: trade_republic_session_blob(expires_at: 1.day.from_now))
    refreshed = JSON.generate(JSON.parse(parent.session_blob).merge("tr_session" => "refreshed"))
    stub_joint_lookup(parent) { |stored| stored.update!(session_blob: refreshed) }
    TradeRepublicItem.any_instance.stubs(:sync_later)

    parent.connect_joint_accounts!

    assert_equal refreshed, parent.subject_items.sole.session_blob
  end

  test "a joint account is connected when the expiry is first stored during the lookup" do
    parent = trade_republic_items(:configured_item)
    parent.update!(session_blob: trade_republic_session_blob(expires_at: 1.day.from_now))
    parent.update_column(:session_expires_at, nil)
    stub_joint_lookup(parent) { |stored| stored.save! }
    TradeRepublicItem.any_instance.stubs(:sync_later)

    parent.connect_joint_accounts!

    assert_equal 1, parent.subject_items.count
  end

  test "no joint account is connected when another login replaced the one looked up" do
    parent = trade_republic_items(:configured_item)
    parent.update!(session_blob: trade_republic_session_blob(expires_at: 1.day.from_now))
    stub_joint_lookup(parent) { |stored| stored.update!(session_blob: trade_republic_session_blob(expires_at: 2.days.from_now)) }

    assert_raises(Provider::TradeRepublicClient::AuthenticationRequired) { parent.connect_joint_accounts! }
    assert_empty parent.subject_items.reload
  end

  test "no joint account is connected to a connection removed during the lookup" do
    parent = trade_republic_items(:configured_item)
    stub_joint_lookup(parent) { |stored| stored.update!(scheduled_for_deletion: true) }

    assert_empty parent.connect_joint_accounts!
    assert_empty parent.subject_items.reload
  end

  test "a subject listed twice gets one joint account" do
    parent = trade_republic_items(:configured_item)
    parent.update!(session_blob: trade_republic_session_blob(expires_at: 1.day.from_now))
    provider = mock
    provider.expects(:joint_subject_ids).returns([ "CUSTOMER-JOINT", "CUSTOMER-JOINT" ])
    parent.stubs(:trade_republic_provider).returns(provider)
    TradeRepublicItem.any_instance.stubs(:sync_later)

    parent.connect_joint_accounts!

    assert_equal 1, parent.subject_items.count
  end

  test "a session rejected during the joint account lookup asks for a new login" do
    parent = trade_republic_items(:configured_item)
    provider = mock
    provider.expects(:joint_subject_ids).raises(Provider::TradeRepublicClient::AuthenticationRequired, "rejected")
    parent.stubs(:trade_republic_provider).returns(provider)

    assert_raises(Provider::TradeRepublicClient::AuthenticationRequired) { parent.connect_joint_accounts! }
    assert parent.reload.requires_update?
  end

  test "no joint account is connected when the login ends during the lookup" do
    parent = trade_republic_items(:configured_item)
    provider = mock
    provider.expects(:joint_subject_ids).with { |_args| TradeRepublicItem.find(parent.id).update!(session_blob: nil, status: :requires_update) }
            .returns([ "CUSTOMER-JOINT" ])
    parent.stubs(:trade_republic_provider).returns(provider)

    assert_raises(Provider::TradeRepublicClient::AuthenticationRequired) { parent.connect_joint_accounts! }
    assert_empty parent.subject_items.reload
  end

  test "a failing joint account lookup does not raise" do
    parent = trade_republic_items(:configured_item)
    provider = mock
    provider.stubs(:joint_subject_ids).raises(Provider::TradeRepublicClient::ProviderUnavailable, "down")
    parent.stubs(:trade_republic_provider).returns(provider)
    parent.stubs(:has_completed_initial_setup?).returns(false)

    assert_nothing_raised { parent.discover_joint_accounts }
    assert_empty parent.subject_items
  end

  private

    def stub_joint_lookup(parent)
      provider = mock
      provider.expects(:joint_subject_ids).with do |_args|
        yield TradeRepublicItem.find(parent.id)
        true
      end.returns([ "CUSTOMER-JOINT" ])
      parent.stubs(:trade_republic_provider).returns(provider)
    end
end
