require "test_helper"

class Transaction::RefundableTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @purchase = create_transaction(amount: 1000, category: categories(:one))
    @credit = create_transaction(amount: -800, name: "Payment processor")
  end

  test "a partial refund preserves bank amounts and inherits the purchase category" do
    @credit.transaction.mark_as_refund!(purchase: @purchase.transaction)

    assert @credit.transaction.reload.refund?
    assert_equal @purchase.transaction.category, @credit.transaction.category
    assert_equal(-800, @credit.reload.amount)
    assert_equal 1000, @purchase.reload.amount
    assert_equal Money.new(200, "USD"), @purchase.transaction.purchase_net_cost_money
    assert @credit.transaction.locked?(:kind)
    assert @credit.transaction.locked?(:category_id)
    assert @credit.user_modified?
  end

  test "multiple refunds can settle a purchase without equal individual amounts" do
    @credit.transaction.mark_as_refund!(purchase: @purchase.transaction)
    create_transaction(amount: -200).transaction.mark_as_refund!(purchase: @purchase.transaction)

    assert_equal Money.new(0, "USD"), @purchase.transaction.purchase_net_cost_money
  end

  test "linked purchases must be unlinked before exclusion" do
    @credit.transaction.mark_as_refund!(purchase: @purchase.transaction)

    assert_not @purchase.update(excluded: true)
    assert_not @purchase.reload.excluded?
    assert @credit.transaction.update(category: categories(:food_and_drink))

    @credit.transaction.clear_refund!
    assert @purchase.update(excluded: true)
  end

  test "an uncategorized purchase preserves the refund category and enrichment eligibility" do
    @purchase.transaction.update!(category: nil)
    @credit.transaction.update!(category: categories(:food_and_drink))

    @credit.transaction.mark_as_refund!(purchase: @purchase.transaction)

    assert_equal categories(:food_and_drink), @credit.transaction.reload.category
    assert_not @credit.transaction.locked?(:category_id)
    @credit.transaction.enrich_attribute(:category_id, categories(:one).id, source: "plaid")
    assert_equal categories(:one), @credit.transaction.reload.category
  end

  test "clearing a refund preserves the explicit classification against provider enrichment" do
    @credit.transaction.mark_as_refund!
    @credit.transaction.clear_refund!
    @credit.transaction.enrich_attribute(:kind, "cc_payment", source: "plaid")

    assert @credit.transaction.reload.standard?
  end

  test "clearing a refund twice preserves the kind restored by the first clear" do
    @credit.transaction.update!(
      kind: "refund",
      extra: { "refund" => { "previous_kind" => "cc_payment" } }
    )

    @credit.transaction.clear_refund!
    assert @credit.transaction.reload.cc_payment?

    @credit.transaction.clear_refund!
    assert @credit.transaction.reload.cc_payment?, "a repeated clear must not fall back to standard"
  end

  test "refunds can be classified without a known purchase and cleared" do
    @credit.transaction.mark_as_refund!
    assert @credit.transaction.reload.refund?
    assert_nil @credit.transaction.refund_of

    @credit.transaction.clear_refund!
    assert @credit.transaction.reload.standard?
  end

  test "rejects outflows and cross family purchase links" do
    assert_raises(ActiveRecord::RecordInvalid) { @purchase.transaction.mark_as_refund! }
    other_account = families(:empty).accounts.create!(name: "Other", currency: "USD", balance: 1000, accountable: Depository.new)
    other = create_transaction(account: other_account, amount: 1000)
    assert_raises(ActiveRecord::RecordInvalid) do
      @credit.transaction.mark_as_refund!(purchase: other.transaction)
    end
    assert @credit.transaction.reload.standard?
  end

  test "foreign currency refund uses its own dated rate for purchase net cost" do
    @purchase.update!(date: Date.current - 3.days)
    @credit.update!(currency: "EUR", date: Date.current - 2.days)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @credit.date, rate: 1.1)
    @credit.transaction.mark_as_refund!(purchase: @purchase.transaction)

    assert_equal Money.new(120, "USD"), @purchase.transaction.purchase_net_cost_money
  end

  test "an unlinked refund can be split and unsplit" do
    @credit.transaction.mark_as_refund!
    @credit.split!([ { name: "Half", amount: -400 }, { name: "Half", amount: -400 } ])
    assert_equal 2, @credit.reload.child_entries.count

    @credit.unsplit!
    @credit.reload
    assert @credit.transaction.refund?
    assert_empty @credit.child_entries
  end

  test "linked refunds cannot silently become transfers or be split" do
    @credit.transaction.mark_as_refund!(purchase: @purchase.transaction)
    assert_not @credit.transaction.splittable?
    assert_not @purchase.transaction.splittable?
    assert_not @credit.transaction.update(kind: "funds_movement")
  end

  test "unpaired card payments can be corrected to refunds and restored" do
    credit = create_transaction(account: accounts(:credit_card), amount: -100, kind: "cc_payment")
    credit.transaction.mark_as_refund!(purchase: @purchase.transaction)
    assert credit.transaction.refund?
    credit.transaction.clear_refund!
    assert credit.transaction.reload.cc_payment?
  end

  test "pending transfer legs cannot be used as refund purchases" do
    inflow = create_transaction(account: accounts(:credit_card), amount: -1000)
    transfer = Transfer.create!(inflow_transaction: inflow.transaction,
      outflow_transaction: @purchase.transaction, status: "pending")

    assert_not @purchase.transaction.reload.refundable_purchase?
    error = assert_raises(ActiveRecord::RecordInvalid) do
      @credit.transaction.mark_as_refund!(purchase: @purchase.transaction)
    end
    assert_includes error.record.errors.details[:refund_of], { error: :invalid }
    assert_nil @credit.transaction.reload.refund_of_id
    assert @credit.transaction.standard?

    transfer.confirm!
    assert transfer.reload.confirmed?
  end

  test "deleting a purchase preserves the bank credit as an unlinked refund" do
    @credit.transaction.mark_as_refund!(purchase: @purchase.transaction)
    @purchase.destroy!
    assert @credit.transaction.reload.refund?
    assert_nil @credit.transaction.refund_of
    assert_equal(-800, @credit.reload.amount)
  end

  test "marked refunds are excluded from automatic transfer matching" do
    @credit.transaction.mark_as_refund!
    create_transaction(account: accounts(:credit_card), amount: 800)
    candidates = @credit.account.family.transfer_match_candidates(inflow_transaction_id: @credit.transaction.id)
    assert_empty candidates
  end

  test "linked purchases are excluded from same and cross currency transfer matching" do
    same_currency = create_transaction(account: accounts(:credit_card), amount: -1000)
    foreign_currency = create_transaction(account: accounts(:credit_card), amount: -900, currency: "EUR")
    ExchangeRate.find_or_initialize_by(from_currency: "USD", to_currency: "EUR", date: @purchase.date).update!(rate: 0.9)
    family = @purchase.account.family

    [ same_currency, foreign_currency ].each do |inflow|
      assert_equal 1, family.transfer_match_candidates(
        inflow_transaction_id: inflow.transaction.id, outflow_transaction_id: @purchase.transaction.id
      ).size
    end

    @credit.transaction.mark_as_refund!(purchase: @purchase.transaction)

    [ same_currency, foreign_currency ].each do |inflow|
      assert_empty family.transfer_match_candidates(
        inflow_transaction_id: inflow.transaction.id, outflow_transaction_id: @purchase.transaction.id
      )
    end
  end

  test "a refund larger than the purchase is rejected" do
    @credit.update!(amount: -1020)
    assert_raises(ActiveRecord::RecordInvalid) { @credit.transaction.mark_as_refund!(purchase: @purchase.transaction) }
    assert @credit.transaction.reload.standard?
  end

  test "caps total linked refunds at purchase amount" do
    # concern scenario: 300 refund against 240 purchase
    @purchase.update!(amount: 240)
    @credit.update!(amount: -300)
    assert_raises(ActiveRecord::RecordInvalid) { @credit.transaction.mark_as_refund!(purchase: @purchase.transaction) }

    @credit.reload.update!(amount: -150)
    @credit.transaction.mark_as_refund!(purchase: @purchase.transaction)

    second = create_transaction(amount: -150)
    assert_raises(ActiveRecord::RecordInvalid) { second.transaction.mark_as_refund!(purchase: @purchase.transaction) }
  end

  test "rechecks purchase amount and refund amount when either side is edited" do
    @purchase.update!(amount: 240)
    @credit.update!(amount: -150)
    @credit.transaction.mark_as_refund!(purchase: @purchase.transaction)

    assert_raises(ActiveRecord::RecordInvalid) { @purchase.update!(amount: 100) }
    assert_equal 240, @purchase.reload.amount

    assert_raises(ActiveRecord::RecordInvalid) { @credit.update!(amount: -300) }
    assert_equal(-150, @credit.reload.amount)

    # equality at the cap is allowed
    @purchase.update!(amount: 150)
    assert_equal 150, @purchase.reload.amount
  end

  test "manual refund classification is protected from provider enrichment" do
    @credit.transaction.mark_as_refund!(purchase: @purchase.transaction)
    @credit.transaction.enrich_attribute(:kind, "standard", source: "plaid")
    assert @credit.transaction.reload.refund?
  end

  test "rejects refunds dated before their purchase on create and date edits both directions" do
    purchase = create_transaction(amount: 1000, date: Date.current, name: "Purchase")
    original_purchase_date = purchase.date
    refund = create_transaction(amount: -500, date: Date.current, name: "Refund")

    # create linked while refund predates purchase
    refund.update!(date: purchase.date - 1.day)  # unlinked date edit ok
    assert_raises(ActiveRecord::RecordInvalid) { refund.transaction.mark_as_refund!(purchase: purchase.transaction) }

    refund.reload.update!(date: purchase.date + 1.day)
    refund.transaction.mark_as_refund!(purchase: purchase.transaction)

    # refund date edited backwards
    assert_raises(ActiveRecord::RecordInvalid) { refund.update!(date: purchase.date - 1.day) }
    assert_equal purchase.date + 1.day, refund.reload.date

    # purchase date edited past refund
    assert_raises(ActiveRecord::RecordInvalid) { purchase.update!(date: refund.date + 1.day) }
    assert_equal original_purchase_date, purchase.reload.date

    # purchase date earlier than purchase original but still <= refunds ok
    purchase.update!(date: refund.date - 1.day)
  end
end
