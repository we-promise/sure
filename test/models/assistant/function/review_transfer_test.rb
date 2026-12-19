require "test_helper"

class Assistant::Function::ReviewTransferTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @function = Assistant::Function::ReviewTransfer.new(@user)
    @outflow = create_transaction(account: accounts(:depository), amount: 64).transaction
    @inflow = create_transaction(account: accounts(:other_asset), amount: -64).transaction
    @transfer = Transfer.create!(outflow_transaction: @outflow, inflow_transaction: @inflow, status: "pending")
  end

  test "confirms a pending transfer" do
    result = @function.call("transfer_id" => @transfer.id, "action" => "confirm")

    assert_equal true, result[:success]
    assert_equal "confirmed", result[:action]
    assert @transfer.reload.confirmed?
    assert_equal "funds_movement", @inflow.reload.kind
    assert_equal @outflow.reload.kind, result[:transfer][:outflow][:kind]
    assert_equal "funds_movement", result[:transfer][:inflow][:kind]
  end

  test "rejects a pending transfer and remembers the pairing" do
    result = assert_difference({ "Transfer.count" => -1, "RejectedTransfer.count" => 1 }) do
      @function.call("transfer_id" => @transfer.id, "action" => "reject")
    end

    assert_equal "rejected", result[:action]
    assert_nil @outflow.reload.transfer
    assert RejectedTransfer.exists?(outflow_transaction_id: @outflow.id, inflow_transaction_id: @inflow.id)
  end

  test "refuses a confirmed transfer" do
    @transfer.confirm!

    result = @function.call("transfer_id" => @transfer.id, "action" => "reject")

    assert_equal "not_pending", result[:error]
    assert Transfer.exists?(@transfer.id)
  end

  test "a review that lost a race to another review changes nothing" do
    # Loaded while pending, then confirmed by a concurrent request
    stale = Transfer.find(@transfer.id)
    @transfer.confirm!
    @function.stubs(:find_transfer).returns(stale)

    result = @function.call("transfer_id" => @transfer.id, "action" => "reject")

    assert_equal "not_pending", result[:error]
    assert Transfer.find(@transfer.id).confirmed?
  end

  test "refuses an unknown action" do
    result = @function.call("transfer_id" => @transfer.id, "action" => "delete")

    assert_equal "invalid_arguments", result[:error]
  end

  test "requires write access to both accounts" do
    # family_member has full control of the checking account but no share of other_asset
    result = Assistant::Function::ReviewTransfer.new(users(:family_member)).call("transfer_id" => @transfer.id, "action" => "confirm")

    assert_equal "not_found", result[:error]
    assert @transfer.reload.pending?
  end

  test "does not resolve another family's transfer" do
    result = Assistant::Function::ReviewTransfer.new(users(:josh)).call("transfer_id" => @transfer.id, "action" => "confirm")

    assert_equal "not_found", result[:error]
  end

  test "does not reject a transfer whose split fee part is a leg into an account the user can't write" do
    transfer, part_transfer = transfer_with_fee_part_into_member_asset(status: "pending")

    result = nil
    assert_no_difference [ "Transfer.count", "Entry.count" ] do
      result = @function.call("transfer_id" => transfer.id, "action" => "reject")
    end

    assert_equal "other_account_not_writable", result[:error]
    assert transfer.reload.pending?
    assert Transfer.exists?(part_transfer.id)
  end

  private
    # T1 with a 5 fee split 3/2, the 3 part a leg of a confirmed transfer (T2)
    # into another member's other asset. Removing T1 deletes the fee, its parts
    # and T2 with them.
    def transfer_with_fee_part_into_member_asset(status:)
      member_asset = accounts(:other_asset).tap { |account| account.update!(owner: users(:family_member)) }
      outflow = create_transaction(account: accounts(:depository), amount: 250)
      inflow = create_transaction(account: accounts(:credit_card), amount: -250)
      transfer = Transfer.create!(outflow_transaction: outflow.transaction, inflow_transaction: inflow.transaction, status: status)
      fee = create_transaction(account: accounts(:depository), amount: 5, name: "Transfer fee")
      fee.transaction.update!(transfer: transfer)
      part = fee.split!([ { name: "Fee part", amount: 3 }, { name: "Rest", amount: 2 } ]).first
      part.transaction.update!(kind: "funds_movement")
      asset_leg = create_transaction(account: member_asset, amount: -3, kind: "funds_movement")
      part_transfer = Transfer.create!(outflow_transaction: part.transaction, inflow_transaction: asset_leg.transaction, status: "confirmed")
      [ transfer, part_transfer ]
    end
end
