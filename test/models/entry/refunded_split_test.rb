require "test_helper"

class Entry::RefundedSplitTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:dylan_family)
    @clothing = @family.categories.create!(name: "Split clothing")
    @shoes = @family.categories.create!(name: "Split shoes")
    @purchase = create_transaction(account: accounts(:credit_card), name: "Zalando", amount: 200, date: 10.days.ago.to_date, category: @clothing)
    @refund = create_transaction(account: accounts(:depository), name: "Zalando refund", amount: -80, date: 2.days.ago.to_date)
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)
  end

  test "a refunded purchase splits by hand, its refund moving to the part chosen" do
    assert_not @purchase.transaction.splittable?
    assert @purchase.transaction.splittable_by_hand?

    assert @purchase.split_refunded_once!(two_parts, refund_parts: { @refund.entryable_id => 1 })

    shoes = @purchase.child_entries.find_by!(name: "Shoes")
    assert_equal shoes.entryable_id, @refund.transaction.reload.refund_as_inflow.outflow_transaction_id
    assert_equal @shoes.id, @refund.transaction.category_id
    assert @purchase.reload.excluded?
  end

  test "a refund can be unlinked while splitting" do
    @purchase.split_refunded_once!(two_parts, refund_parts: { @refund.entryable_id => "unlink" })

    assert_nil @refund.transaction.reload.refund_as_inflow
    assert @purchase.reload.split_parent?
    turned_down = [ @purchase.entryable_id, *@purchase.child_entries.pluck(:entryable_id) ]
    assert_equal turned_down.sort, RejectedRefund.where(inflow_transaction_id: @refund.entryable_id).pluck(:outflow_transaction_id).sort
  end

  test "parts may be negative once every refund is unlinked" do
    rows = [ { name: "Jacket", amount: 250 }, { name: "Voucher", amount: -50 } ]
    assert_raises(ActiveRecord::RecordInvalid) { @purchase.split_refunded_once!(rows, refund_parts: { @refund.entryable_id => 0 }) }

    assert @purchase.split_refunded_once!(rows, refund_parts: { @refund.entryable_id => "unlink" })
    assert_equal [ -50, 250 ], @purchase.child_entries.map { |part| part.amount.to_i }.sort
  end

  test "every refund needs a part, and a part must fit its refunds" do
    assert_raises(ActiveRecord::RecordInvalid) { @purchase.split_refunded_once!(two_parts, refund_parts: {}) }
    assert_not @purchase.reload.split_parent?

    error = assert_raises(ActiveRecord::RecordInvalid) do
      @purchase.split_refunded_once!(two_parts(shoes: 50), refund_parts: { @refund.entryable_id => 1 })
    end
    assert_match "Only $50.00 of this purchase is left to refund", error.message
    assert_not @purchase.reload.split_parent?
    assert_equal @purchase.entryable_id, @refund.transaction.reload.refund_as_inflow.outflow_transaction_id
  end

  test "other split paths still refuse a refunded purchase, and a linked refund is never split" do
    assert_not @purchase.split_once!(two_parts)
    assert_not @refund.transaction.splittable_by_hand?
    assert_not @refund.split_refunded_once!([ { name: "A", amount: -40 }, { name: "B", amount: -40 } ], refund_parts: {})
  end

  test "unsplitting moves the parts' refunds back to the purchase" do
    @purchase.split_refunded_once!(two_parts, refund_parts: { @refund.entryable_id => 1 })

    assert_raises(Entry::SplitPartRefundLinkedError) { @purchase.reload.unsplit_once! }
    assert @purchase.reload.unsplit_once!(keep_refunds: true)

    assert_equal @purchase.entryable_id, @refund.transaction.reload.refund_as_inflow.outflow_transaction_id
    assert_equal @clothing.id, @refund.transaction.category_id
    assert_not @purchase.reload.excluded?
  end

  test "editing a split moves the refunds to the new parts" do
    @purchase.split_refunded_once!(two_parts, refund_parts: { @refund.entryable_id => 1 })
    children = @purchase.reload.child_entries.in_split_order.to_a
    assert_equal({ @refund.entryable_id => 1 }, @purchase.refund_part_indexes(children))

    assert @purchase.resplit_refunded!(two_parts(shoes: 90), refund_parts: { @refund.entryable_id => 0 })

    clothes = @purchase.reload.child_entries.find_by!(name: "Clothes")
    assert_equal clothes.entryable_id, @refund.transaction.reload.refund_as_inflow.outflow_transaction_id
  end

  test "a refund unlinked while its split is edited keeps its part's category" do
    @purchase.split_refunded_once!(two_parts, refund_parts: { @refund.entryable_id => 1 })

    @purchase.resplit_refunded!(two_parts, refund_parts: { @refund.entryable_id => "unlink" })

    assert_equal [ @shoes, "refund" ], [ @refund.transaction.reload.category, @refund.transaction.kind ]
  end

  test "refunds in two currencies fit a part whichever was linked first" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @refund.date, rate: 1.0)
    [ 0, 1 ].each do |euro_position|
      purchase = create_transaction(account: accounts(:credit_card), name: "Order #{euro_position}", amount: 200, date: 10.days.ago.to_date)
      refunds = [ create_transaction(account: accounts(:depository), amount: -60, date: @refund.date) ]
      refunds.insert(euro_position, create_transaction(account: accounts(:depository), amount: -50, currency: "EUR", date: @refund.date))
      # Link ids set the order the links are read in.
      ids = Array.new(2) { SecureRandom.uuid }.sort
      refunds.zip(ids) { |refund, id| Refund.link!(refund: refund.transaction, purchase: purchase.transaction).update_columns(id: id) }

      parts = [ { name: "A", amount: 100 }, { name: "B", amount: 100 } ]
      assert purchase.split_refunded_once!(parts, refund_parts: refunds.to_h { |refund| [ refund.entryable_id, 0 ] })
      assert_equal 2, purchase.child_entries.find_by!(name: "A").transaction.refunds_as_outflow.confirmed.count
    end
  end

  test "a split part with a linked refund on it still refuses to unsplit" do
    income = create_transaction(account: accounts(:depository), name: "Deposit", amount: -100, date: 1.day.ago.to_date)
    income.split!([ { name: "Part A", amount: -60 }, { name: "Part B", amount: -40 } ])
    part = income.child_entries.find_by!(name: "Part A")
    other = create_transaction(account: accounts(:credit_card), name: "Other purchase", amount: 100, date: 5.days.ago.to_date)
    Refund.link!(refund: part.transaction, purchase: other.transaction)

    assert_raises(Entry::SplitPartRefundLinkedError) { income.unsplit_once!(keep_refunds: true) }
  end

  test "a refund that is excluded since it was linked still moves to a part" do
    @refund.update_columns(excluded: true)

    assert @purchase.split_refunded_once!(two_parts, refund_parts: { @refund.entryable_id => 1 })
    assert_equal @purchase.child_entries.find_by!(name: "Shoes").entryable_id, @refund.transaction.reload.refund_as_inflow.outflow_transaction_id
  end

  test "a refunded purchase can't be split into a part that isn't spending" do
    error = assert_raises(ActiveRecord::RecordInvalid) do
      @purchase.split_refunded_once!([ { name: "A", amount: 250 }, { name: "B", amount: -50 } ], refund_parts: { @refund.entryable_id => 0 })
    end
    assert_match "must be an amount spent", error.message
  end

  test "a refund in an account the user can only read can't be moved or unlinked" do
    sign_in_with_write_access_to(accounts(:credit_card))

    assert_not @purchase.transaction.splittable_by_hand?
    assert_not @purchase.split_refunded_once!(two_parts, refund_parts: { @refund.entryable_id => "unlink" })
    assert_equal @purchase.entryable_id, @refund.transaction.reload.refund_as_inflow.outflow_transaction_id
  end

  test "a split whose refunds the user can't write to can't be edited or removed" do
    @purchase.split_refunded_once!(two_parts, refund_parts: { @refund.entryable_id => 1 })
    sign_in_with_write_access_to(accounts(:credit_card))

    assert_raises(Entry::SplitPartRefundLinkedError) { @purchase.reload.unsplit_once!(keep_refunds: true) }
    assert_raises(Entry::SplitPartRefundLinkedError) do
      @purchase.resplit_refunded!(two_parts, refund_parts: { @refund.entryable_id => "unlink" })
    end
    assert @refund.transaction.reload.refund_as_inflow.present?
  end

  test "a suggestion in an account the user can't write to doesn't block a split's edit" do
    @purchase.split_refunded_once!(two_parts, refund_parts: { @refund.entryable_id => 1 })
    clothes = @purchase.child_entries.find_by!(name: "Clothes")
    suggested = create_transaction(account: accounts(:investment), name: "Suggested", amount: -20, date: 2.days.ago.to_date)
    Refund.create!(inflow_transaction: suggested.transaction, outflow_transaction: clothes.transaction, status: "pending")
    sign_in_with_write_access_to([ accounts(:credit_card), accounts(:depository) ])

    assert @purchase.reload.resplit_refunded!(two_parts, refund_parts: { @refund.entryable_id => 0 })
    assert_empty Refund.pending.where(inflow_transaction_id: suggested.entryable_id)
  end

  test "unsplitting keeps refunds above the purchase, which a negative part allows, and flags them" do
    purchase = create_transaction(account: accounts(:credit_card), name: "Mixed", amount: 200, date: 10.days.ago.to_date)
    big, _credit = purchase.split!([ { name: "Items", amount: 250 }, { name: "Voucher", amount: -50 } ])
    refund = create_transaction(account: accounts(:depository), name: "Mixed refund", amount: -230, date: 2.days.ago.to_date)
    Refund.link!(refund: refund.transaction, purchase: big.transaction)

    assert purchase.reload.unsplit_once!(keep_refunds: true)

    assert_equal purchase.entryable_id, refund.transaction.reload.refund_as_inflow.outflow_transaction_id
    assert purchase.transaction.reload.over_refunded?
  end

  test "the parts of a split refund with no purchase are refunds too" do
    @refund.transaction.update!(kind: "refund")

    parts = @refund.split!([ { name: "Shoes back", amount: -50 }, { name: "Shirt back", amount: -30 } ])

    assert parts.all? { |part| part.transaction.refund? }
  end

  test "unsplitting refuses to leave a refund on income" do
    income = create_transaction(account: accounts(:credit_card), name: "Settlement", amount: -100, date: 10.days.ago.to_date)
    item, _payout = income.split!([ { name: "Item", amount: 100 }, { name: "Payout", amount: -200 } ])
    refund = create_transaction(account: accounts(:depository), name: "Item refund", amount: -80, date: 2.days.ago.to_date)
    Refund.link!(refund: refund.transaction, purchase: item.transaction)

    assert_raises(ActiveRecord::RecordInvalid) { income.reload.unsplit_once!(keep_refunds: true) }

    assert_equal item.entryable_id, refund.transaction.reload.refund_as_inflow.outflow_transaction_id
  end

  test "unsplitting drops a part's pending suggestion instead of moving it" do
    @purchase.split_refunded_once!(two_parts, refund_parts: { @refund.entryable_id => 1 })
    suggested = create_transaction(account: accounts(:depository), amount: -20, date: 2.days.ago.to_date)
    part = @purchase.child_entries.find_by!(name: "Shoes")
    suggestion = Refund.create!(inflow_transaction: suggested.transaction, outflow_transaction: part.transaction, status: "pending")

    assert @purchase.unsplit_once!(keep_refunds: true)

    assert_not Refund.exists?(suggestion.id)
    assert_equal @purchase.entryable_id, @refund.transaction.reload.refund_as_inflow.outflow_transaction_id
  end

  test "a split locks the refund links after the transactions and before the entries" do
    locks = []
    ActiveSupport::Notifications.subscribed(->(*, payload) { locks << payload[:sql][/FROM "(\w+)"/, 1] if payload[:sql].include?("FOR UPDATE") }, "sql.active_record") do
      @purchase.split_refunded_once!(two_parts, refund_parts: { @refund.entryable_id => 1 })
    end

    assert_operator locks.index("transactions"), :<, locks.index("refunds")
    assert_operator locks.index("refunds"), :<, locks.index("entries")
  end

  test "unsplitting locks the parts' transfers before their transactions" do
    @purchase.split_refunded_once!(two_parts, refund_parts: { @refund.entryable_id => 1 })
    locks = []
    ActiveSupport::Notifications.subscribed(->(*, payload) { locks << payload[:sql][/FROM "(\w+)"/, 1] if payload[:sql].include?("FOR UPDATE") }, "sql.active_record") do
      @purchase.reload.unsplit_once!(keep_refunds: true)
    end

    assert_equal %w[transfers transactions], locks.first(2)
  end

  private
    def sign_in_with_write_access_to(accounts)
      Current.stubs(:user).returns(users(:family_member))
      Account.stubs(:writable_by).returns(Account.where(id: accounts))
    end

    def two_parts(shoes: 120)
      [
        { name: "Clothes", amount: 200 - shoes, category_id: @clothing.id },
        { name: "Shoes", amount: shoes, category_id: @shoes.id }
      ]
    end
end
