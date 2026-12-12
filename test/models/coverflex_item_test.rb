# frozen_string_literal: true

require "test_helper"

class CoverflexItemTest < ActiveSupport::TestCase
  test "setup counts exclude missing unlinked pockets but retain linked pockets" do
    item = CoverflexItem.create!(
      family: families(:empty), name: "Coverflex", email: "person@example.com",
      session_blob: { token: "access", refresh_token: "refresh" }.to_json
    )
    missing = item.coverflex_accounts.create!(account_id: "missing", name: "Missing", currency: "EUR")
    missing.update_sync_metadata!("missing" => true)
    available = item.coverflex_accounts.create!(account_id: "available", name: "Available", currency: "EUR")
    linked = item.coverflex_accounts.create!(account_id: "linked", name: "Linked", currency: "EUR")
    linked.update_sync_metadata!("missing" => true)
    account = Account.create!(
      family: item.family, name: "Linked", accountable: Depository.new(subtype: "checking"),
      balance: 0, currency: "EUR"
    )
    AccountProvider.create!(account: account, provider: linked)
    CoverflexItem.any_instance.stubs(:import_latest_coverflex_data).returns(success: true)
    CoverflexItem.any_instance.stubs(:process_accounts).returns([])
    CoverflexItem.any_instance.stubs(:schedule_account_syncs).returns([])

    sync = Sync.create!(syncable: item)
    sync.perform

    assert sync.reload.completed?
    assert item.reload.pending_account_setup?
    assert_equal 2, item.total_accounts_count
    assert_equal 1, item.unlinked_accounts_count
    assert_equal [ 2, 1, 1 ], sync.sync_stats.values_at("total_accounts", "linked_accounts", "unlinked_accounts")

    available.update_sync_metadata!("missing" => true)
    sync = Sync.create!(syncable: item)
    sync.perform

    assert sync.reload.completed?
    assert_not item.reload.pending_account_setup?
    assert_equal 1, item.total_accounts_count
    assert_equal 0, item.unlinked_accounts_count
    assert_equal [ 1, 1, 0 ], sync.sync_stats.values_at("total_accounts", "linked_accounts", "unlinked_accounts")

    available.update_sync_metadata!("missing" => false)
    sync = Sync.create!(syncable: item)
    sync.perform

    assert sync.reload.completed?
    assert item.reload.pending_account_setup?
    assert_equal [ 2, 1, 1 ], sync.sync_stats.values_at("total_accounts", "linked_accounts", "unlinked_accounts")
  end

  test "broadcasts sync completion to linked accounts and family" do
    item = CoverflexItem.new
    account = mock("account")
    family = mock("family")
    item.stubs(:accounts).returns([ account ])
    item.stubs(:family).returns(family)
    account.expects(:broadcast_sync_complete)
    family.expects(:broadcast_sync_complete)

    item.broadcast_sync_complete
  end

  test "persists the history challenge and rotated tokens even when SCA is required" do
    item = CoverflexItem.create!(
      family: families(:empty), name: "Coverflex", email: "person@example.com",
      session_blob: { token: "old-access", refresh_token: "old-refresh" }.to_json
    )
    item.coverflex_accounts.create!(account_id: "meal-pocket", name: "Meals", currency: "EUR")
    rotated = { token: "new-access", refresh_token: "new-refresh" }.to_json
    pending = {
      token: "new-access", refresh_token: "new-refresh",
      history_challenge: { action: "movement_history", operation_id: "operation-1", expires_at: 10.minutes.from_now.to_i }
    }.to_json
    provider = mock("coverflex")
    item.stubs(:coverflex_provider).returns(provider)
    provider.expects(:history_verification_pending?).returns(false)
    provider.expects(:refresh_session!).returns(rotated)
    provider.expects(:request_history_authorization!).with(pocket_id: "meal-pocket").raises(Provider::Coverflex::HistoryVerificationRequiredError)
    provider.expects(:session_blob).returns(pending)

    item.request_history_authorization!

    assert_equal pending, item.reload.session_blob
  end

  test "persists rotated tokens before propagating a failed history request" do
    item = CoverflexItem.create!(
      family: families(:empty), name: "Coverflex", email: "person@example.com",
      session_blob: { token: "old-access", refresh_token: "old-refresh" }.to_json
    )
    item.coverflex_accounts.create!(account_id: "meal-pocket", name: "Meals", currency: "EUR")
    rotated = { token: "new-access", refresh_token: "new-refresh" }.to_json
    provider = mock("coverflex")
    item.stubs(:coverflex_provider).returns(provider)
    provider.expects(:history_verification_pending?).returns(false)
    provider.expects(:refresh_session!).returns(rotated)
    provider.expects(:request_history_authorization!).raises(Provider::Coverflex::TransientError)
    provider.expects(:session_blob).returns(rotated)

    assert_raises(Provider::Coverflex::TransientError) { item.request_history_authorization! }

    assert_equal rotated, item.reload.session_blob
  end

  test "persists rotated tokens when the history movement container is malformed" do
    item = CoverflexItem.create!(
      family: families(:empty), name: "Coverflex", email: "person@example.com",
      session_blob: { token: "old-access", refresh_token: "old-refresh" }.to_json
    )
    item.coverflex_accounts.create!(account_id: "meal-pocket", name: "Meals", currency: "EUR")
    provider = Provider::Coverflex.new(session_blob: item.session_blob)
    item.stubs(:coverflex_provider).returns(provider)
    renewal = stub(code: "200", body: { token: "new-access", refresh_token: "new-refresh" }.to_json)
    malformed = stub(code: "200", body: { movements: [] }.to_json)
    malformed.stubs(:[]).returns(nil)
    provider.expects(:request).with(:post, "/sessions/renew", body: {}, token: "old-refresh").returns(renewal)
    provider.expects(:request).with(
      :get, "/movements/history", params: { pocket_id: "meal-pocket", pagination: "no" },
      token: "new-access", sca_token: nil
    ).returns(malformed)

    assert_raises(Provider::Coverflex::MalformedResponseError) { item.request_history_authorization! }
    assert_equal "new-refresh", JSON.parse(item.reload.session_blob)["refresh_token"]
  end

  test "persists a cleared history challenge after rejecting an OTP" do
    item = CoverflexItem.create!(
      family: families(:empty), name: "Coverflex", email: "person@example.com",
      session_blob: {
        token: "access",
        history_challenge: { action: "movement_history", operation_id: "operation-1", expires_at: 10.minutes.from_now.to_i }
      }.to_json
    )
    cleared = { token: "access" }.to_json
    provider = mock("coverflex")
    item.stubs(:coverflex_provider).returns(provider)
    provider.expects(:refresh_session!).returns(item.session_blob)
    provider.expects(:verify_history_otp!).with(otp: "wrong-code").raises(Provider::Coverflex::HistoryVerificationError)
    provider.expects(:session_blob).returns(cleared)

    assert_raises(Provider::Coverflex::HistoryVerificationError) { item.verify_history_otp!("wrong-code") }

    assert_equal cleared, item.reload.session_blob
  end

  test "renews tokens before opening the history verification transaction" do
    item = CoverflexItem.create!(
      family: families(:empty), name: "Coverflex", email: "person@example.com",
      session_blob: {
        token: "access", refresh_token: "refresh",
        history_challenge: { action: "movement_history", operation_id: "operation-1", expires_at: 10.minutes.from_now.to_i }
      }.to_json
    )
    rotated = { token: "new-access", refresh_token: "new-refresh" }.to_json
    transaction_depth = ActiveRecord::Base.connection.open_transactions
    refresh_transaction_depth = nil
    verification_transaction_depth = nil
    verification_otp = nil
    provider = Object.new
    provider.define_singleton_method(:refresh_session!) do
      refresh_transaction_depth = ActiveRecord::Base.connection.open_transactions
      rotated
    end
    provider.define_singleton_method(:verify_history_otp!) do |otp:|
      verification_otp = otp
      verification_transaction_depth = ActiveRecord::Base.connection.open_transactions
    end
    provider.define_singleton_method(:session_blob) { rotated }
    item.stubs(:coverflex_provider).returns(provider)

    item.verify_history_otp!("123456")

    assert_equal "123456", verification_otp
    assert_equal transaction_depth, refresh_transaction_depth
    assert_equal transaction_depth + 1, verification_transaction_depth
    assert_equal rotated, item.reload.session_blob
  end

  test "preserves rotated tokens when history verification raises a transport error" do
    item = CoverflexItem.create!(
      family: families(:empty), name: "Coverflex", email: "person@example.com",
      session_blob: { token: "access", refresh_token: "refresh" }.to_json
    )
    rotated = { token: "new-access", refresh_token: "new-refresh" }.to_json
    provider = mock("coverflex")
    item.stubs(:coverflex_provider).returns(provider)
    provider.expects(:refresh_session!).returns(rotated)
    provider.expects(:verify_history_otp!).with(otp: "123456").raises(EOFError)
    provider.expects(:session_blob).returns(rotated)

    assert_raises(EOFError) { item.verify_history_otp!("123456") }

    assert_equal rotated, item.reload.session_blob
  end

  test "keeps a pending challenge when session renewal fails before history verification" do
    pending = {
      token: "access", refresh_token: "refresh",
      history_challenge: { action: "movement_history", operation_id: "operation-1", expires_at: 10.minutes.from_now.to_i }
    }.to_json
    item = CoverflexItem.create!(family: families(:empty), name: "Coverflex", email: "person@example.com", session_blob: pending)
    provider = mock("coverflex")
    item.stubs(:coverflex_provider).returns(provider)
    provider.expects(:refresh_session!).raises(Provider::Coverflex::TransientError)
    provider.expects(:verify_history_otp!).never
    provider.expects(:session_blob).returns(pending)

    assert_raises(Provider::Coverflex::TransientError) { item.verify_history_otp!("123456") }
    assert_equal pending, item.reload.session_blob
  end
end
