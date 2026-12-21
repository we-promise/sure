require "test_helper"

class Transaction::SearchRefundsTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:dylan_family)
    @checking = accounts(:depository)
    @card = accounts(:credit_card)
    @family.accounts.each { |account| account.entries.delete_all }

    @purchase = create_transaction(account: @card, name: "Zalando", amount: 200, date: 5.days.ago.to_date)
    @refund = create_transaction(account: @checking, name: "Zalando refund", amount: -80, date: 2.days.ago.to_date)
    @salary = create_transaction(account: @checking, name: "Salary", amount: -3000, date: 3.days.ago.to_date)
  end

  test "the totals count a refunded purchase at its net cost and leave the refund out of income" do
    link

    totals = Transaction::Search.new(@family).totals

    assert_equal 120, totals.expense_money.amount
    assert_equal 3000, totals.income_money.amount
    assert_equal 80, totals.refund_money.amount
    assert_equal 1, totals.refund_count
  end

  test "a refund with no purchase lowers the expense sum and is not income" do
    @refund.transaction.update!(kind: "refund")

    totals = Transaction::Search.new(@family).totals

    assert_equal 120, totals.expense_money.amount
    assert_equal 3000, totals.income_money.amount
    assert_equal 80, totals.refund_money.amount
    assert_equal 1, totals.refund_count
  end

  test "without a link the totals are as before" do
    totals = Transaction::Search.new(@family).totals

    assert_equal 200, totals.expense_money.amount
    assert_equal 3080, totals.income_money.amount
    assert_equal 0, totals.refund_count
  end

  test "a link counts only when the user can see both accounts" do
    link

    # The refund then counts on its own row. With no spending listed to
    # lower, what it gave back shows as income.
    without_purchase = Transaction::Search.new(@family, accessible_account_ids: [ @checking.id ]).totals
    assert_equal 3080, without_purchase.income_money.amount
    assert_equal 0, without_purchase.expense_money.amount
    assert_equal 1, without_purchase.refund_count

    without_refund = Transaction::Search.new(@family, accessible_account_ids: [ @card.id ]).totals
    assert_equal 200, without_refund.expense_money.amount
  end

  test "a pending refund counts on its own row, and an excluded one not at all" do
    link
    @refund.transaction.update_columns(extra: { "plaid" => { "pending" => true } })

    totals = Transaction::Search.new(@family).totals
    assert_equal 120, totals.expense_money.amount
    assert_equal 3000, totals.income_money.amount
    assert_equal 80, totals.refund_money.amount
    assert_equal 1, totals.refund_count

    @refund.transaction.update_columns(extra: {})
    @refund.update_columns(excluded: true)

    totals = Transaction::Search.new(@family).totals
    assert_equal 200, totals.expense_money.amount
    assert_equal 0, totals.refund_money.amount
  end

  test "a refund in another currency lowers the purchase at the refund's date" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @refund.date, rate: 1.5)
    @refund.update_columns(currency: "EUR", amount: -40)
    link

    assert_equal 140, Transaction::Search.new(@family).totals.expense_money.amount
  end

  test "a refund dated in the future gives nothing back until its date" do
    link
    @refund.update_columns(date: 3.days.from_now.to_date)

    totals = Transaction::Search.new(@family).totals

    assert_equal 200, totals.expense_money.amount
    assert_equal 3000, totals.income_money.amount
  end

  test "a refund with no rate to the family currency gives nothing back" do
    @refund.update_columns(currency: "EUR", amount: -40)
    link
    ExchangeRate.where(from_currency: "EUR", to_currency: "USD").delete_all

    assert_equal 200, Transaction::Search.new(@family).totals.expense_money.amount
  end

  test "an excluded purchase stays out of the expenses with its refunds" do
    link
    @purchase.update_columns(excluded: true)

    totals = Transaction::Search.new(@family).totals
    assert_equal 0, totals.expense_money.amount
    assert_equal 3000, totals.income_money.amount
  end

  test "a link to an account the totals leave out counts as unlinked" do
    link
    @family.stubs(:tax_advantaged_account_ids).returns([ @card.id ])

    totals = Transaction::Search.new(@family).totals
    assert_equal 3080, totals.income_money.amount
    assert_equal 1, totals.refund_count

    @family.stubs(:tax_advantaged_account_ids).returns([ @checking.id ])
    totals = Transaction::Search.new(@family).totals
    assert_equal 200, totals.expense_money.amount
  end

  test "a budget's totals leave out refunds in accounts it doesn't report" do
    link
    budget = budget_until_today
    budget.current_user = users(:family_admin)

    assert_equal 120, Transaction::Search.new(@family, budget: budget).totals.expense_money.amount

    budget.stubs(:reporting_account_ids).returns([ @card.id ])
    assert_equal 200, Transaction::Search.new(@family, budget: budget).totals.expense_money.amount
  end

  test "a household budget's totals leave out refunds in accounts reports exclude or that are disabled" do
    Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)
    budget = budget_until_today
    budget.stubs(:reporting_account_ids).returns(nil)
    totals = -> { Transaction::Search.new(@family, budget: budget, filters: { active_accounts_only: false }).totals.expense_money.amount }
    assert_equal 120, totals.call

    refund_account = @refund.account
    refund_account.update!(exclude_from_reports: true)
    assert_equal 200, totals.call

    refund_account.update!(exclude_from_reports: false, status: "disabled")
    assert_equal 200, totals.call
  end

  test "the totaled currencies include a deducted refund the filters leave out" do
    @refund.update_columns(currency: "EUR", amount: -40)
    link
    filters = { types: [ "expense" ] }

    assert_equal %w[EUR USD], Transaction::Search.new(@family, filters: filters).totaled_currencies.sort
    assert_equal %w[USD], Transaction::Search.new(@family, filters: filters, accessible_account_ids: [ @card.id ]).totaled_currencies

    @refund.update_columns(excluded: true)
    assert_equal %w[USD], Transaction::Search.new(@family, filters: filters).totaled_currencies
  end

  test "the cached totals follow an account being disabled" do
    before = Transaction::Search.new(@family).cache_key_base
    @checking.update_columns(status: "disabled", updated_at: 1.minute.from_now)

    assert_not_equal before, Transaction::Search.new(@family).cache_key_base
  end

  test "on an account page the refund type lists the account's refunds" do
    link

    assert_equal [ @refund.id ], @checking.entries.search(types: [ "refund" ]).pluck(:id)
    assert_equal [], @card.entries.search(types: [ "refund" ]).pluck(:id)
  end

  test "the refund type lists refunds, with or without a purchase" do
    link
    unlinked = create_transaction(account: @checking, name: "Other refund", amount: -10, date: 1.day.ago.to_date)
    assert_equal [ @refund.id ], entry_ids([ "refund" ])

    unlinked.transaction.update!(kind: "refund")
    assert_equal [ @refund.id, unlinked.id ].sort, entry_ids([ "refund" ]).sort
    assert_equal [ @refund.id, unlinked.id ].sort, entry_ids([ "refund" ], accessible_account_ids: [ @checking.id ]).sort
    assert_equal [ @purchase.id, @refund.id, unlinked.id ].sort, entry_ids([ "expense", "refund" ]).sort
    assert_equal [ @refund.id, @salary.id, unlinked.id ].sort, entry_ids([ "income" ]).sort
    assert_equal [ @refund.id, @salary.id, unlinked.id ].sort, entry_ids([ "income", "refund" ]).sort
  end

  test "the type filter keeps its earlier combinations" do
    transfer = create_transaction(account: @checking, name: "Move", amount: 50, kind: "funds_movement")

    assert_equal [ transfer.id ], entry_ids([ "transfer" ])
    assert_equal [ @purchase.id, transfer.id ].sort, entry_ids([ "expense", "transfer" ]).sort
    assert_equal 4, entry_ids([ "expense", "income", "transfer" ]).size
    assert_equal 3, entry_ids([ "expense", "income" ]).size
  end

  private
    # The fixture's budget, moved: a second one ending today is refused on the
    # last day of a month, when the fixture's ends too.
    def budget_until_today
      budgets(:one).tap { |budget| budget.update!(start_date: 1.month.ago.to_date, end_date: Date.current) }
    end

    def link
      Refund.link!(refund: @refund.transaction, purchase: @purchase.transaction)
    end

    def entry_ids(types, accessible_account_ids: nil)
      Transaction::Search.new(@family, filters: { types: types }, accessible_account_ids: accessible_account_ids)
        .transactions_scope.pluck("entries.id")
    end
end
