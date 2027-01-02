require "test_helper"

class Family::AutoRefundMatchableTest < ActiveSupport::TestCase
  include EntriesTestHelper, ActiveJob::TestHelper

  setup do
    @family = families(:dylan_family)
    @family.accounts.each { |account| account.entries.delete_all }
    @family.update!(refund_suggestions_enabled: true)
    @card = accounts(:credit_card)
    @checking = accounts(:depository)
    @merchant = @family.merchants.create!(name: "Zalando")
    @purchase = create_transaction(account: @card, name: "ZALANDO SE", amount: 80, date: 20.days.ago.to_date, merchant: @merchant)
    @refund = create_transaction(account: @checking, name: "Zalando SE", amount: -80, date: 3.days.ago.to_date, merchant: @merchant)
  end

  test "suggests a pending refund for a single matching purchase" do
    @family.auto_match_refunds!

    link = @refund.transaction.reload.refund_as_inflow
    assert link.pending?
    assert_equal @purchase.transaction, link.outflow_transaction
  end

  test "a refund marked by hand gets a suggestion too, and stays a refund when it is turned down" do
    @refund.transaction.update!(kind: "refund")

    @family.auto_match_refunds!
    link = @refund.transaction.reload.refund_as_inflow
    assert link.pending?

    link.reject!
    assert @refund.transaction.reload.refund?
  end

  test "a pending suggestion changes no total" do
    @family.auto_match_refunds!

    totals = Transaction::Search.new(@family).totals
    assert_equal 80, totals.expense_money.amount
    assert_equal 80, totals.income_money.amount
  end

  test "matches on the merchant when the names differ" do
    @refund.update!(name: "Credit memo")

    @family.auto_match_refunds!

    assert @refund.transaction.reload.refund_as_inflow&.pending?
  end

  test "suggests nothing when off, ambiguous, rejected, or the amounts differ" do
    @family.update_columns(refund_suggestions_enabled: false)
    @family.auto_match_refunds!
    assert_nil @refund.transaction.reload.refund_as_inflow

    @family.update_columns(refund_suggestions_enabled: true)
    twin = create_transaction(account: @card, name: "Zalando se", amount: 80, date: 10.days.ago.to_date, merchant: @merchant)
    @family.auto_match_refunds!
    assert_nil @refund.transaction.reload.refund_as_inflow

    twin.destroy!
    RejectedRefund.create!(inflow_transaction: @refund.transaction, outflow_transaction: @purchase.transaction)
    @family.auto_match_refunds!
    assert_nil @refund.transaction.reload.refund_as_inflow

    RejectedRefund.delete_all
    @refund.update!(amount: -79)
    @family.auto_match_refunds!
    assert_nil @refund.transaction.reload.refund_as_inflow
  end

  test "suggests nothing for a purchase older than the lookback or after the refund" do
    @purchase.update!(date: (Family::AutoRefundMatchable::LOOKBACK + 10.days).ago.to_date)
    @family.auto_match_refunds!
    assert_nil @refund.transaction.reload.refund_as_inflow

    @purchase.update!(date: 1.day.ago.to_date)
    @family.auto_match_refunds!
    assert_nil @refund.transaction.reload.refund_as_inflow
  end

  test "a suggestion that still matches survives the next run" do
    @family.auto_match_refunds!
    link = @refund.transaction.reload.refund_as_inflow

    @family.auto_match_refunds!

    assert_equal link, @refund.transaction.reload.refund_as_inflow
  end

  test "a suggestion that stopped matching is dropped on the next run" do
    @family.auto_match_refunds!
    @refund.update_columns(amount: -50)

    @family.auto_match_refunds!

    assert_nil @refund.transaction.reload.refund_as_inflow
  end

  test "a suggestion that got a rival purchase or refund is dropped on the next run" do
    [ [ @card, 80, 10 ], [ @checking, -80, 2 ] ].each do |account, amount, days_ago|
      @family.auto_match_refunds!
      assert @refund.transaction.reload.refund_as_inflow&.pending?

      rival = create_transaction(account: account, name: "Zalando SE", amount: amount, date: days_ago.days.ago.to_date, merchant: @merchant)
      @family.auto_match_refunds!(on_or_after: rival.date)

      assert_empty Refund.pending
      rival.destroy!
    end
  end

  test "a suggestion whose purchase moved out of the lookback is dropped on the next run" do
    @family.auto_match_refunds!
    @purchase.update_columns(date: 400.days.ago.to_date)

    @family.auto_match_refunds!

    assert_empty Refund.pending
  end

  test "suggests nothing when no member can write to both accounts" do
    @card.update!(owner: users(:family_member))
    [ @card, @checking ].each { |account| account.account_shares.delete_all }

    @family.auto_match_refunds!
    assert_empty Refund.pending

    @card.account_shares.create!(user: @checking.owner, permission: "full_control")
    @family.auto_match_refunds!
    assert @refund.transaction.reload.refund_as_inflow.pending?
  end

  test "a pair or setting that changed after the candidates were read makes no suggestion" do
    pair = [ @refund.entryable_id, @purchase.entryable_id ]
    @family.stubs(:refund_suggestion_pairs).returns([ pair ])

    @refund.transaction.update!(merchant: nil)
    @family.auto_match_refunds!
    assert_empty Refund.pending

    @refund.transaction.update!(merchant: @merchant)
    @family.stubs(:refund_suggestions_on?).returns(true, false)
    @family.auto_match_refunds!
    assert_empty Refund.pending
  end

  test "a run while suggestions are off removes one left behind" do
    @family.auto_match_refunds!
    stale_family = Family.find(@family.id)
    @family.update_columns(refund_suggestions_enabled: false)

    stale_family.auto_match_refunds!

    assert_empty Refund.pending
  end

  test "automatic transfer matching leaves a pair that got a refund suggestion meanwhile" do
    @purchase.update!(date: 4.days.ago.to_date)
    match = @family.transfer_match_candidates.first
    @family.auto_match_refunds!

    assert_nil @family.send(:find_or_create_transfer!, match)
    assert @refund.transaction.reload.refund_as_inflow.pending?
  end

  test "a suggestion gives way to a split, a transfer, or a link by hand" do
    @family.auto_match_refunds!
    assert @purchase.transaction.reload.splittable?

    @purchase.split_once!([ { name: "A", amount: 50 }, { name: "B", amount: 30 } ])
    assert_nil @refund.transaction.reload.refund_as_inflow

    other = create_transaction(account: @card, name: "Zalando SE", amount: 80, date: 15.days.ago.to_date, merchant: @merchant)
    @family.auto_match_refunds!
    assert @refund.transaction.reload.refund_as_inflow.pending?
    Refund.link!(refund: @refund.transaction, purchase: create_transaction(account: @card, name: "Other", amount: 90, date: 10.days.ago.to_date).transaction)
    assert @refund.transaction.reload.refund_as_inflow.confirmed?

    payment = create_transaction(account: @checking, name: "Zalando SE", amount: -80, date: 4.days.ago.to_date, merchant: @merchant)
    @family.auto_match_refunds!
    assert payment.transaction.reload.refund_as_inflow.pending?
    Transfer.create!(inflow_transaction: payment.transaction, outflow_transaction: other.transaction, status: "confirmed")
    assert_nil payment.transaction.reload.refund_as_inflow
  end

  test "a sync window still sees rival refunds from before it" do
    create_transaction(account: @checking, name: "Zalando SE", amount: -80, date: 15.days.ago.to_date, merchant: @merchant)

    @family.auto_match_refunds!(on_or_after: 5.days.ago.to_date)

    assert_nil @refund.transaction.reload.refund_as_inflow
  end

  test "linking a purchase by hand drops the suggestions it leaves no room for" do
    @family.auto_match_refunds!
    other = create_transaction(account: @checking, name: "Store credit", amount: -80, date: 2.days.ago.to_date)

    Refund.link!(refund: other.transaction, purchase: @purchase.transaction)

    assert_nil @refund.transaction.reload.refund_as_inflow
  end

  test "turning suggestions off removes the open ones and keeps confirmed links" do
    other_purchase = create_transaction(account: @card, name: "Shoes", amount: 40, date: 20.days.ago.to_date)
    other_refund = create_transaction(account: @checking, name: "Shoe refund", amount: -40, date: 2.days.ago.to_date)
    Refund.link!(refund: other_refund.transaction, purchase: other_purchase.transaction)
    @family.auto_match_refunds!

    @family.update!(refund_suggestions_enabled: false)

    assert_nil @refund.transaction.reload.refund_as_inflow
    assert other_refund.transaction.reload.refund_as_inflow.confirmed?
  end

  test "turning suggestions on looks through the history" do
    @family.update_columns(refund_suggestions_enabled: false)

    assert_enqueued_with(job: AutoMatchRefundsJob) { @family.update!(refund_suggestions_enabled: true) }
  end

  test "a refund suggestion replaces a pending transfer suggestion for the same pair" do
    @purchase.update!(date: 4.days.ago.to_date)
    @family.auto_match_transfers!
    assert @refund.transaction.reload.transfer.pending?

    @family.auto_match_refunds!
    assert @refund.transaction.reload.refund_as_inflow.pending?
    assert_nil @refund.transaction.transfer
    assert_empty @family.transaction_ids_with_transfer_candidates([ @refund.transaction ], user: users(:family_admin))
    # The dialog the user opens to match by hand still offers the pair.
    assert_equal [ @purchase.transaction.id ], @refund.transaction.transfer_match_candidates.map(&:outflow_transaction_id)
    assert_not RejectedTransfer.exists?(inflow_transaction_id: @refund.entryable_id)

    @family.auto_match_transfers!
    assert_nil @refund.transaction.reload.transfer, "the suggested refund holds its legs"
  end

  test "a merchant on one side only is no match" do
    [ @purchase, @refund ].each do |entry|
      entry.transaction.update!(merchant: nil)
      @family.auto_match_refunds!
      assert_nil @refund.transaction.reload.refund_as_inflow
      entry.transaction.update!(merchant: @merchant)
    end
  end

  test "a transfer suggested while the pair waits for its locks keeps it" do
    @purchase.update!(date: 4.days.ago.to_date)
    Transfer.create!(inflow_transaction: @refund.transaction, outflow_transaction: @purchase.transaction)
    @family.stubs(:displace_transfer_suggestions!).returns(true) # it wasn't visible yet

    assert_no_difference("Refund.count") { @family.auto_match_refunds! }
  end

  test "a name shared across two accounts stays a transfer suggestion" do
    [ @purchase, @refund ].each { |entry| entry.transaction.update!(merchant: nil) }
    @purchase.update!(date: 4.days.ago.to_date)

    [ [ "Overført ydelse 0001439978", "Overført ydelse 0001439951" ], [ "Online Transfer", "ONLINE TRANSFER" ], [ "Zalando SE", "Zalando SE" ] ].each do |out_name, in_name|
      @purchase.update!(name: out_name)
      @refund.update!(name: in_name)
      @family.auto_match_transfers!
      @family.auto_match_refunds!
      assert @refund.transaction.reload.transfer.pending?, out_name
      assert_nil @refund.transaction.refund_as_inflow, out_name
    end
  end

  test "a name shared within one account is enough" do
    purchase = create_transaction(account: @card, name: "Payment to Shoe shop", amount: 35, date: 6.days.ago.to_date)
    refund = create_transaction(account: @card, name: "PAYMENT TO SHOE SHOP", amount: -35, date: 2.days.ago.to_date)

    @family.auto_match_refunds!

    assert_equal purchase.transaction, refund.transaction.reload.refund_as_inflow.outflow_transaction
  end

  test "a suggestion whose sides no longer share a shop is dropped on the next run" do
    @family.auto_match_refunds!
    @refund.transaction.update!(merchant: nil)

    @family.auto_match_refunds!

    assert_nil @refund.transaction.reload.refund_as_inflow
  end

  test "a confirmed transfer or one the user added to is never replaced" do
    @purchase.update!(date: 4.days.ago.to_date)
    @family.auto_match_transfers!
    transfer = @refund.transaction.reload.transfer
    transfer.update!(notes: "Moved to pay the card")

    @family.auto_match_refunds!
    assert_equal transfer, @refund.transaction.reload.transfer
    assert_nil @refund.transaction.refund_as_inflow

    transfer.update!(notes: nil)
    transfer.confirm!
    @family.auto_match_refunds!
    assert @refund.transaction.reload.transfer.confirmed?
    assert_nil @refund.transaction.refund_as_inflow
  end

  test "a purchase or refund held by a transfer the user added to is no rival" do
    [ [ @card, 80 ], [ @checking, -80 ] ].each do |account, amount|
      rival = create_transaction(account: account, name: "Zalando", amount: amount, date: 10.days.ago.to_date, merchant: @merchant)
      other_leg = create_transaction(account: accounts(:investment), name: "Moved", amount: -amount, date: 10.days.ago.to_date)
      inflow, outflow = [ rival, other_leg ].sort_by(&:amount).map(&:transaction)
      transfer = Transfer.create!(inflow_transaction: inflow, outflow_transaction: outflow, status: "pending")

      @family.auto_match_refunds!
      assert_empty Refund.pending, "an untouched transfer suggestion leaves the rival in play"

      transfer.update!(notes: "Moved to pay the card")
      @family.auto_match_refunds!
      assert_equal @purchase.transaction, @refund.transaction.reload.refund_as_inflow&.outflow_transaction

      Refund.pending.destroy_all
      transfer.destroy!
      [ rival, other_leg ].each(&:destroy!)
    end
  end

  test "an account's sync only suggests pairs with a side in that account" do
    other = accounts(:investment)

    @family.auto_match_refunds!(account: other)
    assert_empty Refund.pending

    # A rival in another account still makes the pair ambiguous.
    rival = create_transaction(account: other, name: "Zalando", amount: 80, date: 10.days.ago.to_date, merchant: @merchant)
    @family.auto_match_refunds!(account: @card)
    assert_empty Refund.pending

    rival.destroy!
    [ @card, @checking ].each do |account|
      @family.auto_match_refunds!(account: account)
      assert @refund.transaction.reload.refund_as_inflow.pending?
      Refund.pending.destroy_all
    end
  end

  test "linking by hand removes a pending transfer suggestion, and a confirmed transfer still blocks" do
    @family.update!(refund_suggestions_enabled: false)
    @purchase.update!(date: 4.days.ago.to_date, name: "Something else")
    @family.auto_match_transfers!
    assert @refund.transaction.reload.transfer.pending?
    assert_nil @refund.transaction.refund_link_blocker(as: :refund)

    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)
    assert @refund.transaction.reload.refund_as_inflow.confirmed?
    assert_nil @refund.transaction.transfer

    other = create_transaction(account: @card, name: "Other", amount: 20, date: 3.days.ago.to_date)
    back = create_transaction(account: @checking, name: "Back", amount: -20, date: 2.days.ago.to_date)
    @family.auto_match_transfers!
    back.transaction.reload.transfer.confirm!
    assert_equal :transfer, back.transaction.reload.refund_link_blocker(as: :refund)
    assert_raises(ActiveRecord::RecordInvalid) { Refund.link!(refund: back.transaction, purchase: other.transaction) }
  end

  test "cleaning up suggestions keeps one confirmed since it was read" do
    @family.auto_match_refunds!
    stale = @refund.transaction.reload.refund_as_inflow
    Refund.find(stale.id).confirm!
    @family.stubs(:pending_refund_suggestions).returns(stub(find_each: nil).tap { |scope| scope.stubs(:find_each).yields(stale) })

    @family.clear_refund_suggestions!

    assert Refund.find_by(id: stale.id)&.confirmed?
  end

  test "confirming and rejecting a suggestion" do
    @family.auto_match_refunds!
    link = @refund.transaction.reload.refund_as_inflow

    link.reject!
    @family.auto_match_refunds!
    assert_nil @refund.transaction.reload.refund_as_inflow
    assert RejectedRefund.exists?(inflow_transaction_id: @refund.entryable_id, outflow_transaction_id: @purchase.entryable_id)
  end
end
