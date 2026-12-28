require "test_helper"

class Entry::PreviousSplitTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @account = accounts(:depository)
    @scope = @account.family.entries
    @own = categories(:food_and_drink)
    @source = create_transaction(amount: 400, name: "PG&E", date: 1.month.ago.to_date, account: @account, category: @own)
    @source.split!([
      { name: "PG&E", amount: 100, category_id: @own.id },
      { name: "Roommates", amount: 300, category_id: categories(:income).id, tag_ids: [ tags(:one).id ] }
    ])
  end

  test "scales the parts of the last split to the new amount" do
    rows = Entry::PreviousSplit.for(charge(387.43), scope: @scope).rows

    assert_equal [ 96.86.to_d, 290.57.to_d ], rows.pluck(:amount)
    assert_equal [ "pg&e", "Roommates" ], rows.pluck(:name)
    assert_equal [ @own.id, categories(:income).id ], rows.pluck(:category_id)
    assert_equal [ [], [ tags(:one).id ] ], rows.pluck(:tag_ids)
  end

  test "rows can be used to split the new charge" do
    entry = charge(100.01)
    entry.split!(Entry::PreviousSplit.for(entry, scope: @scope).rows)

    assert_equal entry.amount, entry.child_entries.sum(:amount)
  end

  test "matches on merchant when the name differs" do
    @source.entryable.update!(merchant: merchants(:netflix))
    entry = create_transaction(amount: 200, name: "WEB PAYMENT 991", account: @account, merchant: merchants(:netflix))

    assert_equal @source.date, Entry::PreviousSplit.for(entry, scope: @scope).date
  end

  test "a shared name doesn't match across merchants" do
    @source.entryable.update!(merchant: merchants(:netflix))
    entry = create_transaction(amount: 200, name: "PG&E", account: @account, merchant: merchants(:amazon))

    assert_nil Entry::PreviousSplit.for(entry, scope: @scope)
  end

  test "ignores other bills, the other direction and entries outside the scope" do
    assert_nil Entry::PreviousSplit.for(charge(200, name: "Water"), scope: @scope)
    assert_nil Entry::PreviousSplit.for(charge(-200), scope: @scope)
    assert_nil Entry::PreviousSplit.for(charge(200), scope: families(:empty).entries)
  end

  private
    def charge(amount, name: "pg&e")
      create_transaction(amount: amount, name: name, account: @account)
    end
end
