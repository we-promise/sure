require "test_helper"

# The "forward calculator" is used for all **manual** accounts where balance tracking is done through entries and NOT from an external data provider.
class Balance::ForwardCalculatorTest < ActiveSupport::TestCase
  include LedgerTestingHelper

  # ------------------------------------------------------------------------------------------------
  # General tests for all account types
  # ------------------------------------------------------------------------------------------------

  # When syncing forwards, we don't care about the account balance.  We generate everything based on entries, starting from 0.
  test "no entries sync" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: []
    )

    assert_equal 0, account.balances.count

    calculated = Balance::ForwardCalculator.new(account).calculate

    assert_calculated_ledger_balances(
      calculated_data: calculated,
      expected_data: [
        {
          date: Date.current,
          legacy_balances: { balance: 0, cash_balance: 0 },
          balances: { start: 0, start_cash: 0, start_non_cash: 0, end_cash: 0, end_non_cash: 0, end: 0 },
          flows: 0,
          adjustments: 0
        }
      ]
    )
  end

  # Our system ensures all manual accounts have an opening anchor (for UX), but we should be able to handle a missing anchor by starting at 0 (i.e. "fresh account with no history")
  test "account without opening anchor starts at zero balance" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "transaction", date: 2.days.ago.to_date, amount: -1000 }
      ]
    )

    calculated = Balance::ForwardCalculator.new(account).calculate

    # Since we start at 0, this transaction (inflow) simply increases balance from 0 -> 1000
    assert_calculated_ledger_balances(
      calculated_data: calculated,
      expected_data: [
        {
          date: 3.days.ago.to_date,
          legacy_balances: { balance: 0, cash_balance: 0 },
          balances: { start: 0, start_cash: 0, start_non_cash: 0, end_cash: 0, end_non_cash: 0, end: 0 },
          flows: 0,
          adjustments: 0
        },
        {
          date: 2.days.ago.to_date,
          legacy_balances: { balance: 1000, cash_balance: 1000 },
          balances: { start: 0, start_cash: 0, start_non_cash: 0, end_cash: 1000, end_non_cash: 0, end: 1000 },
          flows: { cash_inflows: 1000, cash_outflows: 0 },
          adjustments: 0
        }
      ]
    )
  end

  test "pending transactions do not affect materialized balances" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 3.days.ago.to_date, balance: 1000 },
        { type: "transaction", date: 2.days.ago.to_date, amount: -200 },
        { type: "transaction", date: 1.day.ago.to_date, amount: -500 }
      ]
    )
    account.entries.find_by!(date: 1.day.ago.to_date).entryable.update!(
      extra: { "simplefin" => { "pending" => true } }
    )

    calculated = Balance::ForwardCalculator.new(account).calculate

    assert_equal 1200, calculated.last.balance
    assert_equal 200, calculated.sum(&:cash_inflows)
    assert_not_includes calculated.map(&:date), 1.day.ago.to_date
  end

  test "scheduled (future-dated) transactions do not affect materialized balances" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 3.days.ago.to_date, balance: 1000 },
        { type: "transaction", date: 2.days.ago.to_date, amount: -200 },
        { type: "transaction", date: 1.day.from_now.to_date, amount: -5000 }
      ]
    )

    calculated = Balance::ForwardCalculator.new(account).calculate

    assert_equal 1200, calculated.last.balance
    assert_equal 2.days.ago.to_date, calculated.map(&:date).max
    assert_not_includes calculated.map(&:date), 1.day.from_now.to_date
  end

  test "account whose only entry is scheduled more than a day out still gets a Date.current balance" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "transaction", date: 3.days.from_now.to_date, amount: -1000 }
      ]
    )

    calculated = Balance::ForwardCalculator.new(account).calculate

    assert_equal [ Date.current ], calculated.map(&:date)
    assert_equal 0, calculated.first.balance
  end

  test "calculation start date ignores a pending entry before the opening anchor" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "transaction", date: 5.days.ago.to_date, amount: -100 },
        { type: "opening_anchor", date: 3.days.ago.to_date, balance: 1000 },
        { type: "transaction", date: 2.days.ago.to_date, amount: -200 }
      ]
    )
    account.entries.find_by!(date: 5.days.ago.to_date).entryable.update!(
      extra: { "plaid" => { "pending" => true } }
    )

    calculator = Balance::ForwardCalculator.new(account)

    assert_equal 3.days.ago.to_date, calculator.calculation_start_date
  end

  test "reconciliation valuation sets absolute balance before applying subsequent transactions" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "reconciliation", date: 3.days.ago.to_date, balance: 18000 },
        { type: "transaction", date: 2.days.ago.to_date, amount: -1000 }
      ]
    )

    calculated = Balance::ForwardCalculator.new(account).calculate

    # First valuation sets balance to 18000, then transaction increases balance to 19000
    assert_calculated_ledger_balances(
      calculated_data: calculated,
      expected_data: [
        {
          date: 3.days.ago.to_date,
          legacy_balances: { balance: 18000, cash_balance: 18000 },
          balances: { start: 0, start_cash: 0, start_non_cash: 0, end_cash: 18000, end_non_cash: 0, end: 18000 },
          flows: 0,
          adjustments: { cash_adjustments: 18000, non_cash_adjustments: 0 }
        },
        {
          date: 2.days.ago.to_date,
          legacy_balances: { balance: 19000, cash_balance: 19000 },
          balances: { start: 18000, start_cash: 18000, start_non_cash: 0, end_cash: 19000, end_non_cash: 0, end: 19000 },
          flows: { cash_inflows: 1000, cash_outflows: 0 },
          adjustments: 0
        }
      ]
    )
  end

  test "cash-only accounts (depository, credit card) use valuations where cash balance equals total balance" do
    [ Depository, CreditCard ].each do |account_type|
      account = create_account_with_ledger(
        account: { type: account_type, currency: "USD" },
        entries: [
          { type: "opening_anchor", date: 3.days.ago.to_date, balance: 17000 },
          { type: "reconciliation", date: 2.days.ago.to_date, balance: 18000 }
        ]
      )

      calculated = Balance::ForwardCalculator.new(account).calculate

      assert_calculated_ledger_balances(
        calculated_data: calculated,
        expected_data: [
          {
            date: 3.days.ago.to_date,
            legacy_balances: { balance: 17000, cash_balance: 17000 },
            balances: { start: 17000, start_cash: 17000, start_non_cash: 0, end_cash: 17000, end_non_cash: 0, end: 17000 },
            flows: 0,
            adjustments: 0
          },
          {
            date: 2.days.ago.to_date,
            legacy_balances: { balance: 18000, cash_balance: 18000 },
            balances: { start: 17000, start_cash: 17000, start_non_cash: 0, end_cash: 18000, end_non_cash: 0, end: 18000 },
            flows: 0,
            adjustments: { cash_adjustments: 1000, non_cash_adjustments: 0 }
          }
        ]
      )
    end
  end

  test "non-cash accounts (property, loan) use valuations where cash balance is always zero" do
    [ Property, Loan ].each do |account_type|
      account = create_account_with_ledger(
        account: { type: account_type, currency: "USD" },
        entries: [
          { type: "opening_anchor", date: 3.days.ago.to_date, balance: 17000 },
          { type: "reconciliation", date: 2.days.ago.to_date, balance: 18000 }
        ]
      )

      calculated = Balance::ForwardCalculator.new(account).calculate

      assert_calculated_ledger_balances(
        calculated_data: calculated,
        expected_data: [
          {
            date: 3.days.ago.to_date,
            legacy_balances: { balance: 17000, cash_balance: 0.0 },
            balances: { start: 17000, start_cash: 0, start_non_cash: 17000, end_cash: 0, end_non_cash: 17000, end: 17000 },
            flows: 0,
            adjustments: 0
          },
          {
            date: 2.days.ago.to_date,
            legacy_balances: { balance: 18000, cash_balance: 0.0 },
            balances: { start: 17000, start_cash: 0, start_non_cash: 17000, end_cash: 0, end_non_cash: 18000, end: 18000 },
            flows: 0,
            adjustments: { cash_adjustments: 0, non_cash_adjustments: 1000 }
          }
        ]
      )
    end
  end

  test "mixed accounts (investment) use valuations where cash balance is total minus holdings" do
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 3.days.ago.to_date, balance: 17000 },
        { type: "reconciliation", date: 2.days.ago.to_date, balance: 18000 }
      ]
    )

    # Without holdings, cash balance equals total balance
    calculated = Balance::ForwardCalculator.new(account).calculate

    assert_calculated_ledger_balances(
      calculated_data: calculated,
      expected_data: [
        {
          date: 3.days.ago.to_date,
          legacy_balances: { balance: 17000, cash_balance: 17000 },
          balances: { start: 17000, start_cash: 17000, start_non_cash: 0, end_cash: 17000, end_non_cash: 0, end: 17000 },
          flows: { market_flows: 0 },
          adjustments: 0
        },
        {
          date: 2.days.ago.to_date,
          legacy_balances: { balance: 18000, cash_balance: 18000 },
          balances: { start: 17000, start_cash: 17000, start_non_cash: 0, end_cash: 18000, end_non_cash: 0, end: 18000 },
          flows: { market_flows: 0 },
          adjustments: { cash_adjustments: 1000, non_cash_adjustments: 0 } # Since no holdings present, adjustment is all cash
        }
      ]
    )
  end

  # ------------------------------------------------------------------------------------------------
  # All Cash accounts (Depository, CreditCard)
  # ------------------------------------------------------------------------------------------------

  test "transactions on depository accounts affect cash balance" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 5.days.ago.to_date, balance: 20000 },
        { type: "transaction", date: 4.days.ago.to_date, amount: -500 }, # income
        { type: "transaction", date: 2.days.ago.to_date, amount: 100 } # expense
      ]
    )

    calculated = Balance::ForwardCalculator.new(account).calculate

    assert_calculated_ledger_balances(
      calculated_data: calculated,
      expected_data: [
        {
          date: 5.days.ago.to_date,
          legacy_balances: { balance: 20000, cash_balance: 20000 },
          balances: { start: 20000, start_cash: 20000, start_non_cash: 0, end_cash: 20000, end_non_cash: 0, end: 20000 },
          flows: 0,
          adjustments: 0
        },
        {
          date: 4.days.ago.to_date,
          legacy_balances: { balance: 20500, cash_balance: 20500 },
          balances: { start: 20000, start_cash: 20000, start_non_cash: 0, end_cash: 20500, end_non_cash: 0, end: 20500 },
          flows: { cash_inflows: 500, cash_outflows: 0 },
          adjustments: 0
        },
        {
          date: 3.days.ago.to_date,
          legacy_balances: { balance: 20500, cash_balance: 20500 },
          balances: { start: 20500, start_cash: 20500, start_non_cash: 0, end_cash: 20500, end_non_cash: 0, end: 20500 },
          flows: 0,
          adjustments: 0
        },
        {
          date: 2.days.ago.to_date,
          legacy_balances: { balance: 20400, cash_balance: 20400 },
          balances: { start: 20500, start_cash: 20500, start_non_cash: 0, end_cash: 20400, end_non_cash: 0, end: 20400 },
          flows: { cash_inflows: 0, cash_outflows: 100 },
          adjustments: 0
        }
      ]
    )
  end


  # The new account form tells users this.
  test "the opening balance is the balance at the end of its day" do
    { 6 => 1000, 5 => 1000, 4 => 950 }.each do |days_ago, expected|
      account = create_account_with_ledger(
        account: { type: Depository, currency: "USD" },
        entries: [
          { type: "opening_anchor", date: 5.days.ago.to_date, balance: 1000 },
          { type: "transaction", date: days_ago.days.ago.to_date, amount: 50 }
        ]
      )

      latest = Balance::ForwardCalculator.new(account).calculate.max_by(&:date)
      assert_equal expected, latest.balance, "purchase #{days_ago} days ago"
    end
  end

  test "transactions on credit card accounts affect cash balance inversely" do
    account = create_account_with_ledger(
      account: { type: CreditCard, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 5.days.ago.to_date, balance: 1000 },
        { type: "transaction", date: 4.days.ago.to_date, amount: -500 }, # CC payment
        { type: "transaction", date: 2.days.ago.to_date, amount: 100 } # expense
      ]
    )

    calculated = Balance::ForwardCalculator.new(account).calculate

    assert_calculated_ledger_balances(
      calculated_data: calculated,
      expected_data: [
        {
          date: 5.days.ago.to_date,
          legacy_balances: { balance: 1000, cash_balance: 1000 },
          balances: { start: 1000, start_cash: 1000, start_non_cash: 0, end_cash: 1000, end_non_cash: 0, end: 1000 },
          flows: 0,
          adjustments: 0
        },
        {
          date: 4.days.ago.to_date,
          legacy_balances: { balance: 500, cash_balance: 500 },
          balances: { start: 1000, start_cash: 1000, start_non_cash: 0, end_cash: 500, end_non_cash: 0, end: 500 },
          flows: { cash_inflows: 500, cash_outflows: 0 },
          adjustments: 0
        },
        {
          date: 3.days.ago.to_date,
          legacy_balances: { balance: 500, cash_balance: 500 },
          balances: { start: 500, start_cash: 500, start_non_cash: 0, end_cash: 500, end_non_cash: 0, end: 500 },
          flows: 0,
          adjustments: 0
        },
        {
          date: 2.days.ago.to_date,
          legacy_balances: { balance: 600, cash_balance: 600 },
          balances: { start: 500, start_cash: 500, start_non_cash: 0, end_cash: 600, end_non_cash: 0, end: 600 },
          flows: { cash_inflows: 0, cash_outflows: 100 },
          adjustments: 0
        }
      ]
    )
  end

  test "depository account with transactions and balance reconciliations" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 4.days.ago.to_date, balance: 20000 },
        { type: "transaction", date: 3.days.ago.to_date, amount: -5000 },
        { type: "reconciliation", date: 2.days.ago.to_date, balance: 17000 },
        { type: "transaction", date: 1.day.ago.to_date, amount: -500 }
      ]
    )

    calculated = Balance::ForwardCalculator.new(account).calculate

    assert_calculated_ledger_balances(
      calculated_data: calculated,
      expected_data: [
        {
          date: 4.days.ago.to_date,
          legacy_balances: { balance: 20000, cash_balance: 20000 },
          balances: { start: 20000, start_cash: 20000, start_non_cash: 0, end_cash: 20000, end_non_cash: 0, end: 20000 },
          flows: 0,
          adjustments: 0
        },
        {
          date: 3.days.ago.to_date,
          legacy_balances: { balance: 25000, cash_balance: 25000 },
          balances: { start: 20000, start_cash: 20000, start_non_cash: 0, end_cash: 25000, end_non_cash: 0, end: 25000 },
          flows: { cash_inflows: 5000, cash_outflows: 0 },
          adjustments: 0
        },
        {
          date: 2.days.ago.to_date,
          legacy_balances: { balance: 17000, cash_balance: 17000 },
          balances: { start: 25000, start_cash: 25000, start_non_cash: 0, end_cash: 17000, end_non_cash: 0, end: 17000 },
          flows: 0,
          adjustments: { cash_adjustments: -8000, non_cash_adjustments: 0 }
        },
        {
          date: 1.day.ago.to_date,
          legacy_balances: { balance: 17500, cash_balance: 17500 },
          balances: { start: 17000, start_cash: 17000, start_non_cash: 0, end_cash: 17500, end_non_cash: 0, end: 17500 },
          flows: { cash_inflows: 500, cash_outflows: 0 },
          adjustments: 0
        }
      ]
    )
  end

  test "accounts with transactions in multiple currencies convert to the account currency and flows are stored in account currency" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 4.days.ago.to_date, balance: 100 },
        { type: "transaction", date: 3.days.ago.to_date, amount: -100 },
        { type: "transaction", date: 2.days.ago.to_date, amount: -300 },
        # Transaction in different currency than the account's main currency
        { type: "transaction", date: 1.day.ago.to_date, amount: -500, currency: "EUR" } # €500 * 1.2 = $600
      ],
      exchange_rates: [
        { date: 1.day.ago.to_date, from: "EUR", to: "USD", rate: 1.2 }
      ]
    )

    calculated = Balance::ForwardCalculator.new(account).calculate

    assert_calculated_ledger_balances(
      calculated_data: calculated,
      expected_data: [
        {
          date: 4.days.ago.to_date,
          legacy_balances: { balance: 100, cash_balance: 100 },
          balances: { start: 100, start_cash: 100, start_non_cash: 0, end_cash: 100, end_non_cash: 0, end: 100 },
          flows: 0,
          adjustments: 0
        },
        {
          date: 3.days.ago.to_date,
          legacy_balances: { balance: 200, cash_balance: 200 },
          balances: { start: 100, start_cash: 100, start_non_cash: 0, end_cash: 200, end_non_cash: 0, end: 200 },
          flows: { cash_inflows: 100, cash_outflows: 0 },
          adjustments: 0
        },
        {
          date: 2.days.ago.to_date,
          legacy_balances: { balance: 500, cash_balance: 500 },
          balances: { start: 200, start_cash: 200, start_non_cash: 0, end_cash: 500, end_non_cash: 0, end: 500 },
          flows: { cash_inflows: 300, cash_outflows: 0 },
          adjustments: 0
        },
        {
          date: 1.day.ago.to_date,
          legacy_balances: { balance: 1100, cash_balance: 1100 },
          balances: { start: 500, start_cash: 500, start_non_cash: 0, end_cash: 1100, end_non_cash: 0, end: 1100 },
          flows: { cash_inflows: 600, cash_outflows: 0 }, # Cash inflow is the USD equivalent of €500 (converted for balances table)
          adjustments: 0
        }
      ]
    )
  end

  # A loan is a special case where despite being a "non-cash" account, it is typical to have "payment" transactions that reduce the loan principal (non cash balance)
  test "loan payment transactions affect non cash balance" do
    account = create_account_with_ledger(
      account: { type: Loan, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 2.days.ago.to_date, balance: 20000 },
        # "Loan payment" of $2000, which reduces the principal
        # TODO: We'll eventually need to calculate which portion of the txn was "interest" vs. "principal", but for now we'll just assume it's all principal
        # since we don't have a first-class way to track interest payments yet.
        { type: "transaction", date: 1.day.ago.to_date, amount: -2000 }
      ]
    )

    calculated = Balance::ForwardCalculator.new(account).calculate

    assert_calculated_ledger_balances(
      calculated_data: calculated,
      expected_data: [
        {
          date: 2.days.ago.to_date,
          legacy_balances: { balance: 20000, cash_balance: 0 },
          balances: { start: 20000, start_cash: 0, start_non_cash: 20000, end_cash: 0, end_non_cash: 20000, end: 20000 },
          flows: 0,
          adjustments: 0
        },
        {
          date: 1.day.ago.to_date,
          legacy_balances: { balance: 18000, cash_balance: 0 },
          balances: { start: 20000, start_cash: 0, start_non_cash: 20000, end_cash: 0, end_non_cash: 18000, end: 18000 },
          flows: { non_cash_inflows: 2000, non_cash_outflows: 0, cash_inflows: 0, cash_outflows: 0 }, # Loans are "special cases" where transactions do affect non-cash balance
          adjustments: 0
        }
      ]
    )
  end

  # Other assets and liabilities are valued, but a transfer leg moves money that left (or reached) another
  # account. Ignoring it would make that money vanish from net worth.
  test "other asset and other liability transfers affect non cash balance, other transactions and unmatched transfer kinds do not" do
    { OtherLiability => 2000, OtherAsset => 3000 }.each do |account_type, expected_balance|
      account = create_account_with_ledger(
        account: { type: account_type, currency: "USD" },
        entries: [
          { type: "opening_anchor", date: 2.days.ago.to_date, balance: 2500 },
          { type: "transaction", date: 1.day.ago.to_date, amount: -500, kind: "funds_movement", transfer: true },
          { type: "transaction", date: 1.day.ago.to_date, amount: -100 },
          { type: "transaction", date: 1.day.ago.to_date, amount: -200, kind: "funds_movement" }
        ]
      )

      calculated = Balance::ForwardCalculator.new(account).calculate

      assert_calculated_ledger_balances(
        calculated_data: calculated,
        expected_data: [
          {
            date: 2.days.ago.to_date,
            legacy_balances: { balance: 2500, cash_balance: 0 },
            balances: { start: 2500, start_cash: 0, start_non_cash: 2500, end_cash: 0, end_non_cash: 2500, end: 2500 },
            flows: 0,
            adjustments: 0
          },
          {
            date: 1.day.ago.to_date,
            legacy_balances: { balance: expected_balance, cash_balance: 0 },
            balances: { start: 2500, start_cash: 0, start_non_cash: 2500, end_cash: 0, end_non_cash: expected_balance, end: expected_balance },
            flows: { non_cash_inflows: 500, non_cash_outflows: 0, cash_inflows: 0, cash_outflows: 0 },
            adjustments: 0
          }
        ]
      )
    end
  end

  test "a pending transfer match leaves other asset and other liability balances unchanged" do
    [ OtherLiability, OtherAsset ].each do |account_type|
      account = create_account_with_ledger(
        account: { type: account_type, currency: "USD" },
        entries: [
          { type: "opening_anchor", date: 2.days.ago.to_date, balance: 2500 },
          { type: "transaction", date: 1.day.ago.to_date, amount: -500, kind: "funds_movement", transfer: :pending }
        ]
      )

      calculated = Balance::ForwardCalculator.new(account).calculate
      day = calculated.find { |b| b.date == 1.day.ago.to_date }

      assert_equal 2500, day.balance, account_type.name
      assert_equal 0, day.non_cash_inflows, account_type.name
    end
  end

  test "a transfer paying off an other liability brings its balance to zero" do
    account = create_account_with_ledger(
      account: { type: OtherLiability, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 2.days.ago.to_date, balance: 2500 } ]
    )
    source = families(:empty).accounts.create!(name: "Checking", balance: 5000, currency: "USD", accountable: Depository.new)

    Transfer::Creator.new(
      family: families(:empty),
      source_account_id: source.id,
      destination_account_id: account.id,
      date: 1.day.ago.to_date,
      amount: 2500
    ).create

    calculated = Balance::ForwardCalculator.new(account.reload).calculate

    assert_equal 0, calculated.find { |b| b.date == 1.day.ago.to_date }.balance
  end

  test "a destination fee on a transfer into an other asset lowers its balance" do
    account = create_account_with_ledger(
      account: { type: OtherAsset, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 2.days.ago.to_date, balance: 2500 } ]
    )
    source = families(:empty).accounts.create!(name: "Checking", balance: 5000, currency: "USD", accountable: Depository.new)

    Transfer::Creator.new(
      family: families(:empty),
      source_account_id: source.id,
      destination_account_id: account.id,
      date: 1.day.ago.to_date,
      amount: 500,
      destination_fee_amount: 10
    ).create

    calculated = Balance::ForwardCalculator.new(account.reload).calculate

    assert_equal 2990, calculated.find { |b| b.date == 1.day.ago.to_date }.balance
  end

  test "a split destination fee on an other asset still lowers its balance" do
    account = create_account_with_ledger(
      account: { type: OtherAsset, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 2.days.ago.to_date, balance: 2500 } ]
    )
    source = families(:empty).accounts.create!(name: "Checking", balance: 5000, currency: "USD", accountable: Depository.new)
    transfer = Transfer::Creator.new(
      family: families(:empty), source_account_id: source.id, destination_account_id: account.id,
      date: 1.day.ago.to_date, amount: 500, destination_fee_amount: 10
    ).create
    transfer.fee_transactions.first.entry.split!([ { name: "Fee part A", amount: 6 }, { name: "Fee part B", amount: 4 } ])

    calculated = Balance::ForwardCalculator.new(account.reload).calculate

    assert_equal 2990, calculated.find { |b| b.date == 1.day.ago.to_date }.balance
  end

  test "property and vehicle accounts ignore transfers for balance calculation" do
    [ Property, Vehicle ].each do |account_type|
      account = create_account_with_ledger(
        account: { type: account_type, currency: "USD" },
        entries: [
          { type: "opening_anchor", date: 2.days.ago.to_date, balance: 500000 },
          { type: "transaction", date: 1.day.ago.to_date, amount: -10000, kind: "funds_movement" },
          { type: "transaction", date: 1.day.ago.to_date, amount: -20000, kind: "funds_movement", transfer: true }
        ]
      )

      calculated = Balance::ForwardCalculator.new(account).calculate

      assert_equal 500000, calculated.find { |b| b.date == 1.day.ago.to_date }.balance, account_type.name
    end
  end

  test "non cash accounts ignore standard transactions for balance calculation" do
    [ Property, Vehicle, OtherAsset, OtherLiability ].each do |account_type|
      account = create_account_with_ledger(
        account: { type: account_type, currency: "USD" },
        entries: [
          { type: "opening_anchor", date: 3.days.ago.to_date, balance: 500000 },

          # Will be ignored for balance calculation due to account type of non-cash
          { type: "transaction", date: 2.days.ago.to_date, amount: -50000 }
        ]
      )

      calculated = Balance::ForwardCalculator.new(account).calculate

      assert_calculated_ledger_balances(
        calculated_data: calculated,
        expected_data: [
          {
            date: 3.days.ago.to_date,
            legacy_balances: { balance: 500000, cash_balance: 0 },
            balances: { start: 500000, start_cash: 0, start_non_cash: 500000, end_cash: 0, end_non_cash: 500000, end: 500000 },
            flows: 0,
            adjustments: 0
          },
          {
            date: 2.days.ago.to_date,
            legacy_balances: { balance: 500000, cash_balance: 0 },
            balances: { start: 500000, start_cash: 0, start_non_cash: 500000, end_cash: 0, end_non_cash: 500000, end: 500000 },
            flows: 0, # Despite having a transaction, non-cash accounts ignore it for balance calculation
            adjustments: 0
          }
        ]
      )
    end
  end

  # ------------------------------------------------------------------------------------------------
  # Hybrid accounts (Investment, Crypto) - these have both cash and non-cash balance components
  # ------------------------------------------------------------------------------------------------

  # A transaction increases/decreases cash balance (i.e. "deposits" and "withdrawals")
  # A trade increases/decreases cash balance (i.e. "buys" and "sells", which consume/add "brokerage cash" and create/destroy "holdings")
  # A valuation can set both cash and non-cash balances to "override" investment account value.
  # Holdings are calculated separately and fed into the balance calculator; treated as "non-cash"
  # The balance is built from a holding valued at 1:1 for want of a rate, so
  # the day says so; a reader can then withhold a return built on it.
  test "a balance built from a holding valued at 1:1 is marked as such" do
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 2.days.ago.to_date, balance: 5000 } ]
    )
    security = Security.create!(ticker: "EURH", name: "Euro holding")
    account.holdings.create!(security: security, date: 1.day.ago.to_date, qty: 1, price: 100, amount: 100, currency: "EUR")

    calculated = Balance::ForwardCalculator.new(account).calculate

    parity = calculated.to_h { |balance| [ balance.date, balance.holdings_valued_at_parity ] }
    assert_equal false, parity[2.days.ago.to_date]
    assert_equal true, parity[1.day.ago.to_date]
  end

  # Anchor cash is the total less the day's holdings, so a holding at 1:1
  # there skews every later day's cash until a valuation resets it.
  test "cash derived from a 1:1 anchor stays marked until a valuation resets it" do
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 3.days.ago.to_date, balance: 1000 },
        { type: "reconciliation", date: 1.day.ago.to_date, balance: 1000 }
      ]
    )
    security = Security.create!(ticker: "EURA", name: "Euro holding")
    account.holdings.create!(security: security, date: 3.days.ago.to_date, qty: 1, price: 100, amount: 100, currency: "EUR")

    calculated = Balance::ForwardCalculator.new(account).calculate

    parity = calculated.to_h { |balance| [ balance.date, balance.holdings_valued_at_parity ] }
    assert_equal 900, calculated.find { |balance| balance.date == 2.days.ago.to_date }.cash_balance
    assert_equal true, parity[3.days.ago.to_date]
    assert_equal true, parity[2.days.ago.to_date]
    assert_equal false, parity[1.day.ago.to_date]
  end

  # Only an investment account's balance is built from its holdings, so a
  # holding row left on any other account marks nothing and is not read.
  test "a non-investment account is never marked, whatever holding rows it has" do
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [ { type: "opening_anchor", date: 2.days.ago.to_date, balance: 5000 } ]
    )
    security = Security.create!(ticker: "EURD", name: "Euro holding")
    account.holdings.create!(security: security, date: 1.day.ago.to_date, qty: 1, price: 100, amount: 100, currency: "EUR")
    account.holdings.create!(security: security, date: 2.days.ago.to_date, qty: 1, price: 100, amount: 100, currency: "USD", price_at_parity: true)
    Balance::SyncCache.any_instance.expects(:holdings_valued_at_parity?).never

    calculated = assert_no_difference("DebugLogEntry.count") { Balance::ForwardCalculator.new(account).calculate }

    assert calculated.any?
    refute calculated.any?(&:holdings_valued_at_parity)
  end

  test "investment account calculates balance from transactions and trades and treats holdings as non-cash, additive to balance" do
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [
        # Account starts with brokerage cash of $5000 and no holdings
        { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 },
        # Share purchase reduces cash balance by $1000, but keeps overall balance same
        { type: "trade", date: 1.day.ago.to_date, ticker: "AAPL", qty: 10, price: 100 }
      ],
      holdings: [
        # Holdings calculator will calculate $1000 worth of holdings
        { date: 1.day.ago.to_date, ticker: "AAPL", qty: 10, price: 100, amount: 1000 },
        { date: Date.current, ticker: "AAPL", qty: 10, price: 110, amount: 1100 } # Price increased by 10%, so holdings value goes up by $100 without a trade
      ]
    )

    # Given constant prices, overall balance (account value) should be constant
    # (the single trade doesn't affect balance; it just alters cash vs. holdings composition)
    calculated = Balance::ForwardCalculator.new(account).calculate

    assert_calculated_ledger_balances(
      calculated_data: calculated,
      expected_data: [
        {
          date: 3.days.ago.to_date,
          legacy_balances: { balance: 5000, cash_balance: 5000 },
          balances: { start: 5000, start_cash: 5000, start_non_cash: 0, end_cash: 5000, end_non_cash: 0, end: 5000 },
          flows: 0,
          adjustments: 0
        },
        {
          date: 2.days.ago.to_date,
          legacy_balances: { balance: 5000, cash_balance: 5000 },
          balances: { start: 5000, start_cash: 5000, start_non_cash: 0, end_cash: 5000, end_non_cash: 0, end: 5000 },
          flows: 0,
          adjustments: 0
        },
        {
          date: 1.day.ago.to_date,
          legacy_balances: { balance: 5000, cash_balance: 4000 },
          balances: { start: 5000, start_cash: 5000, start_non_cash: 0, end_cash: 4000, end_non_cash: 1000, end: 5000 },
          flows: { cash_inflows: 0, cash_outflows: 1000, non_cash_inflows: 1000, non_cash_outflows: 0, net_market_flows: 0 }, # Decrease cash by 1000, increase holdings by 1000 (i.e. "buy" of $1000 worth of AAPL)
          adjustments: 0
        },
        {
          date: Date.current,
          legacy_balances: { balance: 5100, cash_balance: 4000 },
          balances: { start: 5000, start_cash: 4000, start_non_cash: 1000, end_cash: 4000, end_non_cash: 1100, end: 5100 },
          flows: { net_market_flows: 100 }, # Holdings value increased by 100, despite no change in portfolio quantities
          adjustments: 0
        }
      ]
    )
  end

  test "investment account interest trade is classified as cash-only, not non-cash outflow" do
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 3.days.ago.to_date, balance: 5000 },
        { type: "trade", date: 1.day.ago.to_date, ticker: "AAPL", qty: 10, price: 100 },
        { type: "income_trade", date: Date.current, ticker: "AAPL", amount: 5, label: "Interest" }
      ],
      holdings: [
        { date: 1.day.ago.to_date, ticker: "AAPL", qty: 10, price: 100, amount: 1000 },
        { date: Date.current, ticker: "AAPL", qty: 10, price: 110, amount: 1100 }
      ]
    )

    calculated = Balance::ForwardCalculator.new(account).calculate

    assert_calculated_ledger_balances(
      calculated_data: calculated,
      expected_data: [
        {
          date: 3.days.ago.to_date,
          legacy_balances: { balance: 5000, cash_balance: 5000 },
          balances: { start: 5000, start_cash: 5000, start_non_cash: 0, end_cash: 5000, end_non_cash: 0, end: 5000 },
          flows: 0,
          adjustments: 0
        },
        {
          date: 2.days.ago.to_date,
          legacy_balances: { balance: 5000, cash_balance: 5000 },
          balances: { start: 5000, start_cash: 5000, start_non_cash: 0, end_cash: 5000, end_non_cash: 0, end: 5000 },
          flows: 0,
          adjustments: 0
        },
        {
          date: 1.day.ago.to_date,
          legacy_balances: { balance: 5000, cash_balance: 4000 },
          balances: { start: 5000, start_cash: 5000, start_non_cash: 0, end_cash: 4000, end_non_cash: 1000, end: 5000 },
          flows: { cash_inflows: 0, cash_outflows: 1000, non_cash_inflows: 1000, non_cash_outflows: 0, net_market_flows: 0 },
          adjustments: 0
        },
        {
          date: Date.current,
          legacy_balances: { balance: 5105, cash_balance: 4005 },
          balances: { start: 5000, start_cash: 4000, start_non_cash: 1000, end_cash: 4005, end_non_cash: 1100, end: 5105 },
          flows: { cash_inflows: 5, cash_outflows: 0, non_cash_inflows: 0, non_cash_outflows: 0, net_market_flows: 100 },
          adjustments: 0
        }
      ]
    )
  end

  test "investment account can have valuations that override balance" do
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 2.days.ago.to_date, balance: 5000 },
        { type: "reconciliation", date: 1.day.ago.to_date, balance: 10000 }
      ],
      holdings: [
        { date: 3.days.ago.to_date, ticker: "AAPL", qty: 10, price: 100, amount: 1000 },
        { date: 2.days.ago.to_date, ticker: "AAPL", qty: 10, price: 100, amount: 1000 },
        { date: 1.day.ago.to_date, ticker: "AAPL", qty: 10, price: 110, amount: 1100 },
        { date: Date.current, ticker: "AAPL", qty: 10, price: 120, amount: 1200 }
      ]
    )

    # Given constant prices, overall balance (account value) should be constant
    # (the single trade doesn't affect balance; it just alters cash vs. holdings composition)
    calculated = Balance::ForwardCalculator.new(account).calculate

    assert_calculated_ledger_balances(
      calculated_data: calculated,
      expected_data: [
        {
          date: 2.days.ago.to_date,
          legacy_balances: { balance: 5000, cash_balance: 4000 },
          balances: { start: 5000, start_cash: 4000, start_non_cash: 1000, end_cash: 4000, end_non_cash: 1000, end: 5000 },
          flows: 0,
          adjustments: 0
        },
        {
          date: 1.day.ago.to_date,
          legacy_balances: { balance: 10000, cash_balance: 8900 },
          balances: { start: 5000, start_cash: 4000, start_non_cash: 1000, end_cash: 8900, end_non_cash: 1100, end: 10000 },
          flows: { net_market_flows: 100 },
          adjustments: { cash_adjustments: 4900, non_cash_adjustments: 0 }
        },
        {
          date: Date.current,
          legacy_balances: { balance: 10100, cash_balance: 8900 },
          balances: { start: 10000, start_cash: 8900, start_non_cash: 1100, end_cash: 8900, end_non_cash: 1200, end: 10100 },
          flows: { net_market_flows: 100 },
          adjustments: 0
        }
      ]
    )
  end

  # ------------------------------------------------------------------------------------------------
  # Incremental calculation (window_start_date)
  # ------------------------------------------------------------------------------------------------

  test "incremental sync produces same results as full sync for the recalculated window" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 5.days.ago.to_date, balance: 20000 },
        { type: "transaction", date: 4.days.ago.to_date, amount: -500 },  # income → 20500
        { type: "transaction", date: 2.days.ago.to_date, amount: 100 }    # expense → 20400
      ]
    )

    # Persist full balances via the materializer (same path as production).
    Balance::Materializer.new(account, strategy: :forward).materialize_balances

    # Incremental from 3.days.ago: seeds from persisted balance on 4.days.ago (20500).
    incremental = Balance::ForwardCalculator.new(account, window_start_date: 3.days.ago.to_date).calculate

    assert_equal [ 3.days.ago.to_date, 2.days.ago.to_date ], incremental.map(&:date).sort

    assert_calculated_ledger_balances(
      calculated_data: incremental,
      expected_data: [
        {
          date: 3.days.ago.to_date,
          legacy_balances: { balance: 20500, cash_balance: 20500 },
          balances: { start: 20500, start_cash: 20500, start_non_cash: 0, end_cash: 20500, end_non_cash: 0, end: 20500 },
          flows: 0,
          adjustments: 0
        },
        {
          date: 2.days.ago.to_date,
          legacy_balances: { balance: 20400, cash_balance: 20400 },
          balances: { start: 20500, start_cash: 20500, start_non_cash: 0, end_cash: 20400, end_non_cash: 0, end: 20400 },
          flows: { cash_inflows: 0, cash_outflows: 100 },
          adjustments: 0
        }
      ]
    )
  end

  test "incremental sync reads entries from the window start" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 5.days.ago.to_date, balance: 20000 },
        { type: "transaction", date: 4.days.ago.to_date, amount: -500 },
        { type: "transaction", date: 2.days.ago.to_date, amount: 100 }
      ]
    )
    Balance::Materializer.new(account, strategy: :forward).materialize_balances

    window_start = 3.days.ago.to_date
    sync_cache = Balance::SyncCache.new(account, start_date: window_start)
    Balance::SyncCache.expects(:new).with(account, start_date: window_start).returns(sync_cache)

    calculator = Balance::ForwardCalculator.new(account, window_start_date: window_start)
    calculator.calculate

    assert calculator.incremental?
  end

  test "falling back to full recalculation reads every entry" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 3.days.ago.to_date, balance: 20000 },
        { type: "transaction", date: 2.days.ago.to_date, amount: -500 }
      ]
    )

    sync_cache = Balance::SyncCache.new(account)
    Balance::SyncCache.expects(:new).with(account, start_date: nil).returns(sync_cache)

    calculator = Balance::ForwardCalculator.new(account, window_start_date: 2.days.ago.to_date)
    calculator.calculate

    assert_not calculator.incremental?
  end

  test "falls back to full recalculation when prior balance has a non-cash component" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 3.days.ago.to_date, balance: 20000 },
        { type: "transaction", date: 2.days.ago.to_date, amount: -500 }
      ]
    )

    # Persist a prior balance (window_start_date - 1 = 3.days.ago) with a non-zero
    # non-cash component. This simulates an investment account where holdings were
    # fully recalculated, making the stored non-cash seed potentially stale.
    account.balances.create!(
      date: 3.days.ago.to_date,
      balance: 20000,
      cash_balance: 15000,
      currency: "USD",
      start_cash_balance: 15000,
      start_non_cash_balance: 5000,
      cash_inflows: 0, cash_outflows: 0,
      non_cash_inflows: 0, non_cash_outflows: 0,
      net_market_flows: 0, cash_adjustments: 0, non_cash_adjustments: 0,
      flows_factor: 1
    )

    result = Balance::ForwardCalculator.new(account, window_start_date: 2.days.ago.to_date).calculate

    # Fell back: full range from opening_anchor_date, not just the window.
    assert_includes result.map(&:date), 3.days.ago.to_date
    assert_includes result.map(&:date), 2.days.ago.to_date
  end

  test "falls back to full recalculation when no prior balance exists in DB" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 3.days.ago.to_date, balance: 20000 },
        { type: "transaction", date: 2.days.ago.to_date, amount: -500 }
      ]
    )

    # No persisted balances — prior_balance will be nil, so fall back to full sync.
    result = Balance::ForwardCalculator.new(account, window_start_date: 2.days.ago.to_date).calculate

    # Full range returned (opening_anchor_date to last entry date).
    assert_equal [ 3.days.ago.to_date, 2.days.ago.to_date ], result.map(&:date).sort

    assert_calculated_ledger_balances(
      calculated_data: result,
      expected_data: [
        {
          date: 3.days.ago.to_date,
          legacy_balances: { balance: 20000, cash_balance: 20000 },
          balances: { start: 20000, start_cash: 20000, start_non_cash: 0, end_cash: 20000, end_non_cash: 0, end: 20000 },
          flows: 0,
          adjustments: 0
        },
        {
          date: 2.days.ago.to_date,
          legacy_balances: { balance: 20500, cash_balance: 20500 },
          balances: { start: 20000, start_cash: 20000, start_non_cash: 0, end_cash: 20500, end_non_cash: 0, end: 20500 },
          flows: { cash_inflows: 500, cash_outflows: 0 },
          adjustments: 0
        }
      ]
    )
  end

  # Cash taken from a 1:1 anchor stays wrong after the holding is sold, so a
  # window seeded from that cash must carry the mark the full run gives it.
  test "incremental sync keeps the parity mark carried in a seeded balance" do
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 4.days.ago.to_date, balance: 1000 },
        { type: "transaction", date: 1.day.ago.to_date, amount: -50 }
      ]
    )
    security = Security.create!(ticker: "PARS", name: "Parity holding")
    account.holdings.create!(security: security, date: 4.days.ago.to_date, qty: 1, price: 100, amount: 100, currency: "USD", price_at_parity: true)
    account.holdings.create!(security: security, date: 3.days.ago.to_date, qty: 0, price: 100, amount: 0, currency: "USD", price_at_parity: true)
    # Keep the rows above as the holdings calculator's output.
    Holding::Materializer.any_instance.stubs(:materialize_holdings).returns(account.holdings.to_a)
    Balance::Materializer.new(account, strategy: :forward).materialize_balances
    full = account.balances.where(date: 2.days.ago.to_date..).order(:date).pluck(:holdings_valued_at_parity)
    assert_equal [ true, true ], full

    calculator = Balance::ForwardCalculator.new(account, window_start_date: 2.days.ago.to_date)
    incremental = calculator.calculate

    assert_equal full, incremental.select { |balance| balance.date >= 2.days.ago.to_date }.sort_by(&:date).map(&:holdings_valued_at_parity)
    assert_not calculator.incremental?
  end

  test "incremental sync still seeds from an unmarked balance with no non-cash" do
    account = create_account_with_ledger(
      account: { type: Investment, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 4.days.ago.to_date, balance: 1000 },
        { type: "transaction", date: 1.day.ago.to_date, amount: -50 }
      ]
    )
    Balance::Materializer.new(account, strategy: :forward).materialize_balances
    assert_not account.balances.find_by!(date: 3.days.ago.to_date).holdings_valued_at_parity

    calculator = Balance::ForwardCalculator.new(account, window_start_date: 2.days.ago.to_date)
    result = calculator.calculate

    assert calculator.incremental?
    assert_equal [ 2.days.ago.to_date, 1.day.ago.to_date ], result.map(&:date).sort
  end

  test "multi-currency account falls back to full recalc so late exchange rate imports are picked up" do
    # Step 1: Create account with a EUR entry and a stale exchange rate (1:1 EUR→USD).
    # This simulates an initial sync where an imprecise rate is available.
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 4.days.ago.to_date, balance: 100 },
        { type: "transaction", date: 3.days.ago.to_date, amount: -100 },
        { type: "transaction", date: 2.days.ago.to_date, amount: -500, currency: "EUR" }
      ]
    )
    ExchangeRate.create!(date: 2.days.ago.to_date, from_currency: "EUR", to_currency: "USD", rate: 1.0)

    # First full sync — balances computed with stale rate (1:1 EUR→USD).
    # opening 100 + $100 txn + €500*1.0 = $700
    Balance::Materializer.new(account, strategy: :forward).materialize_balances
    stale_balance = account.balances.find_by(date: 2.days.ago.to_date)
    assert stale_balance, "Balance should exist after full sync"

    # Step 2: Corrected exchange rate arrives later (e.g. daily cron imports it).
    ExchangeRate.find_by!(date: 2.days.ago.to_date, from_currency: "EUR", to_currency: "USD").update!(rate: 1.2)

    # Step 3: Next sync requests incremental from today — but the guard should
    # force a full recalc because the account has multi-currency entries.
    calculator = Balance::ForwardCalculator.new(account, window_start_date: 1.day.ago.to_date)
    result = calculator.calculate

    assert_not calculator.incremental?, "Should not be incremental for multi-currency accounts"

    # Full range returned — includes dates before the window.
    assert_includes result.map(&:date), 4.days.ago.to_date

    # The EUR entry on 2.days.ago is now converted at 1.2, so the balance
    # picks up the corrected rate: opening 100 + $100 txn + €500*1.2 = $800
    # (without the guard, incremental mode would have seeded from the stale
    # $700 balance computed with rate 1.0, and never corrected it).
    corrected = result.find { |b| b.date == 2.days.ago.to_date }
    assert corrected
    assert_equal 800, corrected.balance,
      "Balance should reflect the corrected EUR→USD rate (€500 * 1.2 = $600, not $500)"
  end

  test "falls back to full recalculation for foreign accounts (account currency != family currency)" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "EUR" },
      entries: [
        { type: "opening_anchor", date: 3.days.ago.to_date, balance: 1000 },
        { type: "transaction", date: 2.days.ago.to_date, amount: -100 }
      ]
    )

    # Precondition: account currency must differ from family currency for this test.
    assert_not_equal account.currency, account.family.currency,
      "Test requires account currency (#{account.currency}) to differ from family currency (#{account.family.currency})"

    # Persist balances via full materializer.
    Balance::Materializer.new(account, strategy: :forward).materialize_balances
    calculator = Balance::ForwardCalculator.new(account, window_start_date: 2.days.ago.to_date)
    result = calculator.calculate

    # Full range returned.
    assert_includes result.map(&:date), 3.days.ago.to_date
    assert_not calculator.incremental?, "Should not be incremental for foreign currency accounts"
  end

  test "pending foreign-currency entries do not force a full recalculation" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "opening_anchor", date: 3.days.ago.to_date, balance: 1000 },
        { type: "transaction", date: 2.days.ago.to_date, amount: -100 },
        { type: "transaction", date: 1.day.ago.to_date, amount: -500, currency: "EUR" }
      ]
    )
    account.entries.find_by!(date: 1.day.ago.to_date).entryable.update!(
      extra: { "plaid" => { "pending" => true } }
    )

    Balance::Materializer.new(account, strategy: :forward).materialize_balances
    calculator = Balance::ForwardCalculator.new(account, window_start_date: 2.days.ago.to_date)
    result = calculator.calculate

    assert calculator.incremental?, "Pending foreign-currency entries should be ignored by the guard"
    assert_equal [ 2.days.ago.to_date ], result.map(&:date)
  end

  # Regression: a reconciliation (or any entry) backfilled with a date EARLIER
  # than the opening anchor must still be materialized into Balance rows. The
  # window is bounded on min(opening_anchor_date, oldest_entry_date), and the
  # pre-anchor start seeds from zero — each valuation resets the absolute
  # balance on its own date.
  test "materializes entries dated before the opening anchor" do
    account = create_account_with_ledger(
      account: { type: Depository, currency: "USD" },
      entries: [
        { type: "reconciliation", date: 5.days.ago.to_date, balance: 10000 }, # before anchor
        { type: "opening_anchor",  date: 3.days.ago.to_date, balance: 17000 },
        { type: "reconciliation", date: 1.day.ago.to_date,  balance: 20000 }
      ]
    )

    calculated = Balance::ForwardCalculator.new(account).calculate

    # Window extends back to the earliest entry, not the (later) opening anchor.
    assert_equal 5.days.ago.to_date, calculated.map(&:date).min

    assert_calculated_ledger_balances(
      calculated_data: calculated,
      expected_data: [
        {
          # Pre-anchor reconciliation: seeded from 0, valuation sets the balance.
          date: 5.days.ago.to_date,
          legacy_balances: { balance: 10000, cash_balance: 10000 },
          balances: { start: 0, start_cash: 0, start_non_cash: 0, end_cash: 10000, end_non_cash: 0, end: 10000 },
          flows: 0,
          adjustments: { cash_adjustments: 10000, non_cash_adjustments: 0 }
        },
        {
          # Carries forward on a day with no entries.
          date: 4.days.ago.to_date,
          legacy_balances: { balance: 10000, cash_balance: 10000 },
          balances: { start: 10000, start_cash: 10000, start_non_cash: 0, end_cash: 10000, end_non_cash: 0, end: 10000 },
          flows: 0,
          adjustments: 0
        },
        {
          # Opening anchor resets the balance on its own date.
          date: 3.days.ago.to_date,
          legacy_balances: { balance: 17000, cash_balance: 17000 },
          balances: { start: 10000, start_cash: 10000, start_non_cash: 0, end_cash: 17000, end_non_cash: 0, end: 17000 },
          flows: 0,
          adjustments: { cash_adjustments: 7000, non_cash_adjustments: 0 }
        },
        {
          # Carries forward on a day with no entries.
          date: 2.days.ago.to_date,
          legacy_balances: { balance: 17000, cash_balance: 17000 },
          balances: { start: 17000, start_cash: 17000, start_non_cash: 0, end_cash: 17000, end_non_cash: 0, end: 17000 },
          flows: 0,
          adjustments: 0
        },
        {
          date: 1.day.ago.to_date,
          legacy_balances: { balance: 20000, cash_balance: 20000 },
          balances: { start: 17000, start_cash: 17000, start_non_cash: 0, end_cash: 20000, end_non_cash: 0, end: 20000 },
          flows: 0,
          adjustments: { cash_adjustments: 3000, non_cash_adjustments: 0 }
        }
      ]
    )
  end

  test "a preview loan payment reduces principal by only the post-interest part" do
    account = create_loan_account(
      initial_balance: 12_000,
      term_months: 12,
      entries: [
        { type: "opening_anchor", date: Date.new(2026, 1, 1), balance: 12_000 },
        { type: "transaction", date: Date.new(2026, 2, 1), amount: -1_066.19 }
      ]
    )
    enable_preview_features_for_family!(account.family)

    calculated = Balance::ForwardCalculator.new(account).calculate
    row = calculated.find { |balance| balance.date == Date.new(2026, 2, 1) }

    assert_equal BigDecimal("11053.81"), row.balance
    assert_equal BigDecimal("946.19"), row.non_cash_inflows
    assert_equal BigDecimal("0"), row.non_cash_outflows
  end

  test "an incremental sync of a replayed loan matches the full sync once the loan is paid off" do
    account = create_loan_account(
      initial_balance: 12_000,
      term_months: 12,
      entries: [
        { type: "opening_anchor", date: Date.new(2026, 1, 1), balance: 12_000 },
        { type: "transaction", date: Date.new(2026, 2, 1), amount: -12_120 },
        { type: "transaction", date: Date.new(2026, 2, 2), amount: -100 }
      ]
    )
    enable_preview_features_for_family!(account.family)
    Balance::Materializer.new(account, strategy: :forward).materialize_balances
    full = Balance::ForwardCalculator.new(account).calculate.find { |balance| balance.date == Date.new(2026, 2, 2) }

    calculator = Balance::ForwardCalculator.new(account, window_start_date: Date.new(2026, 2, 2))
    incremental = calculator.calculate.find { |balance| balance.date == Date.new(2026, 2, 2) }

    assert_equal BigDecimal("-100"), full.balance, "the extra payment is a credit once January's interest is paid"
    assert_equal full.balance, incremental.balance, "the replay needs the payments before the window"
    assert_not calculator.incremental?, "a replayed loan recalculates in full"
  end

  test "a replayable loan recalculates in full even once the preview is off" do
    account = create_loan_account(
      initial_balance: 12_000,
      term_months: 12,
      entries: [
        { type: "opening_anchor", date: Date.new(2026, 1, 1), balance: 12_000 },
        { type: "transaction", date: Date.new(2026, 2, 1), amount: -12_120 },
        { type: "transaction", date: Date.new(2026, 2, 2), amount: -100 }
      ]
    )
    enable_preview_features_for_family!(account.family)
    Balance::Materializer.new(account, strategy: :forward).materialize_balances
    account.family.users.update_all(preferences: {})
    account.reload

    calculator = Balance::ForwardCalculator.new(account, window_start_date: Date.new(2026, 2, 2))
    incremental = calculator.calculate.find { |balance| balance.date == Date.new(2026, 2, 2) }
    full = Balance::ForwardCalculator.new(account).calculate.find { |balance| balance.date == Date.new(2026, 2, 2) }

    assert_not account.family.preview_features_enabled?
    assert_not calculator.incremental?, "the persisted prior day was replayed, so the window must not be read on its own"
    assert_equal full.balance, incremental.balance
  end

  test "an incremental sync of a loan the replay does not walk stays incremental" do
    account = create_loan_account(
      initial_balance: 12_000,
      term_months: 12,
      start_date: Date.new(2025, 1, 1),
      entries: [
        { type: "opening_anchor", date: Date.new(2026, 1, 1), balance: 12_000 },
        { type: "transaction", date: Date.new(2026, 2, 1), amount: -12_000 },
        { type: "transaction", date: Date.new(2026, 2, 2), amount: -100 }
      ]
    )
    enable_preview_features_for_family!(account.family)
    Balance::Materializer.new(account, strategy: :forward).materialize_balances

    calculator = Balance::ForwardCalculator.new(account, window_start_date: Date.new(2026, 2, 2))
    calculator.calculate

    assert_not Loan::PrincipalPayments.applies_to?(account.loan), "its anchor is not its origination"
    assert calculator.incremental?, "a loan the replay does not walk keeps the window"
  end

  test "a loan payment is all principal when preview is off" do
    account = create_loan_account(
      initial_balance: 12_000,
      term_months: 12,
      entries: [
        { type: "opening_anchor", date: Date.new(2026, 1, 1), balance: 12_000 },
        { type: "transaction", date: Date.new(2026, 2, 1), amount: -1_066.19 }
      ]
    )

    calculated = Balance::ForwardCalculator.new(account).calculate
    row = calculated.find { |balance| balance.date == Date.new(2026, 2, 1) }

    assert_equal BigDecimal("10933.81"), row.balance
    assert_equal BigDecimal("1066.19"), row.non_cash_inflows
  end

  private
    def assert_balances(calculated_data:, expected_balances:)
      # Sort calculated data by date to ensure consistent ordering
      sorted_data = calculated_data.sort_by(&:date)

      # Extract actual values as [date, { balance:, cash_balance: }]
      actual_balances = sorted_data.map do |b|
        [ b.date, { balance: b.balance, cash_balance: b.cash_balance } ]
      end

      assert_equal expected_balances, actual_balances
    end
end
