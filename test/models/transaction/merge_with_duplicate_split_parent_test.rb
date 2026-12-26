require "test_helper"

class Transaction::MergeWithDuplicateSplitParentTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @account = accounts(:depository)

    @pending_entry = create_transaction(
      account: @account,
      name: "Grocery Store Pending",
      date: 3.days.ago.to_date,
      amount: 100,
      currency: "USD",
      external_id: "sf_pending_split_merge_test",
      source: "simplefin"
    )
    @pending_entry.transaction.update!(extra: { "simplefin" => { "pending" => true } })

    @posted_entry = create_transaction(
      account: @account,
      name: "GROCERY STORE",
      date: 1.day.ago.to_date,
      amount: 115,
      currency: "USD",
      external_id: "sf_posted_split_merge_test",
      source: "simplefin"
    )

    @pending_entry.transaction.update!(
      extra: @pending_entry.transaction.extra.merge(
        "potential_posted_match" => {
          "entry_id"      => @posted_entry.id,
          "reason"        => "fuzzy_amount_match",
          "posted_amount" => "115.0",
          "confidence"    => "medium",
          "detected_at"   => Date.current.to_s,
          "dismissed"     => false
        }
      )
    )

    # Split the pending entry into two parts
    @pending_entry.split!([
      { name: "Groceries", amount: 70, category_id: categories(:food_and_drink).id },
      { name: "Household", amount: 30, category_id: nil }
    ])
    @pending_entry.reload
  end

  test "a split pending entry cannot be merged" do
    assert_no_difference "Entry.count" do
      refute @pending_entry.transaction.merge_with_duplicate!
    end
  end

  test "a split that lands after the first check still blocks the merge" do
    transaction = @pending_entry.transaction
    transaction.entry.stubs(:split_parent?).returns(false, true)

    assert_no_difference "Entry.count" do
      refute transaction.merge_with_duplicate!
    end
  end

  test "a part of a split cannot be merged on its own" do
    part = @pending_entry.child_entries.first.entryable
    part.update!(extra: part.extra.merge("potential_posted_match" => { "entry_id" => @posted_entry.id }))

    assert_no_difference "Entry.count" do
      refute part.merge_with_duplicate!
    end
  end
end
