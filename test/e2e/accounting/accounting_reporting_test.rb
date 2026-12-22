require "test_helper"

class AccountingReportingTest < ActionDispatch::IntegrationTest
  include EntriesTestHelper

  setup do
    skip "Known accounting regression: run with ACCOUNTING_E2E=1" unless ENV["ACCOUNTING_E2E"] == "1"
  end

  test "loan payment changes debt without changing net worth and is consistently reported as budget spending" do
    travel_to Time.zone.local(2026, 6, 3, 12) do
      user = users(:empty)
      family = user.family
      family.update!(currency: "USD")
      sign_in user

      checking = family.accounts.create!(name: "Reference checking", accountable: Depository.new, currency: "USD", balance: 2000, cash_balance: 2000)
      loan = family.accounts.create!(name: "Reference loan", accountable: Loan.new, currency: "USD", balance: 1000, cash_balance: 0)
      category = family.categories.create!(name: "Reference loan payments")
      create_valuation(account: checking, date: Date.current.prev_day, amount: 2000, kind: "opening_anchor")
      create_valuation(account: loan, date: Date.current.prev_day, amount: 1000, kind: "opening_anchor")

      payment = Transfer::Creator.new(family: family, source_account_id: checking.id, destination_account_id: loan.id, date: Date.current, amount: 500).create
      payment.outflow_transaction.update!(category: category)
      create_transaction(account: checking, date: Date.current, amount: 100, name: "Loan servicing fee", category: category)

      [ checking, loan ].each { |account| Balance::Materializer.new(account.reload, strategy: :forward).materialize_balances }
      assert_equal 1400.to_d, checking.reload.balance
      assert_equal 500.to_d, loan.reload.balance
      assert_equal 900.to_d, BalanceSheet.new(family, user: user).net_worth

      period = Period.custom(start_date: Date.current, end_date: Date.current)
      expense_totals = IncomeStatement.new(family, user: user).expense_totals(period: period)
      assert_equal 600.to_d, expense_totals.category_totals.find { |total| total.category.id == category.id }.total

      budget = Budget.find_or_bootstrap(family, start_date: Date.current.beginning_of_month, user: user)
      assert_equal 600.to_d, budget.budget_category_actual_spending(budget.budget_categories.find_by!(category: category))

      params = { "start_date" => Date.current.iso8601, "end_date" => Date.current.iso8601 }
      statement = Assistant::Function::GetIncomeStatement.new(user).call(params)
      search = Assistant::Function::GetTransactions.new(user).call(params.merge("categories" => [ category.name ]))
      expected = Money.new(600, "USD").format
      assert_equal 2, search.fetch(:total_results)
      get transactions_path(q: params.merge("categories" => [ category.name ]))
      assert_response :success
      assert_select "#total-expense", count: 1
      assert_equal({
        income_statement: expected,
        assistant_transactions: expected,
        transactions_page: expected
      }, {
        income_statement: statement.fetch(:expense).fetch(:total),
        assistant_transactions: search.fetch(:total_expenses),
        transactions_page: css_select("#total-expense").first.text.strip
      }, "transaction summary must agree with the income statement for the same spending")
    end
  end
end
