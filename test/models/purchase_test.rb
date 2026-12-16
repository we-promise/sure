require "test_helper"

class PurchaseTest < ActiveSupport::TestCase
  include EntriesTestHelper

  # Purchase.storable_amount checks values against an entry's amount column.
  test "purchase amount columns are sized like an entry's amount" do
    entry_amount = Entry.columns_hash["amount"]
    columns = Purchase.columns_hash.values_at("total", "shipping_cost") + PurchaseItem.columns_hash.values_at("quantity", "unit_price", "amount")

    columns.each do |column|
      assert_equal [ entry_amount.precision, entry_amount.scale ], [ column.precision, column.scale ], column.name
    end
  end

  test "an amount too large for its column is no amount" do
    assert_equal BigDecimal("999999999999999.9999"), Purchase.storable_amount(BigDecimal("999999999999999.9999"))
    assert_nil Purchase.storable_amount(BigDecimal("1000000000000000"))
    assert_nil Purchase.storable_amount(BigDecimal("-1000000000000000"))
    assert_nil Purchase.storable_amount(nil)
  end

  test "an amount that rounds past its column on save is no amount" do
    assert_nil Purchase.storable_amount(BigDecimal("999999999999999.99996"))
    assert_nil Purchase.storable_amount(BigDecimal("-999999999999999.99996"))
    assert_equal BigDecimal("999999999999999.99994"), Purchase.storable_amount(BigDecimal("999999999999999.99994"))
  end

  test "an unlinked purchase is visible only to its user" do
    purchase = purchases(:allegro_awaiting)

    assert_includes Purchase.visible_to(users(:family_admin)), purchase
    refute_includes Purchase.visible_to(users(:family_member)), purchase
  end

  test "a linked purchase is visible to users who can access the transaction's account" do
    purchase = linked_fixture_purchase

    assert_includes Purchase.visible_to(users(:family_member)), purchase
  end

  test "to_match lists purchases still waiting for a payment" do
    assert_includes Purchase.to_match, purchases(:allegro_awaiting)
    refute_includes Purchase.to_match, linked_fixture_purchase
  end

  test "dismissing marks a purchase waiting for its payment as never paid" do
    purchase = purchases(:allegro_awaiting)

    assert purchase.dismiss!
    assert purchase.reload.dismissed?
  end

  test "a purchase linked since it was loaded isn't dismissed" do
    stale = Purchase.find(purchases(:allegro_awaiting).id)
    Purchase.where(id: stale.id).update_all(status: "matched")

    assert_not stale.dismiss!
    assert stale.reload.matched?
  end

  test "payments found before a family transfer moved the purchase aren't recorded" do
    purchase = purchases(:allegro_awaiting)
    2.times { create_transaction(account: accounts(:depository), amount: purchase.total, currency: "USD", date: purchase.ordered_on, name: "Allegro") }
    stale = Purchase.find(purchase.id)
    assert_equal :ambiguous, Purchase::Matcher.new(stale).result.kind
    Purchase.where(id: purchase.id).update_all(family_id: families(:empty).id, match_candidate_entry_ids: [])

    yielded = false
    stale.with_match_lock { |result| yielded = true; stale.apply_match!(result) }

    assert_not yielded
    purchase.reload
    assert_equal "awaiting_payment", purchase.status
    assert_empty purchase.match_candidate_entry_ids
  end

  test "deleting the linked transaction reopens an email purchase" do
    purchase = linked_fixture_purchase

    purchase.linked_transaction.entry.destroy!

    purchase.reload
    assert_equal "awaiting_payment", purchase.status
    assert_nil purchase.transaction_id
    assert_nil purchase.matched_at
  end

  test "deleting the linked transaction deletes a receipt purchase with its scan" do
    scan = attach_receipt(create_transaction(account: accounts(:depository), amount: 50, name: "Corner Grocer"))

    assert_difference [ "Purchase.count", "ReceiptScan.count" ], -1 do
      scan.purchase.linked_transaction.entry.destroy!
    end
  end

  test "match window is 14 days for cash on delivery and 3 otherwise" do
    assert_equal 14, Purchase.new(payment_method: "cash_on_delivery").match_window_days
    assert_equal 3, Purchase.new(payment_method: "card").match_window_days
  end

  test "flag! appends a review reason without changing the status" do
    purchase = purchases(:allegro_awaiting)

    purchase.flag!(:items_mismatch, expected: "10.00")

    assert_equal "awaiting_payment", purchase.reload.status
    assert_equal [ { "reason" => "items_mismatch", "expected" => "10.00" } ], purchase.review_reasons
  end

  test "items are ordered by position" do
    purchase = purchases(:allegro_awaiting)
    purchase.items.create!(name: "B", amount: 1, position: 1)
    purchase.items.create!(name: "A", amount: 1, position: 0)

    assert_equal %w[A B], purchase.items.reload.map(&:name)
  end

  test "destroying the user destroys their purchases" do
    purchase = Purchase.create!(family: families(:dylan_family), user: users(:family_member), source: :email)

    users(:family_member).destroy!

    assert_not Purchase.exists?(purchase.id)
  end

  test "one forwarded email gives a user one purchase" do
    user = users(:family_admin)
    Purchase.create!(family: user.family, user:, source: :email, status: :processing, inbound_email_message_id: "<order-1@shop.test>")

    assert_raises(ActiveRecord::RecordNotUnique) do
      Purchase.create!(family: user.family, user:, source: :email, status: :processing, inbound_email_message_id: "<order-1@shop.test>")
    end
  end
end
