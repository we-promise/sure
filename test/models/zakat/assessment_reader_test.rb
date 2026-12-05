require "test_helper"
require_relative "../../support/zakat_test_data"

class Zakat::AssessmentReaderTest < ActiveSupport::TestCase
  include ZakatTestData

  test "reads an exact closing balance and declines to use current amounts for a missing date" do
    user = users(:empty)
    date = Date.current - 2
    account = create_zakat_cash(user, closing_on: date)
    sync_zakat_account(account)

    item = read_zakat(user, date).items.sole
    assert_equal BigDecimal("12000"), item.source_amount
    assert_equal :usable, item.data_state
    assert_nil item.ownership_share
    missing = read_zakat(user, Date.current).items.sole
    assert_nil missing.source_amount
    assert_includes missing.issues, :missing_balance
  end

  test "reads a post-anniversary assessment at its dated anniversary" do
    user = users(:empty)
    end_date = Date.current - 2
    account = create_zakat_cash(user, closing_on: end_date)
    sync_zakat_account(account)
    save_zakat_period(user, account, end_date)
    zakat_writer(user, Date.current).save_date(currency: "EUR", hawl_start_on: end_date - 354,
      lunar_anniversary_on: end_date, continuity_status: "confirmed_depletion")

    assessment = read_zakat(user, Date.current)
    assert_equal Date.current, assessment.requested_date
    assert_equal end_date, assessment.assessment_date
    assert_equal "USD", assessment.currency
    assert_equal "confirmed_no_depletion", assessment.eligibility.continuity
    assert_equal end_date - 354, assessment.history.start_snapshot.date
  end
end
