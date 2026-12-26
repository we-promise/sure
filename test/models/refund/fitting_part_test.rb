require "test_helper"

class Refund::FittingPartTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:dylan_family)
    @clothing = @family.categories.create!(name: "Fitting clothing")
    @purchase = create_transaction(account: accounts(:credit_card), name: "Order A", amount: 100, date: 10.days.ago.to_date, category: @clothing)
    @refund = create_transaction(account: accounts(:depository), name: "Store refund", amount: -150, date: 2.days.ago.to_date)
  end

  test "a refund larger than what's left offers the part that fits" do
    link = Refund.new(inflow_transaction: @refund.transaction, outflow_transaction: @purchase.transaction, status: "confirmed")

    assert_not link.valid?
    assert_equal Money.new(100, "USD"), link.fitting_amount
  end

  test "linking the part that fits splits the refund and links one part" do
    Refund.link_fitting_part!(refund: @refund.transaction, purchase: @purchase.transaction)

    assert @refund.reload.split_parent?
    linked = @refund.child_entries.find_by!(amount: -100)
    rest = @refund.child_entries.find_by!(amount: -50)
    assert_equal @purchase.transaction, linked.transaction.refund_as_inflow.outflow_transaction
    assert_equal @clothing, linked.transaction.category
    assert_nil rest.transaction.refund_as_inflow

    # The rest can go to another purchase.
    other = create_transaction(account: accounts(:credit_card), name: "Order B", amount: 60, date: 5.days.ago.to_date)
    Refund.link!(refund: rest.transaction, purchase: other.transaction)
    assert_equal other.transaction, rest.transaction.reload.refund_as_inflow.outflow_transaction
  end

  test "the rest of a refund can be linked in part again without nesting splits" do
    @refund.transaction.update!(tag_ids: [ tags(:one).id ], investment_activity_label: "Contribution")
    @refund.update!(notes: "Returned two orders")
    Refund.link_fitting_part!(refund: @refund.transaction, purchase: @purchase.transaction)
    rest = @refund.reload.child_entries.find_by!(amount: -50)
    small = create_transaction(account: accounts(:credit_card), name: "Order C", amount: 30, date: 5.days.ago.to_date)

    Refund.link_fitting_part!(refund: rest.transaction, purchase: small.transaction)

    parts = @refund.reload.child_entries.order(:amount).to_a
    assert_equal [ -100, -30, -20 ].sort, parts.map(&:amount).sort
    assert parts.none?(&:split_parent?)
    assert_equal small.transaction, rest.reload.transaction.refund_as_inflow.outflow_transaction
    leftover = parts.find { |part| part.amount == -20 }
    assert_equal [ tags(:one).id ], leftover.transaction.tag_ids
    assert_equal "Returned two orders", leftover.notes
    assert_equal "Contribution", leftover.transaction.investment_activity_label
  end

  test "nothing fits a purchase that is fully refunded, or a refund that fits whole" do
    first = create_transaction(account: accounts(:depository), name: "First refund", amount: -100, date: 3.days.ago.to_date)
    whole = Refund.new(inflow_transaction: first.transaction, outflow_transaction: @purchase.transaction, status: "confirmed")
    assert_nil whole.fitting_amount

    Refund.link!(refund: first.transaction, purchase: @purchase.transaction)
    assert_raises(ActiveRecord::RecordInvalid) { Refund.link_fitting_part!(refund: @refund.transaction, purchase: @purchase.transaction) }
    assert_not @refund.reload.split_parent?
  end

  test "a refund in another currency that comes to more than the purchase offers the part that fits" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @refund.date, rate: 1.1)
    @refund.update_columns(currency: "EUR", amount: -95)

    link = Refund.new(inflow_transaction: @refund.transaction, outflow_transaction: @purchase.transaction, status: "confirmed")
    assert link.valid?
    assert_equal Money.new(90.90, "EUR"), link.fitting_amount
  end

  test "the part that fits is rounded to what the amount column keeps" do
    ExchangeRate.create!(from_currency: "BTC", to_currency: "USD", date: @refund.date, rate: 90_000)
    @refund.update_columns(currency: "BTC", amount: BigDecimal("-0.01"))

    link = Refund.new(inflow_transaction: @refund.transaction, outflow_transaction: @purchase.transaction, status: "confirmed")
    assert_equal BigDecimal("0.0011"), link.fitting_amount.amount

    Refund.link_fitting_part!(refund: @refund.transaction, purchase: @purchase.transaction)
    assert_equal [ BigDecimal("-0.0089"), BigDecimal("-0.0011") ], @refund.reload.child_entries.order(:amount).pluck(:amount)
  end

  test "linking part of a split part locks the split's parent first" do
    part, = @refund.split!([ { name: "Part A", amount: -120 }, { name: "Part B", amount: -30 } ])
    locked = []
    Refund.stubs(:lock_legs).with { |*ids| locked << ids }

    Refund.link_fitting_part!(refund: part.transaction, purchase: @purchase.transaction)

    assert_equal [ @refund.entryable_id ], locked.first
  end

  test "no part is offered when the user can't see the purchase's other refunds" do
    hidden = create_transaction(account: accounts(:depository), name: "Hidden refund", amount: -20, date: 3.days.ago.to_date)
    Refund.link!(refund: hidden.transaction, purchase: @purchase.transaction)
    member = users(:family_member)
    Current.stubs(:user).returns(member)
    member.stubs(:accessible_accounts).returns(Account.where(id: accounts(:credit_card).id))

    link = Refund.new(inflow_transaction: @refund.transaction, outflow_transaction: @purchase.transaction, status: "confirmed")
    assert_nil link.fitting_amount
  end
end
