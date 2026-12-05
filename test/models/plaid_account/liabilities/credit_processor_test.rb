require "test_helper"

class PlaidAccount::Liabilities::CreditProcessorTest < ActiveSupport::TestCase
  setup do
    @plaid_account = plaid_accounts(:one)
    @plaid_account.update!(
      plaid_type: "credit",
      plaid_subtype: "credit_card"
    )

    @plaid_account.current_account.update!(
      accountable: CreditCard.new,
    )
  end

  test "updates credit card minimum payment and APR from Plaid data" do
    @plaid_account.update!(raw_liabilities_payload: {
      credit: {
        minimum_payment_amount: 100,
        aprs: [ { apr_percentage: 15.0 } ]
      }
    })

    processor = PlaidAccount::Liabilities::CreditProcessor.new(@plaid_account)
    processor.process

    assert_equal 100, @plaid_account.current_account.credit_card.minimum_payment
    assert_equal 15.0, @plaid_account.current_account.credit_card.apr
  end

  test "records the minimum it writes as Plaid's" do
    process_credit(minimum_payment_amount: 100)

    card = @plaid_account.current_account.credit_card
    enrichment = card.data_enrichments.find_by(attribute_name: "minimum_payment")
    assert_equal "plaid", enrichment&.source
    assert_equal 100, card.minimum_payment
  end

  test "marks a minimum the card already holds as Plaid's" do
    card = @plaid_account.current_account.credit_card
    card.update!(minimum_payment: 100)

    process_credit(minimum_payment_amount: 100)

    enrichment = card.data_enrichments.find_by(attribute_name: "minimum_payment", source: "plaid")
    assert_equal 100, enrichment&.value
  end

  test "a refused cycle update does not stop a new minimum" do
    card = @plaid_account.current_account.credit_card
    card.update!(minimum_payment: 90)
    PlaidAccount::Liabilities::CreditProcessor.any_instance.stubs(:day_of_month).returns(40)

    assert_no_difference -> { DebugLogEntry.where(message: "Plaid card minimum payment refused by the model").count } do
      process_credit(minimum_payment_amount: 100, last_statement_issue_date: "2025-05-19", next_payment_due_date: "2025-06-19")
    end

    card.reload
    assert_equal 100, card.minimum_payment
    assert_nil card.due_day
  end

  test "replaces a minimum typed by hand and keeps it when Plaid sends none" do
    card = @plaid_account.current_account.credit_card
    card.update!(minimum_payment: 90)
    card.lock_attr!(:minimum_payment)

    process_credit(minimum_payment_amount: 100)
    assert_equal 100, card.reload.minimum_payment

    process_credit(aprs: [ { apr_percentage: 15.0 } ])
    assert_equal 100, card.reload.minimum_payment
  end

  test "a minimum the card refuses is logged" do
    @plaid_account.current_account.credit_card.update_column(:minimum_payment_floor, -5)
    CreditCard.any_instance.stubs(:minimum_payment_floor_changed?).returns(true)

    assert_difference -> { DebugLogEntry.where(message: "Plaid card minimum payment refused by the model").count }, 1 do
      process_credit(minimum_payment_amount: 100)
    end

    assert_nil @plaid_account.current_account.credit_card.reload.minimum_payment
  end

  test "a minimum beyond the column's range is logged as refused and the sync continues" do
    card = @plaid_account.current_account.credit_card

    assert_difference -> { DebugLogEntry.where(message: "Plaid card minimum payment refused by the model").count }, 1 do
      assert_nothing_raised { process_credit(minimum_payment_amount: 1_000_000_000, last_statement_issue_date: "2025-05-19") }
    end

    card.reload
    assert_nil card.minimum_payment
    assert_equal 19, card.statement_close_day
  end

  test "a refused cycle update is not logged as a refused minimum" do
    card = @plaid_account.current_account.credit_card
    card.update!(minimum_payment: 100)
    card.update_column(:minimum_payment_floor, -5)
    CreditCard.any_instance.stubs(:minimum_payment_floor_changed?).returns(true)

    assert_no_difference -> { DebugLogEntry.where(message: "Plaid card minimum payment refused by the model").count } do
      process_credit(minimum_payment_amount: 100, last_statement_issue_date: "2025-05-19")
    end
  end

  test "a null minimum after a newer statement falls back to the percentage" do
    card = @plaid_account.current_account.credit_card
    card.update!(minimum_payment_percent: 2, minimum_payment_floor: 20)
    statement = Money.new(BigDecimal("2242.12"), "USD")
    as_of = Date.new(2025, 12, 20)

    process_credit(minimum_payment_amount: 120, last_statement_issue_date: "2025-11-10")
    process_credit(minimum_payment_amount: nil, last_statement_issue_date: "2025-12-11")

    card.reload
    assert_equal 120, card.minimum_payment
    assert_not card.provider_reported_minimum?(as_of: as_of)
    assert_equal Money.new(44.84, "USD"), card.minimum_payment_for(statement, as_of: as_of)
  end

  test "an unchanged negative Plaid minimum leaves the percentage in place" do
    card = @plaid_account.current_account.credit_card
    card.update!(minimum_payment_percent: 2, minimum_payment_floor: 20)
    card.update_column(:minimum_payment, -5)
    statement = Money.new(BigDecimal("2242.12"), "USD")
    as_of = Date.new(2025, 11, 20)

    process_credit(minimum_payment_amount: -5, last_statement_issue_date: "2025-11-10")

    card.reload
    assert_equal(-5, card.minimum_payment)
    assert_not card.provider_reported_minimum?(as_of: as_of)
    assert_equal Money.new(44.84, "USD"), card.minimum_payment_for(statement, as_of: as_of)
  end

  test "a minimum Plaid reports again, or anew, for the latest statement stays the bank's" do
    card = @plaid_account.current_account.credit_card
    card.update!(minimum_payment_percent: 2, minimum_payment_floor: 20)
    statement = Money.new(BigDecimal("2242.12"), "USD")

    process_credit(minimum_payment_amount: 120, last_statement_issue_date: "2025-11-10")
    process_credit(minimum_payment_amount: 120, last_statement_issue_date: "2025-11-10")
    assert card.reload.provider_reported_minimum?(as_of: Date.new(2025, 11, 20))
    assert_equal Money.new(120, "USD"), card.minimum_payment_for(statement, as_of: Date.new(2025, 11, 20))

    process_credit(minimum_payment_amount: 130, last_statement_issue_date: "2025-12-10")
    assert card.reload.provider_reported_minimum?(as_of: Date.new(2025, 12, 20))
    assert_equal Money.new(130, "USD"), card.minimum_payment_for(statement, as_of: Date.new(2025, 12, 20))
  end

  test "does nothing when liability data absent" do
    @plaid_account.update!(raw_liabilities_payload: {})
    processor = PlaidAccount::Liabilities::CreditProcessor.new(@plaid_account)
    processor.process

    assert_nil @plaid_account.current_account.credit_card.minimum_payment
    assert_nil @plaid_account.current_account.credit_card.apr
    assert_nil @plaid_account.current_account.credit_card.statement_close_day
    assert_nil @plaid_account.current_account.credit_card.due_day
  end

  test "records the statement cycle from the last issue date and next due date" do
    process_credit(
      minimum_payment_amount: 100,
      aprs: [ { apr_percentage: 15.0 } ],
      last_statement_issue_date: "2025-05-19",
      next_payment_due_date: "2025-06-19"
    )

    card = @plaid_account.current_account.credit_card
    assert_equal 19, card.statement_close_day
    assert_equal 19, card.due_day
  end

  test "a cycle already set by hand survives a sync" do
    process_credit(
      last_statement_issue_date: "2025-05-19",
      next_payment_due_date: "2025-06-19"
    )
    @plaid_account.current_account.credit_card.update!(statement_close_day: 3, due_day: 21)

    process_credit(
      last_statement_issue_date: "2025-07-02",
      next_payment_due_date: "2025-07-23"
    )

    card = @plaid_account.current_account.credit_card
    assert_equal 3, card.statement_close_day
    assert_equal 21, card.due_day
  end

  test "one half of the cycle can be filled in without the other" do
    process_credit(last_statement_issue_date: "2025-05-19")

    card = @plaid_account.current_account.credit_card
    assert_equal 19, card.statement_close_day
    assert_nil card.due_day
  end

  test "an unparseable statement date does not fail the sync" do
    process_credit(
      minimum_payment_amount: 100,
      aprs: [ { apr_percentage: 15.0 } ],
      last_statement_issue_date: "not-a-date"
    )

    card = @plaid_account.current_account.credit_card
    assert_nil card.statement_close_day
    assert_equal 100, card.minimum_payment
    assert_equal 15.0, card.apr
  end

  private
    def process_credit(payload)
      @plaid_account.update!(raw_liabilities_payload: { credit: payload })
      PlaidAccount::Liabilities::CreditProcessor.new(@plaid_account).process
    end
end
