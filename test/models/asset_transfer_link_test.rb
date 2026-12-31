require "test_helper"

class AssetTransferLinkTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @out = movement(accounts(:investment), -2)
    @in = movement(accounts(:depository), 2)
  end

  test "offers all matching movements without confirming any" do
    alternative = movement(accounts(:credit_card), 2)
    assert_equal [ @in.id, alternative.id ].sort, AssetTransferLink.candidates_for(@out, user: @user).pluck(:id).sort
    assert_equal 0, AssetTransferLink.count
  end

  test "confirmation records one link and removes both legs from suggestions" do
    link = AssetTransferLink.confirm!(outgoing_entry: @out, incoming_entry: @in, user: @user)
    assert_equal @in, link.incoming_entry
    assert_empty AssetTransferLink.candidates_for(@out, user: @user)
    assert_raises(ActiveRecord::RecordInvalid) { AssetTransferLink.confirm!(outgoing_entry: @out, incoming_entry: @in, user: @user) }
  end

  test "does not confirm different quantities or accounts outside user access" do
    @in.entryable.update!(qty: 1)
    assert_raises(ActiveRecord::RecordInvalid) { AssetTransferLink.confirm!(outgoing_entry: @out, incoming_entry: @in, user: @user) }
    assert_empty AssetTransferLink.candidates_for(@out, user: users(:empty))
    assert_raises(ActiveRecord::RecordNotFound) { AssetTransferLink.confirm!(outgoing_entry: @out, incoming_entry: @in, user: users(:empty)) }
  end

  test "marks a confirmed link for review when a movement changes" do
    link = AssetTransferLink.confirm!(outgoing_entry: @out, incoming_entry: @in, user: @user)
    assert_not link.needs_review?
    @in.entryable.update!(qty: 1)
    assert link.needs_review?
  end

  test "a changed leg cannot be linked again in the opposite direction" do
    AssetTransferLink.confirm!(outgoing_entry: @out, incoming_entry: @in, user: @user)
    @in.entryable.update!(qty: -2)
    other = movement(accounts(:credit_card), 2)
    assert_raises(ActiveRecord::RecordInvalid) do
      AssetTransferLink.confirm!(outgoing_entry: @in, incoming_entry: other, user: @user)
    end
    assert_not AssetTransferLink.new(outgoing_entry: @in, incoming_entry: other).valid?
  end

  test "cash settled trades are not candidates and cannot be confirmed" do
    @in.update!(amount: 100)
    assert_empty AssetTransferLink.candidates_for(@out, user: @user)
    assert_raises(ActiveRecord::RecordInvalid) { AssetTransferLink.confirm!(outgoing_entry: @out, incoming_entry: @in, user: @user) }
  end

  test "does not expose or link a read only account in the same family" do
    member = users(:family_member)
    read_only = movement(accounts(:credit_card), -2)
    assert_empty AssetTransferLink.candidates_for(@in, user: member)
    assert_raises(ActiveRecord::RecordNotFound) do
      AssetTransferLink.confirm!(outgoing_entry: read_only, incoming_entry: @in, user: member)
    end
  end

  test "restore keeps a stale confirmation in review even if legs are now incompatible" do
    @in.entryable.update!(qty: 1)
    link = AssetTransferLink.restore!(outgoing_entry: @out, incoming_entry: @in, family: @user.family, stale: true)
    assert link.needs_review?
    assert_equal link, AssetTransferLink.restore!(outgoing_entry: @out, incoming_entry: @in, family: @user.family, stale: false)
    assert link.reload.needs_review?
  end

  test "restore validates fresh links and preserves existing confirmations" do
    @in.entryable.update!(qty: 1)
    assert_raises(ActiveRecord::RecordInvalid) do
      AssetTransferLink.restore!(outgoing_entry: @out, incoming_entry: @in, family: @user.family, stale: false)
    end
    @in.entryable.update!(qty: 2)
    link = AssetTransferLink.restore!(outgoing_entry: @out, incoming_entry: @in, family: @user.family, stale: false)
    assert_not link.needs_review?
    assert_equal link, AssetTransferLink.restore!(outgoing_entry: @out, incoming_entry: @in, family: @user.family, stale: true)
    assert_not link.reload.needs_review?
  end

  test "restore rejects wrong family, duplicate legs and malformed stale status" do
    assert_raises(ActiveRecord::RecordNotFound) do
      AssetTransferLink.restore!(outgoing_entry: @out, incoming_entry: @in, family: users(:empty).family, stale: true)
    end
    assert_raises(ArgumentError) do
      AssetTransferLink.restore!(outgoing_entry: @out, incoming_entry: @in, family: @user.family, stale: "false")
    end
    AssetTransferLink.restore!(outgoing_entry: @out, incoming_entry: @in, family: @user.family, stale: false)
    other = movement(accounts(:credit_card), 2)
    assert_raises(ActiveRecord::RecordInvalid) do
      AssetTransferLink.restore!(outgoing_entry: @out, incoming_entry: other, family: @user.family, stale: true)
    end
  end

  private
    def movement(account, qty)
      trade = Trade.create!(security: securities(:aapl), qty: qty, price: 1, currency: "USD", investment_activity_label: "Transfer")
      account.entries.create!(entryable: trade, name: "Asset transfer", amount: 0, currency: "USD", date: Date.current)
    end
end
