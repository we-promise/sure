require "test_helper"

class ReimbursementTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:dylan_family)
    @account = accounts(:depository)
    @date = 400.days.ago.to_date
    @bill = create_transaction(account: @account, date: @date, amount: 900, name: "Group dinner", category: categories(:food_and_drink))
    @repayment = create_transaction(account: @account, date: @date, amount: -600, name: "Repayment", category: categories(:income))
  end

  test "group! splits the outflow into a kept and an excluded reimbursed part" do
    reimbursement = Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])

    kept, reimbursed = @bill.reload.child_entries.in_split_order.to_a
    category = Reimbursement.category_for(@family)

    assert @bill.excluded?
    assert_equal 300, kept.amount
    assert_equal categories(:food_and_drink), kept.transaction.category
    assert_not kept.excluded?
    assert_equal 600, reimbursed.amount
    assert_equal category, reimbursed.transaction.category
    assert reimbursed.excluded?
    assert_equal [ 600 ], reimbursement.outflow_members.map(&:share)
  end

  test "group! excludes the inflow and moves it to the locked Reimbursement category" do
    Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])

    @repayment.reload
    assert @repayment.excluded?
    assert_equal Reimbursement.category_for(@family), @repayment.transaction.category
    assert @repayment.transaction.locked?(:category_id)
    assert_equal categories(:income), @repayment.reimbursement_entry.previous_category
  end

  test "grouping leaves the account balance flows unchanged" do
    counted = -> { @account.entries.excluding_split_parents.where(date: @date).sum(:amount) }
    before = counted.call

    Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])

    assert_equal before, counted.call
  end

  test "grouping nets headline expense and drops the reimbursement from income" do
    totals = -> { IncomeStatement.new(@family).totals(date_range: @date..@date) }
    before = totals.call

    Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])

    after = totals.call
    assert_equal before.expense_money.amount - 600, after.expense_money.amount
    assert_equal before.income_money.amount - 600, after.income_money.amount
  end

  test "a fully reimbursed outflow keeps only the excluded part" do
    repayment = create_transaction(account: @account, date: @date, amount: -300, name: "Second repayment")

    Reimbursement.group!(family: @family, entries: [ @bill, @repayment, repayment ])

    children = @bill.reload.child_entries.to_a
    assert_equal 1, children.size
    assert_equal 900, children.first.amount
    assert children.first.excluded?
  end

  test "proportional shares follow outflow amounts and sum to the inflow total" do
    second_bill = create_transaction(account: @account, date: @date, amount: 200, name: "Drinks")
    repayment = create_transaction(account: @account, date: @date, amount: -100, name: "Third")

    reimbursement = Reimbursement.group!(family: @family, entries: [ @bill, second_bill, repayment ])

    shares = reimbursement.outflow_members.to_h { |member| [ member.entry_id, member.share ] }
    assert_equal BigDecimal("81.82"), shares[@bill.id]
    assert_equal BigDecimal("18.18"), shares[second_bill.id]
  end

  test "explicit shares override the proportional allocation" do
    second_bill = create_transaction(account: @account, date: @date, amount: 200, name: "Drinks")

    reimbursement = Reimbursement.group!(family: @family, entries: [ @bill, second_bill, @repayment ],
                                         shares: { @bill.id => 400, second_bill.id => 200 })

    shares = reimbursement.outflow_members.to_h { |member| [ member.entry_id, member.share ] }
    assert_equal 400, shares[@bill.id]
    assert_equal 200, shares[second_bill.id]
  end

  test "explicit shares must add up to the inflow total" do
    assert_raises(ActiveRecord::RecordInvalid) do
      Reimbursement.group!(family: @family, entries: [ @bill, @repayment ], shares: { @bill.id => 500 })
    end

    assert_not @bill.reload.split_parent?
  end

  test "refuses a group without both an outflow and an inflow" do
    error = assert_raises(ActiveRecord::RecordInvalid) do
      Reimbursement.group!(family: @family, entries: [ @bill ])
    end

    assert_includes error.record.errors.details[:base].map { |detail| detail[:error] }, :needs_outflow_and_inflow
  end

  test "refuses reimbursements larger than the expense" do
    @repayment.update!(amount: -1000)

    assert_raises(ActiveRecord::RecordInvalid) do
      Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])
    end
  end

  test "refuses mixed currencies" do
    @repayment.update!(currency: "EUR")

    assert_raises(ActiveRecord::RecordInvalid) do
      Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])
    end
  end

  test "refuses entries that are already split, excluded or grouped" do
    @bill.split!([ { name: "A", amount: 450 }, { name: "B", amount: 450 } ])

    assert_raises(ActiveRecord::RecordInvalid) do
      Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])
    end

    other_bill = create_transaction(account: @account, date: @date, amount: 700)
    Reimbursement.group!(family: @family, entries: [ other_bill, @repayment ])
    another_bill = create_transaction(account: @account, date: @date, amount: 700)

    assert_raises(ActiveRecord::RecordInvalid) do
      Reimbursement.group!(family: @family, entries: [ another_bill, @repayment ])
    end
  end

  test "refuses entries from another family" do
    foreign_account = families(:empty).accounts.create!(name: "Foreign", balance: 0, currency: "USD", accountable: Depository.new)
    foreign = create_transaction(account: foreign_account, date: @date, amount: -100)

    assert_raises(ActiveRecord::RecordInvalid) do
      Reimbursement.group!(family: @family, entries: [ @bill, foreign ])
    end
  end

  test "ungroup! restores every member and removes the reimbursement" do
    reimbursement = Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])

    assert_difference -> { Reimbursement.count } => -1, -> { ReimbursementEntry.count } => -2 do
      reimbursement.ungroup!
    end

    @bill.reload
    @repayment.reload
    assert_not @bill.split_parent?
    assert_not @bill.excluded?
    assert_not @repayment.excluded?
    assert_equal categories(:income), @repayment.transaction.category
    assert_not @repayment.transaction.locked?(:category_id)
  end

  test "regroup! adds a later reimbursement to the group" do
    reimbursement = Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])
    late = create_transaction(account: @account, date: @date, amount: -150, name: "Late repayment")

    reimbursement.regroup!(entries: [ @bill, @repayment, late ])

    assert_equal 750, reimbursement.reload.reimbursed_total
    kept, reimbursed = @bill.reload.child_entries.in_split_order.to_a
    assert_equal 150, kept.amount
    assert_equal 750, reimbursed.amount
    assert late.reload.excluded?
  end

  test "a reimbursed outflow's split can't be edited or removed directly" do
    Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])
    @bill.reload

    assert_raises(ActiveRecord::RecordInvalid) { @bill.unsplit_once! }
    assert_raises(ActiveRecord::RecordInvalid) do
      @bill.resplit!([ { name: "All", amount: 900 } ])
    end
    assert_equal 2, @bill.child_entries.count
  end

  test "grouped entries and their parts can't be counted again" do
    Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])
    reimbursed_part = @bill.reload.child_entries.in_split_order.last

    assert_not @repayment.reload.update(excluded: false)
    assert_not reimbursed_part.update(excluded: false)
  end

  test "candidates_for leaves out what group! would refuse" do
    other_currency = create_transaction(account: @account, date: @date, amount: -10, currency: "EUR")
    excluded = create_transaction(account: @account, date: @date, amount: -10, excluded: true)
    far = create_transaction(account: @account, date: @date - 1.year, amount: -10)
    nearby = create_transaction(account: @account, date: @date + 5.days, amount: -10)
    grouped_bill = create_transaction(account: @account, date: @date, amount: 650)
    Reimbursement.group!(family: @family, entries: [ grouped_bill, @repayment ])

    candidates = Reimbursement.candidates_for(@bill, scope: @family.entries)

    assert_includes candidates, nearby
    [ @bill, @repayment, grouped_bill, other_currency, excluded, far ].each do |entry|
      assert_not_includes candidates, entry
    end
  end

  test "leaves out legs of a transfer, even a standard-kind one" do
    card_payment = create_transaction(account: accounts(:credit_card), date: @date, amount: -100, name: "Payment received")
    checking_leg = create_transaction(account: @account, date: @date, amount: 100, name: "Payment to card")
    Transfer.create!(inflow_transaction: card_payment.transaction, outflow_transaction: checking_leg.transaction, status: "pending", amount: 100)

    assert_not_includes Reimbursement.candidates_for(@bill, scope: @family.entries), checking_leg
    assert_raises(ActiveRecord::RecordInvalid) do
      Reimbursement.group!(family: @family, entries: [ checking_leg, @repayment ])
    end
  end

  test "owning_reimbursement covers the parts of a reimbursed outflow" do
    reimbursement = Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])

    assert_equal reimbursement, @bill.reload.owning_reimbursement
    assert_equal reimbursement, @bill.child_entries.first.owning_reimbursement
    assert_equal reimbursement, @repayment.reload.owning_reimbursement
  end

  test "proportional rounding keeps every share within its outflow and sums to the total" do
    small = 4.times.map { |i| create_transaction(account: @account, date: @date, amount: 0.01, name: "Small #{i}") }
    repayment = create_transaction(account: @account, date: @date, amount: -0.02, name: "Small repayment")

    reimbursement = Reimbursement.group!(family: @family, entries: small + [ repayment ])
    shares = reimbursement.outflow_members.map { |member| member.share || 0 }

    assert_equal 0.02, shares.sum
    assert shares.all? { |share| share.between?(0, 0.01) }
    assert_equal 2, small.count { |entry| entry.reload.split_parent? }
    assert_equal 0.02, small.sum { |entry| entry.child_entries.where(excluded: true).sum(:amount) }
  end

  test "proportional shares stay within the amount columns' scale for 8-decimal currencies" do
    bills = 2.times.map { |i| create_transaction(account: @account, date: @date, amount: 0.0001, currency: "BTC", name: "Fee #{i}") }
    repayment = create_transaction(account: @account, date: @date, amount: -0.0001, currency: "BTC", name: "Fee repayment")

    Reimbursement.group!(family: @family, entries: bills + [ repayment ])

    bills.each do |bill|
      assert_equal bill.amount, bill.reload.child_entries.sum(:amount) if bill.split_parent?
    end
    assert_equal 0.0001, bills.sum { |bill| bill.child_entries.where(excluded: true).sum(:amount) }
  end

  test "refuses explicit shares the amount columns can't store" do
    error = assert_raises(ActiveRecord::RecordInvalid) do
      Reimbursement.group!(family: @family, entries: [ @bill, @repayment ], shares: { @bill.id => "600.00001" })
    end

    assert_includes error.record.errors.details[:base], { error: :invalid_shares }
  end

  test "ungroup! keeps a category lock the repayment had before grouping" do
    @repayment.transaction.lock_attr!(:category_id)
    reimbursement = Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])

    reimbursement.ungroup!

    assert @repayment.reload.transaction.locked?(:category_id)
    assert_equal categories(:income), @repayment.transaction.category
  end

  test "an outflow grouped with a zero share can't be split some other way" do
    other_bill = create_transaction(account: @account, date: @date, amount: 50, name: "Taxi")
    Reimbursement.group!(family: @family, entries: [ @bill, other_bill, @repayment ], shares: { @bill.id => "600", other_bill.id => "0" })

    other_bill.reload
    assert_not other_bill.split_parent?
    assert_not other_bill.transaction.splittable?
    assert_not other_bill.split_once!([ { name: "a", amount: 25 }, { name: "b", amount: 25 } ])
  end

  test "a grouped entry or a part of one can't be deleted for a user" do
    Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])

    [ @repayment, @bill, @bill.reload.child_entries.first ].each do |entry|
      assert_raises(Entry::ReimbursedError) { entry.destroy_unless_split_part_transferred! }
    end
    assert Entry.exists?(@repayment.id)
  end

  test "regroup! and ungroup! check authorize against the members under the lock" do
    reimbursement = Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])
    checked = nil

    assert_raises(Reimbursement::NotAuthorized) do
      reimbursement.ungroup!(authorize: ->(entries) { checked = entries.map(&:id); false })
    end

    assert_equal [ @bill.id, @repayment.id ].sort, checked.sort
    assert Reimbursement.exists?(reimbursement.id)
    assert @repayment.reload.excluded?
  end

  test "members_in leaves out entries outside the scope" do
    reimbursement = Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])

    assert_equal [ @bill, @repayment ], reimbursement.members_in(Entry.all).map(&:entry)
    assert_equal [ @repayment ], reimbursement.members_in(Entry.where(id: @repayment.id)).map(&:entry)
  end

  test "shares typed for outflows outside the group are ignored" do
    taxi = create_transaction(account: @account, date: @date, amount: 30, name: "Taxi")

    reimbursement = Reimbursement.group!(family: @family, entries: [ @bill, @repayment ], shares: { taxi.id => "10" })

    assert_not reimbursement.explicit_shares?
    assert_equal [ 600 ], reimbursement.outflow_members.map(&:share)
  end

  test "records whether the shares were given explicitly" do
    other_bill = create_transaction(account: @account, date: @date, amount: 100, name: "Taxi")

    reimbursement = Reimbursement.group!(family: @family, entries: [ @bill, other_bill, @repayment ], shares: { @bill.id => "550", other_bill.id => "50" })
    assert reimbursement.explicit_shares?

    reimbursement.regroup!(entries: [ @bill, other_bill, @repayment ])
    assert_not reimbursement.reload.explicit_shares?
  end

  test "regroup! keeps what the user changed on a kept part" do
    reimbursement = Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])
    kept = @bill.reload.child_entries.find_by(excluded: false)
    kept.update!(notes: "My share", name: "Dinner, my share")
    kept.transaction.update!(category: categories(:subcategory))
    late = create_transaction(account: @account, date: @date, amount: -100, name: "Late repayment")

    reimbursement.regroup!(entries: [ @bill, @repayment, late ])

    kept = @bill.reload.child_entries.find_by(excluded: false)
    assert_equal 200, kept.amount
    assert_equal "My share", kept.notes
    assert_equal "Dinner, my share", kept.name
    assert_equal categories(:subcategory), kept.transaction.category
  end

  test "ungroup! restores the repayment's user_modified flag" do
    assert_not @repayment.user_modified?
    reimbursement = Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])
    assert @repayment.reload.user_modified?

    reimbursement.ungroup!

    assert_not @repayment.reload.user_modified?
  end

  test "ungroup! keeps a category the user picked while the repayment was grouped" do
    reimbursement = Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])
    @repayment.transaction.update!(category: categories(:subcategory))

    reimbursement.ungroup!

    assert_equal categories(:subcategory), @repayment.reload.transaction.category
  end

  test "candidates_for lists the closest dates first and searches by name" do
    week_later = create_transaction(account: @account, date: @date + 7.days, amount: -10, name: "Week later")
    same_day = create_transaction(account: @account, date: @date, amount: -10, name: "Same day")
    day_before = create_transaction(account: @account, date: @date - 1.day, amount: -10, name: "Day before")

    candidates = Reimbursement.candidates_for(@bill, scope: @family.entries).to_a
    assert_operator candidates.index(same_day), :<, candidates.index(day_before)
    assert_operator candidates.index(day_before), :<, candidates.index(week_later)

    assert_equal [ week_later ], Reimbursement.candidates_for(@bill, scope: @family.entries, search: "week").to_a
  end

  test "candidates_for reaches past the default limit with a larger one" do
    Reimbursement::CANDIDATE_LIMIT.times { create_transaction(account: @account, date: @bill.date, amount: -1, name: "Same day") }
    late = create_transaction(account: @account, date: @bill.date + 60.days, amount: -10, name: "Same day, later")

    assert_not_includes Reimbursement.candidates_for(@bill, scope: @family.entries, search: "same day"), late
    assert_includes Reimbursement.candidates_for(@bill, scope: @family.entries, search: "same day", limit: Reimbursement::CANDIDATE_LIMIT * 2), late
  end

  test "ungroup! restores the repayment's category after the Reimbursement category is renamed" do
    reimbursement = Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])
    reimbursement.category.update!(name: "Paid back")

    assert_no_difference "Category.count" do
      reimbursement.ungroup!
    end

    assert_equal categories(:income), @repayment.reload.transaction.category
  end

  test "regroup! keeps a merchant the user cleared on the kept part" do
    merchant = @family.merchants.create!(name: "Bistro", type: "FamilyMerchant")
    @bill.transaction.update!(merchant: merchant)
    reimbursement = Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])
    @bill.reload.child_entries.find_by(excluded: false).transaction.update!(merchant: nil)
    late = create_transaction(account: @account, date: @date, amount: -100, name: "Late repayment")

    reimbursement.regroup!(entries: [ @bill, @repayment, late ])

    assert_nil @bill.reload.child_entries.find_by(excluded: false).transaction.merchant
  end

  test "refuses a zero-amount transaction and leaves it out of the candidates" do
    nothing = create_transaction(account: @account, date: @date, amount: 0, name: "Nothing")

    error = assert_raises(ActiveRecord::RecordInvalid) do
      Reimbursement.group!(family: @family, entries: [ @bill, nothing ])
    end

    assert_includes error.record.errors.details[:base], { error: :zero_amount }
    assert_not_includes Reimbursement.candidates_for(@bill, scope: @family.entries), nothing
  end

  test "refuses a group when a selected transaction is gone by the time it is locked" do
    gone = create_transaction(account: @account, date: @date, amount: -20, name: "Deleted meanwhile")
    Entry.where(id: gone.id).delete_all

    error = assert_raises(ActiveRecord::RecordInvalid) do
      Reimbursement.group!(family: @family, entries: [ @bill, @repayment, gone ])
    end

    assert_includes error.record.errors.details[:base], { error: :entries_changed }
    assert_not @bill.reload.split_parent?
  end

  test "refuses transactions from an account being deleted" do
    @account.update_column(:status, "pending_deletion")

    error = assert_raises(ActiveRecord::RecordInvalid) do
      Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])
    end

    assert_includes error.record.errors.details[:base], { error: :account_pending_deletion }
  end

  test "regroup! keeps a category the user picked on a repayment that stays" do
    reimbursement = Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])
    @repayment.transaction.update!(category: categories(:subcategory))
    late = create_transaction(account: @account, date: @date, amount: -100, name: "Late repayment")

    reimbursement.regroup!(entries: [ @bill, @repayment, late ])

    assert_equal categories(:subcategory), @repayment.reload.transaction.category
    assert_equal reimbursement.category, late.reload.transaction.category
  end

  test "regroup! keeps a staying repayment's original restore state" do
    reimbursement = Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])
    late = create_transaction(account: @account, date: @date, amount: -100, name: "Late repayment")

    reimbursement.regroup!(entries: [ @bill, @repayment, late ])
    reimbursement.ungroup!

    @repayment.reload
    assert_equal categories(:income), @repayment.transaction.category
    assert_not @repayment.user_modified?
  end

  test "ungroup! restores the expense's user_modified flag" do
    assert_not @bill.user_modified?
    reimbursement = Reimbursement.group!(family: @family, entries: [ @bill, @repayment ])
    assert @bill.reload.user_modified?

    reimbursement.ungroup!

    assert_not @bill.reload.user_modified?
  end
end
