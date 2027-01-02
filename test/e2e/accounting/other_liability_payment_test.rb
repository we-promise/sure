require "test_helper"

class OtherLiabilityPaymentTest < ActionDispatch::IntegrationTest
  test "paying off an other liability by transfer preserves net worth after sync" do
    travel_to Time.zone.local(2026, 6, 3, 12) do
      user = users(:empty)
      family = user.family
      family.update!(currency: "USD")
      sign_in user

      checking = Account.create_and_sync({
        family: family, name: "Checking", accountable_type: "Depository", currency: "USD", balance: 3_000
      }, opening_balance_date: Date.yesterday)
      debt = Account.create_and_sync({
        family: family, name: "Private debt", accountable_type: "OtherLiability", currency: "USD", balance: 2_500
      }, opening_balance_date: Date.yesterday)
      perform_enqueued_jobs(only: SyncJob)
      assert_equal 500, BalanceSheet.new(family, user: user).net_worth

      post transfers_path, params: {
        transfer: { from_account_id: checking.id, to_account_id: debt.id, date: Date.current, amount: 2_500 }
      }
      assert_redirected_to transactions_path
      perform_enqueued_jobs(only: SyncJob)

      assert_equal 500, checking.reload.balance
      assert_equal 0, debt.reload.balance
      assert_equal 500, BalanceSheet.new(family, user: user).net_worth
      totals = IncomeStatement.new(family, user: user).totals(date_range: Date.current..Date.current)
      assert_equal 0, totals.expense_money.amount
      assert_equal 0, totals.income_money.amount
    end
  end
end
