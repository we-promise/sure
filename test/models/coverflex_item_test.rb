# frozen_string_literal: true

require "test_helper"

class CoverflexItemTest < ActiveSupport::TestCase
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
    provider.expects(:verify_history_otp!).with(otp: "wrong-code").raises(Provider::Coverflex::HistoryVerificationError)
    provider.expects(:session_blob).returns(cleared)

    assert_raises(Provider::Coverflex::HistoryVerificationError) { item.verify_history_otp!("wrong-code") }

    assert_equal cleared, item.reload.session_blob
  end
end
