require "test_helper"

class UserTransferRefundTest < ActiveSupport::TestCase
  include EntriesTestHelper

  test "transfer_to_family! clears cross-family refund links in both directions" do
    user = users(:family_member)
    source_family = user.family
    other = source_family.users.where.not(id: user.id).first!
    new_family = Family.create!(name: "Transferred Family")

    # refund moving; purchase stays in old family
    purchase_account = source_family.accounts.create!(name: "P", currency: "USD", balance: 0, owner: other, accountable: Depository.new)
    refund_account = source_family.accounts.create!(name: "R", currency: "USD", balance: 0, owner: user, accountable: Depository.new)
    purchase = create_transaction(account: purchase_account, amount: 1000).transaction
    refund = create_transaction(account: refund_account, amount: -800).transaction
    refund.mark_as_refund!(purchase: purchase)

    user.transfer_to_family!(new_family, role: "member")

    assert refund.reload.standard?
    assert_nil refund.reload.refund_of_id
    assert_empty purchase.reload.purchase_refunds
    # The formerly blocked purchase can now be excluded / edited in its family.
    purchase.entry.update!(excluded: true)
    purchase.entry.update!(excluded: false)
    purchase.entry.update!(name: "Renamed purchase")
  end

  test "transfer_to_family! clears refunds on staying accounts pointing at moved purchases" do
    user = users(:family_member)
    source_family = user.family
    other = source_family.users.where.not(id: user.id).first!
    new_family = Family.create!(name: "Transferred Family 2")

    purchase_account = source_family.accounts.create!(name: "P2", currency: "USD", balance: 0, owner: user, accountable: Depository.new)
    refund_account = source_family.accounts.create!(name: "R2", currency: "USD", balance: 0, owner: other, accountable: Depository.new)
    purchase = create_transaction(account: purchase_account, amount: 1000).transaction
    refund = create_transaction(account: refund_account, amount: -800).transaction
    refund.mark_as_refund!(purchase: purchase)

    user.transfer_to_family!(new_family, role: "member")

    assert refund.reload.standard?
    assert_nil refund.reload.refund_of_id
    assert_empty purchase.reload.purchase_refunds
    # later saves no longer fail
    purchase.entry.update!(name: "Renamed purchase")
    refund.entry.update!(name: "Renamed refund")
  end

  test "transfer_to_family! keeps refunds linked when purchase and refund both move" do
    user = users(:family_member)
    source_family = user.family
    new_family = Family.create!(name: "Transferred Family 3")

    purchase_account = source_family.accounts.create!(name: "P3", currency: "USD", balance: 0, owner: user, accountable: Depository.new)
    refund_account = source_family.accounts.create!(name: "R3", currency: "USD", balance: 0, owner: user, accountable: Depository.new)
    purchase = create_transaction(account: purchase_account, amount: 1000).transaction
    refund = create_transaction(account: refund_account, amount: -800).transaction
    refund.mark_as_refund!(purchase: purchase)

    user.transfer_to_family!(new_family, role: "member")

    assert refund.reload.refund?
    assert_equal purchase.id, refund.reload.refund_of_id
  end
end
