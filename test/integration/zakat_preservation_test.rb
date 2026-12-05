require "test_helper"
require_relative "../support/zakat_test_data"

class ZakatPreservationTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include ZakatTestData

  test "reading and annotating a cash balance leaves native finance rows and jobs unchanged" do
    ensure_tailwind_build
    user = users(:empty)
    enable_zakat_preview(user)
    date = Date.current - 2
    account = create_zakat_cash(user, closing_on: date)
    sync_zakat_account(account)
    sign_in user
    user.family.update!(auto_sync_on_login: true)

    original_balance = account.balances.find_by!(date: date, currency: "USD").attributes
    original_entries = account.entries.order(:id).map(&:attributes)
    original_account = account.reload.attributes
    assert_no_enqueued_jobs(only: SyncJob) do
      get zakat_assessment_path(date: date)
      assert_response :success
      patch zakat_asset_input_path(account), params: { zakat: confirmed_zakat_cash.merge(as_of: date.to_s, revision: "0") }
      assert_response :see_other
    end

    assert_equal original_balance, account.balances.find_by!(date: date, currency: "USD").attributes
    assert_equal original_entries, account.entries.order(:id).map(&:attributes)
    assert_equal original_account, account.reload.attributes
  end

  test "same-date funds movements between owned accounts do not add to the cash subtotal" do
    user = users(:empty)
    date = Date.current - 2
    first = create_zakat_cash(user, closing_on: date)
    second = create_zakat_cash(user, closing_on: date, opening: 2_000, inflow: 500)

    first.entries.create!(name: "Cash transfer out", date:, currency: "USD", amount: 3_000, entryable: Transaction.new)
    second.entries.create!(name: "Cash transfer in", date:, currency: "USD", amount: -3_000, entryable: Transaction.new)
    [ first, second ].each do |account|
      sync_zakat_account(account)
      zakat_writer(user, date).save_asset(account.id, confirmed_zakat_cash)
    end

    result = calculate_zakat(user, date)
    assert_equal [ BigDecimal("5500"), BigDecimal("9000") ], result.breakdown.map(&:included_amount).sort
    assert_equal BigDecimal("14500"), result.supported_subtotal
  end
end
