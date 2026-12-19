require "test_helper"

class Account::ReconciliationIndicatorTest < ActiveSupport::TestCase
  setup do
    @account = families(:empty).accounts.create!(
      name: "Reconciliation account",
      balance: 0,
      currency: "USD",
      accountable: Depository.new
    )
  end

  test "is matched when every transaction is reconciled" do
    entry = @account.entries.create!(
      name: "Reconciled transaction",
      amount: 25,
      currency: @account.currency,
      date: Date.current,
      entryable: Transaction.new
    )
    entry.update!(reconciled_status: "reconciled")

    assert_equal :matched, Account::ReconciliationIndicator.for_accounts([ @account ])[@account.id]
  end

  test "is matched when the latest statement reconciles to the account balance" do
    Account.stubs(:manual).returns(Account.where.not(id: @account.id))
    period_end = Date.new(2026, 1, 31)
    statement = AccountStatement.create_from_upload!(
      family: @account.family,
      account: @account,
      file: uploaded_file(filename: "statement.csv", content_type: "text/csv", content: "date,amount\n2026-01-31,100\n")
    )
    statement.update!(period_start_on: Date.new(2026, 1, 1), period_end_on: period_end, closing_balance: 100)
    @account.balances.create!(
      date: period_end,
      balance: 100,
      currency: @account.currency,
      cash_inflows: 100
    )

    assert_equal :matched, Account::ReconciliationIndicator.for_accounts([ @account ])[@account.id]
  end

  test "is matched when the closing balance is the ledger's the day after the period" do
    Account.stubs(:manual).returns(Account.where.not(id: @account.id))
    statement = AccountStatement.create_from_upload!(
      family: @account.family,
      account: @account,
      file: uploaded_file(filename: "statement.csv", content_type: "text/csv", content: "date,amount\n2026-01-18,190\n")
    )
    statement.update!(period_start_on: Date.new(2025, 10, 18), period_end_on: Date.new(2026, 1, 17), closing_balance: 290)
    @account.balances.create!(date: Date.new(2026, 1, 17), balance: 100, currency: @account.currency, cash_inflows: 100)
    @account.balances.create!(date: Date.new(2026, 1, 18), balance: 290, currency: @account.currency, start_cash_balance: 100, cash_inflows: 190)

    assert_equal :matched, Account::ReconciliationIndicator.for_accounts([ @account ])[@account.id]
  end

  test "needs attention for an unreconciled transaction after a matched statement period" do
    Account.stubs(:manual).returns(Account.where.not(id: @account.id))
    period_end = Date.new(2026, 1, 31)
    statement = AccountStatement.create_from_upload!(
      family: @account.family,
      account: @account,
      file: uploaded_file(filename: "statement.csv", content_type: "text/csv", content: "date,amount\n2026-01-31,100\n")
    )
    statement.update!(period_start_on: Date.new(2026, 1, 1), period_end_on: period_end, closing_balance: 100)
    @account.balances.create!(date: period_end, balance: 100, currency: @account.currency, cash_inflows: 100)
    @account.entries.create!(
      name: "February transaction",
      amount: 25,
      currency: @account.currency,
      date: Date.new(2026, 2, 1),
      entryable: Transaction.new
    )

    assert_equal :needs_attention, Account::ReconciliationIndicator.for_accounts([ @account ])[@account.id]
  end

  test "needs attention when the closing balance matches the day before the period end and that day's transaction is unreconciled" do
    Account.stubs(:manual).returns(Account.where.not(id: @account.id))
    statement = AccountStatement.create_from_upload!(
      family: @account.family,
      account: @account,
      file: uploaded_file(filename: "statement.csv", content_type: "text/csv", content: "date,amount\n2026-01-30,100\n")
    )
    statement.update!(period_start_on: Date.new(2026, 1, 1), period_end_on: Date.new(2026, 1, 31), closing_balance: 100)
    @account.balances.create!(date: Date.new(2026, 1, 30), balance: 100, currency: @account.currency, cash_inflows: 100)
    @account.balances.create!(date: Date.new(2026, 1, 31), balance: 75, currency: @account.currency, start_cash_balance: 100, cash_outflows: 25)
    @account.entries.create!(
      name: "Period end transaction",
      amount: 25,
      currency: @account.currency,
      date: Date.new(2026, 1, 31),
      entryable: Transaction.new
    )

    assert_equal "closing_balance", statement.reconciliation_checks.find { |check| check[:ledger_date] == Date.new(2026, 1, 30) }&.dig(:key)
    assert_equal :needs_attention, Account::ReconciliationIndicator.for_accounts([ @account ])[@account.id]
  end

  test "a transaction on the day after the period is in a closing balance matched that day" do
    Account.stubs(:manual).returns(Account.where.not(id: @account.id))
    statement = AccountStatement.create_from_upload!(
      family: @account.family,
      account: @account,
      file: uploaded_file(filename: "statement.csv", content_type: "text/csv", content: "date,amount\n2026-02-01,50\n")
    )
    statement.update!(period_start_on: Date.new(2026, 1, 1), period_end_on: Date.new(2026, 1, 31), closing_balance: 500)
    @account.balances.create!(date: Date.new(2026, 1, 31), balance: 450, currency: @account.currency, cash_inflows: 450)
    @account.balances.create!(date: Date.new(2026, 2, 1), balance: 500, currency: @account.currency, start_cash_balance: 450, cash_inflows: 50)
    @account.entries.create!(
      name: "Day after transaction",
      amount: -50,
      currency: @account.currency,
      date: Date.new(2026, 2, 1),
      entryable: Transaction.new
    )

    assert_equal :matched, Account::ReconciliationIndicator.for_accounts([ @account ])[@account.id]
  end

  test "needs attention for an unreconciled transaction after the period when only the opening balance is checked" do
    Account.stubs(:manual).returns(Account.where.not(id: @account.id))
    statement = AccountStatement.create_from_upload!(
      family: @account.family,
      account: @account,
      file: uploaded_file(filename: "statement.csv", content_type: "text/csv", content: "date,amount\n2026-01-01,100\n")
    )
    statement.update!(period_start_on: Date.new(2026, 1, 1), period_end_on: Date.new(2026, 1, 31), opening_balance: 100)
    @account.balances.create!(date: Date.new(2026, 1, 1), balance: 100, currency: @account.currency, start_cash_balance: 100)
    @account.entries.create!(
      name: "February transaction",
      amount: 25,
      currency: @account.currency,
      date: Date.new(2026, 2, 1),
      entryable: Transaction.new
    )

    assert_equal :needs_attention, Account::ReconciliationIndicator.for_accounts([ @account ])[@account.id]
  end

  test "needs attention when a transaction is unreconciled" do
    @account.entries.create!(
      name: "Unreconciled transaction",
      amount: 25,
      currency: @account.currency,
      date: Date.current,
      entryable: Transaction.new
    )

    assert_equal :needs_attention, Account::ReconciliationIndicator.for_accounts([ @account ])[@account.id]
  end

  test "has no indicator without statements or transactions" do
    account = families(:empty).accounts.create!(
      name: "Empty account",
      balance: 0,
      currency: "USD",
      accountable: Depository.new
    )

    assert_nil Account::ReconciliationIndicator.for_accounts([ account ])[account.id]
  end
end
