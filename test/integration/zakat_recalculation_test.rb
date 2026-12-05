require "test_helper"
require_relative "../support/zakat_test_data"

class ZakatRecalculationTest < ActionDispatch::IntegrationTest
  include ZakatTestData

  setup do
    ensure_tailwind_build
    @user = users(:empty)
    enable_zakat_preview(@user)
    @date = Date.current - 2
    @account = create_zakat_cash(@user, closing_on: @date)
    sync_zakat_account(@account)
    save_zakat_period(@user, @account, @date, policy: synthetic_zakat_policy)
    sign_in @user
  end

  test "backdated create, edit, date move, and delete refresh the same historical assessment" do
    assert_estimate 300
    post transactions_path, params: { entry: { account_id: @account.id, name: "Historical expense", date: (@date - 1).to_s,
      amount: "2000", currency: "USD", entryable_type: "Transaction" } }
    assert_response :redirect
    expense = @account.entries.find_by!(name: "Historical expense")

    get zakat_assessment_path(date: @date)
    assert_select "[role=status]", text: /updating financial history/i
    assert_nil calculate_zakat(@user, @date).estimated_amount
    perform_native_sync(@account)
    assert_estimate 250

    patch transaction_path(expense), params: { entry: { amount: "3000" } }
    assert_response :redirect
    perform_native_sync(@account)
    assert_estimate 225

    patch transaction_path(expense), params: { entry: { date: (@date + 1).to_s } }
    assert_response :redirect
    perform_native_sync(@account)
    assert_estimate 300

    patch transaction_path(expense), params: { entry: { date: (@date - 1).to_s } }
    assert_response :redirect
    perform_native_sync(@account)
    assert_estimate 225

    delete transaction_path(expense)
    assert_response :redirect
    perform_native_sync(@account)
    assert_estimate 300
  end

  test "a native CSV import changes history after its family and account jobs" do
    import = TransactionImport.create!(family: @user.family, account: @account, date_col_label: "date", amount_col_label: "amount",
      name_col_label: "name", date_format: "%Y-%m-%d", amount_type_strategy: "signed_amount", signage_convention: "inflows_negative",
      raw_file_str: "date,amount,name\n#{@date - 3},1500,Imported historical expense\n")

    ImportJob.perform_now(import)
    assert_predicate import.reload, :complete?
    assert_equal @date - 3, import.entries.sole.date
    perform_native_sync(@user.family)
    perform_native_sync(@account)
    assert_estimate "262.50"
  end

  test "updates the assessment after native balance reconciliation" do
    assert_predicate @account.reload.set_current_balance(13_000), :success?
    perform_native_sync(@account)
    assert_estimate 325
  end

  test "a temporary dip below Nisab and a recovery do not reset the confirmed lunar period" do
    @account.entries.create!(name: "Temporary spending", date: @date - 7, currency: "USD", amount: 6_000, entryable: Transaction.new).sync_account_later
    @account.entries.create!(name: "Recovered funds", date: @date - 6, currency: "USD", amount: -6_000, entryable: Transaction.new).sync_account_later
    perform_native_sync(@account)

    assert_equal BigDecimal("4000"), @account.balances.find_by!(date: @date - 7, currency: "USD").end_cash_balance
    assert_estimate 300
  end

  private
    def perform_native_sync(source)
      scheduled = source.syncs.pending.ordered.first!
      SyncJob.perform_now(scheduled)
      assert_predicate scheduled.reload, :completed? if source.is_a?(Account)
    end

    def assert_estimate(expected)
      result = calculate_zakat(@user, @date)
      assert_equal BigDecimal(expected.to_s), result.estimated_amount, result.reason_codes.inspect
      get zakat_assessment_path(date: @date)
      assert_response :success
      display = Regexp.escape(format("$%.2f", BigDecimal(expected.to_s)))
      assert_select "dd", text: /#{display}\b/
    end
end
