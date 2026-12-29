# frozen_string_literal: true

require "test_helper"

class OpenfeedAccount::LoanDetailsProcessorTest < ActiveSupport::TestCase
  setup do
    @openfeed_account = openfeed_accounts(:home_loan)
    @as_of = Date.new(2026, 9, 21)
    travel_to Time.utc(2026, 9, 24, 12)

    @loan = Loan.new(rate_type: "variable", interest_rate: 6.1, term_months: 360, start_date: Date.new(2024, 1, 1))
    account = @openfeed_account.openfeed_item.family.accounts.create!(
      name: "Mortgage", balance: 400_000, currency: "AUD", accountable: @loan
    )
    AccountProvider.create!(account: account, provider: @openfeed_account)
    @openfeed_account.reload
  end

  test "records a changed rate on the sync date" do
    detail rates: [ { "rate" => "0.0635" } ]

    process

    assert_equal({ "2026-09-21" => "6.35" }, schedule)
    assert_equal BigDecimal("6.1"), @loan.interest_rate
    assert_equal [ "openfeed" ], @loan.data_enrichments.where(attribute_name: "variable_rate_schedule").pluck(:source)
  end

  test "reads a rate sent as a percentage" do
    detail rates: [ { "rate" => "6.35" } ]

    process

    assert_equal({ "2026-09-21" => "6.35" }, schedule)
  end

  test "reads a rate of exactly one as one percent" do
    { "1" => "1.0", "1.0" => "1.0" }.each do |reported, recorded|
      @loan.update!(variable_rate_schedule: {})
      detail rates: [ { "rate" => reported } ]

      process

      assert_equal({ "2026-09-21" => recorded }, schedule, "reported as #{reported}")
    end
  end

  test "leaves out a rate under one that would be implausible as a fraction" do
    @loan.update!(rate_type: nil, interest_rate: nil)

    { "0.99" => nil, "0.31" => nil, "0.3" => 30 }.each do |reported, recorded|
      detail rates: [ { "rate" => reported } ]

      process

      assert_equal [ recorded ], [ @loan.reload.interest_rate ], "reported as #{reported}"
    end
  end

  test "does not record an unchanged rate" do
    detail rates: [ { "rate" => "0.061" } ]

    process

    assert_empty schedule
  end

  test "records a rate once however often it is reported" do
    [ @as_of, @as_of + 1 ].each do |date|
      detail rates: [ { "rate" => "0.0635" } ], fetched_at: date
      sync(as_of: date)
    end

    assert_equal({ "2026-09-21" => "6.35" }, schedule)
  end

  test "sets the base rate when the loan has none" do
    @loan.update!(interest_rate: nil)
    detail rates: [ { "rate" => "0.0635" } ]

    process

    assert_equal BigDecimal("6.35"), @loan.reload.interest_rate
    assert_empty schedule
  end

  test "writes no rate when the bank sends several rates" do
    detail rates: [ { "rate" => "0.0635" }, { "rate" => "0.0699" } ]

    assert_no_difference -> { DebugLogEntry.count } do
      assert_equal({ success: true }, sync)
    end

    assert_no_rate_written
  end

  test "writes no rate for a tiered entry" do
    detail rates: [ { "rate" => "0.0635", "tiers" => [ { "name" => "x" } ] } ]

    process

    assert_no_rate_written
  end

  test "takes a single rate whose tiers are empty or null" do
    [ nil, [] ].each do |tiers|
      @loan.update!(variable_rate_schedule: {})
      detail rates: [ { "rate" => "0.0635", "tiers" => tiers } ]

      process

      assert_equal({ "2026-09-21" => "6.35" }, schedule, "tiers: #{tiers.inspect}")
    end
  end

  test "ignores a rate that is not a rate" do
    [ "", "n/a", "-0.01", "150", nil ].each do |rate|
      detail rates: [ { "rate" => rate } ]

      assert_no_difference -> { DebugLogEntry.count } do
        process
      end

      assert_no_rate_written
    end
  end

  test "accepts a rate of zero" do
    @loan.update!(interest_rate: nil)
    detail rates: [ { "rate" => "0" } ]

    process

    assert_equal 0, @loan.reload.interest_rate
  end

  test "leaves a schedule the user has edited" do
    @loan.lock_attr!(:variable_rate_schedule)
    detail rates: [ { "rate" => "0.0635" } ]

    process

    assert_empty schedule
  end

  test "a corrected base rate alone does not stop a variable loan's rate change" do
    @loan.lock_attr!(:interest_rate)
    detail rates: [ { "rate" => "0.0635" } ]

    process

    assert_equal({ "2026-09-21" => "6.35" }, schedule)
    assert_equal BigDecimal("6.1"), @loan.interest_rate
  end

  test "leaves a fixed loan's rate" do
    @loan.update!(rate_type: "fixed")
    detail rates: [ { "rate" => "0.0635" } ]

    assert_no_difference -> { DebugLogEntry.count } do
      process
    end

    assert_no_rate_written
  end

  test "fills a fixed loan's missing rate" do
    @loan.update!(rate_type: "fixed", interest_rate: nil)
    detail rates: [ { "rate" => "0.0635" } ]

    process

    assert_equal BigDecimal("6.35"), @loan.reload.interest_rate
  end

  test "fills the base rate of a loan with no rate type" do
    @loan.update!(rate_type: nil, interest_rate: nil)
    detail rates: [ { "rate" => "0.0635" } ]
    process

    assert_equal BigDecimal("6.35"), @loan.reload.interest_rate
    assert_nil @loan.rate_type

    detail rates: [ { "rate" => "0.0699" } ]
    process

    assert_equal BigDecimal("6.35"), @loan.reload.interest_rate
    assert_empty schedule
  end

  test "writes no rate for a discount or penalty reported on its own" do
    @loan.update!(rate_type: nil, interest_rate: nil)

    %w[BUNDLE_DISCOUNT_FIXED BUNDLE_DISCOUNT_VARIABLE DISCOUNT INTRODUCTORY PENALTY].each do |rate_type|
      detail rates: [ { "rate" => "0.008", "rateType" => rate_type } ]

      process

      assert_nil @loan.reload.interest_rate, rate_type
    end
  end

  test "takes the rate type the bank names" do
    [
      [ nil, "VARIABLE", "variable" ],
      [ nil, "FIXED", "fixed" ],
      [ nil, "OTHER", nil ],
      [ "fixed", "VARIABLE", "fixed" ],
      [ "variable", "FIXED", "variable" ]
    ].each do |current, reported, expected|
      @loan.update!(rate_type: current, interest_rate: nil)
      detail rates: [ { "rate" => "0.0635", "rateType" => reported } ]

      process

      assert_equal [ expected, BigDecimal("6.35") ], @loan.reload.values_at(:rate_type, :interest_rate),
                   "#{current.inspect} reported as #{reported}"
    end
  end

  test "fills blank loan terms" do
    clear_terms
    detail loan: { "originalStartDate" => "2026-02-05", "originalLoanAmount" => "1640000.00", "loanEndDate" => "2056-02-05" }

    process

    assert_equal [ Date.new(2026, 2, 5), 1_640_000, 360 ], terms
  end

  test "counts only whole months" do
    clear_terms
    detail loan: { "originalStartDate" => "2026-02-05", "loanEndDate" => "2056-02-04" }

    process

    assert_equal 359, @loan.reload.term_months
  end

  test "counts the term from the loan's own start date" do
    [ { "originalStartDate" => "2026-02-05", "loanEndDate" => "2054-01-01" }, { "loanEndDate" => "2054-01-01" } ].each do |reported|
      @loan.update!(term_months: nil)
      detail loan: reported

      process

      assert_equal [ Date.new(2024, 1, 1), nil, 360 ], terms, reported.inspect
    end
  end

  test "never overwrites terms already recorded" do
    @loan.update!(initial_balance: 500_000)
    detail loan: { "originalStartDate" => "2026-02-05", "originalLoanAmount" => "1640000.00", "loanEndDate" => "2036-02-05" }

    process

    assert_equal [ Date.new(2024, 1, 1), 500_000, 360 ], terms
  end

  test "ignores terms that cannot be right" do
    start = Date.new(2026, 2, 5)
    too_long = (start + (Loan::Simulator::MAX_PERIODS + 1).months).iso8601

    [
      [ { "originalStartDate" => "2026-09-22", "loanEndDate" => "2056-09-22" }, [ nil, nil, nil ] ],
      [ { "originalLoanAmount" => "0" }, [ nil, nil, nil ] ],
      [ { "originalStartDate" => "2026-02-05", "loanEndDate" => "2025-02-05" }, [ start, nil, nil ] ],
      [ { "originalStartDate" => "2026-02-05", "loanEndDate" => too_long }, [ start, nil, nil ] ]
    ].each do |reported, expected|
      clear_terms
      detail loan: reported

      process

      assert_equal expected, terms, reported.inspect
    end
  end

  test "does nothing with details from an earlier sync" do
    clear_terms
    detail rates: [ { "rate" => "0.0635" } ], loan: { "originalStartDate" => "2026-02-05" }, fetched_at: @as_of - 1

    process

    assert_no_rate_written
    assert_equal [ nil, nil, nil ], terms
  end

  test "applies details from this sync when the family has no zone" do
    @loan.account.family.update!(timezone: nil)
    detail rates: [ { "rate" => "0.0635" } ], fetched_at: Time.utc(2026, 9, 20, 20)

    process

    assert_equal({ "2026-09-21" => "6.35" }, schedule)
  end

  test "dates a rate change by Sydney's calendar when the family has no zone" do
    @loan.account.family.update!(timezone: nil)

    travel_to Time.utc(2026, 9, 20, 20)
    detail rates: [ { "rate" => "0.0635" } ], fetched_at: Time.current
    @openfeed_account.openfeed_item.process_accounts

    assert_equal({ "2026-09-21" => "6.35" }, schedule)
  end

  test "does nothing for an account that is not a loan" do
    openfeed_account = openfeed_accounts(:everyday)
    AccountProvider.create!(account: accounts(:depository), provider: openfeed_account)
    openfeed_account.reload.upsert_account_details!({ "lendingRates" => [ { "rate" => "0.0635" } ] }, fetched_at: @as_of)

    assert_no_difference [ "DebugLogEntry.count", "DataEnrichment.count" ] do
      OpenfeedAccount::LoanDetailsProcessor.new(openfeed_account, as_of: @as_of).process
    end
  end

  test "logs a rate the loan refuses" do
    @loan.update!(start_date: @as_of + 1)
    detail rates: [ { "rate" => "0.0635" } ]

    assert_difference -> { DebugLogEntry.where(provider_key: "openfeed").count }, 1 do
      process
    end

    loan = @openfeed_account.current_account.accountable
    assert_empty loan.errors
    assert_not loan.changed?
    assert_no_rate_written
    assert_equal [ "variable_rate_schedule" ], refused_attributes
  end

  test "a refused start date does not block the rate" do
    @loan.account.set_opening_anchor_balance(balance: 400_000, date: Date.new(2025, 1, 1))
    @loan.update!(start_date: nil, variable_rate_schedule: { "2026-01-01" => "6.2" })
    detail rates: [ { "rate" => "0.0635" } ], loan: { "originalStartDate" => "2026-02-05" }

    process

    assert_equal({ "2026-01-01" => "6.2", "2026-09-21" => "6.35" }, schedule)
    assert_nil @loan.start_date
    assert_equal [ "start_date" ], refused_attributes
  end

  test "a loan details error does not fail the account" do
    detail rates: [ { "rate" => "0.0635" } ]
    @openfeed_account.update!(
      current_balance: -390_000,
      raw_transactions_payload: [ { transactionId: "t1", amount: "-12.50", transactionDate: "2026-09-20" } ]
    )
    Loan.any_instance.stubs(:variable_rate_update_for).raises(StandardError, "secret payload value")

    assert_difference -> { DebugLogEntry.where(provider_key: "openfeed").count }, 1 do
      assert_equal({ success: true }, sync)
    end

    account = @loan.reload.account
    assert_equal 390_000, account.balance
    assert_equal 1, account.entries.where(source: "openfeed").count

    entry = DebugLogEntry.where(provider_key: "openfeed").recent.first
    assert_equal "StandardError", entry.metadata["error_class"]
    assert_no_match(/secret/, entry.attributes.to_s)
  end

  private

    def detail(rates: nil, loan: nil, fetched_at: @as_of)
      @openfeed_account.upsert_account_details!({ "lendingRates" => rates, "loan" => loan }.compact, fetched_at: fetched_at)
    end

    def process
      OpenfeedAccount::LoanDetailsProcessor.new(@openfeed_account.reload, as_of: @as_of).process
    end

    def sync(as_of: @as_of)
      OpenfeedAccount::Processor.new(@openfeed_account.reload, as_of: as_of).process
    end

    def schedule
      @loan.reload.variable_rate_schedule
    end

    def clear_terms
      @loan.reload.update!(start_date: nil, initial_balance: nil, term_months: nil)
    end

    def terms
      @loan.reload.then { |loan| [ loan.start_date, loan.initial_balance, loan.term_months ] }
    end

    def refused_attributes
      DebugLogEntry.where(provider_key: "openfeed").sole.metadata["attributes"]
    end

    def assert_no_rate_written
      assert_empty schedule
      assert_equal BigDecimal("6.1"), @loan.interest_rate
    end
end
