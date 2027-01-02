require "test_helper"

class LoanTest < ActiveSupport::TestCase
  # Leverage is what the down payment is FOR: 80,000 borrowed against 20,000 put
  # in is 4x, and the same loan against 5,000 is 16x. Bands are read off the
  # ratio rather than stored, so a loan re-read after an edit cannot disagree
  # with its own figure.
  test "leverage is the borrowed amount over the down payment" do
    loan = build_loan_account(balance: 80_000, down_payment: 20_000).loan

    assert_in_delta 4.0, loan.initial_leverage_ratio, 0.001
    assert_equal :conservative, loan.leverage_band, "4x sits on the conservative boundary"

    loan.down_payment = 5_000
    assert_in_delta 16.0, loan.initial_leverage_ratio, 0.001
    assert_equal :high, loan.leverage_band
  end

  test "a moderate loan lands in the middle band" do
    loan = build_loan_account(balance: 80_000, down_payment: 16_000).loan

    assert_in_delta 5.0, loan.initial_leverage_ratio, 0.001
    assert_equal :moderate, loan.leverage_band
  end

  # No deposit recorded is not a deposit of zero: a loan nobody has told us
  # about is not infinitely leveraged, and a view must be able to tell the two
  # apart to decide whether to show the figure at all.
  test "a loan with no down payment recorded has no leverage figure" do
    loan = build_loan_account(balance: 80_000, down_payment: nil).loan

    assert_nil loan.initial_leverage_ratio
    assert_nil loan.leverage_band

    loan.down_payment = 0
    assert_nil loan.initial_leverage_ratio, "zero is not a deposit either"
  end

  # Imports can open a loan at a negative valuation. That is no amount borrowed
  # to measure a deposit against, and a ratio from it has no band to name.
  test "a negative opening balance has no leverage figure" do
    loan = loans(:one)
    loan.down_payment = 100_000
    loan.stubs(:original_balance).returns(Money.new(-500_000, "USD"))

    assert_nil loan.initial_leverage_ratio
    assert_nil loan.leverage_band
  end

  # 80,000 borrowed against a 20,000 deposit is a 100,000 purchase. The ratio
  # follows the balance down as the loan is repaid, but the price stays put.
  test "loan-to-value is today's balance over the purchase price" do
    loan = build_loan_account(balance: 80_000, down_payment: 20_000).loan
    loan.initial_balance = 80_000

    assert_in_delta 80.0, loan.loan_to_value_percentage, 0.001

    loan.account.balance = 60_000
    assert_in_delta 60.0, loan.loan_to_value_percentage, 0.001

    loan.account.balance = -50
    assert_equal 0, loan.loan_to_value_percentage, "an overpaid loan owes nothing against the price"
  end

  test "loan-to-value is unknown, not zero, without a balance" do
    loan = build_loan_account(balance: 80_000, down_payment: 20_000).loan
    loan.initial_balance = 80_000
    loan.account.balance = nil

    assert_nil loan.loan_to_value_percentage
  end

  test "loan-to-value needs a down payment and an amount borrowed" do
    loan = build_loan_account(balance: 80_000, down_payment: nil).loan
    loan.initial_balance = 80_000
    assert_nil loan.loan_to_value_percentage

    loan.down_payment = 0
    assert_nil loan.loan_to_value_percentage, "zero is not a deposit either"

    loan.down_payment = 20_000
    loan.initial_balance = -500_000
    assert_nil loan.loan_to_value_percentage
  end

  # An import without a principal opens the account at whatever was still owed
  # that day, which is no basis for a purchase price.
  test "loan-to-value does not take the first valuation for the amount borrowed" do
    account = build_loan_account(balance: 60_000, down_payment: 20_000)
    account.entries.create!(
      name: "Opening balance", date: 1.month.ago.to_date, amount: 60_000, currency: "USD",
      entryable: Valuation.new(kind: "opening_anchor")
    )

    assert account.loan.initial_leverage_ratio.present?
    assert_nil account.loan.loan_to_value_percentage
  end

  test "rejects a negative down payment or insurance rate" do
    loan = Loan.new(down_payment: -1, insurance_rate: -1, insurance_rate_type: "nonsense")

    assert_not loan.valid?
    assert_includes loan.errors[:down_payment], "must be greater than or equal to 0"
    assert_includes loan.errors[:insurance_rate], "must be greater than or equal to 0"
    assert_includes loan.errors[:insurance_rate_type], "is not included in the list"
  end

  test "rejects invalid subtype" do
    loan = Loan.new(subtype: "invalid")

    assert_not loan.valid?
    assert_includes loan.errors[:subtype], "is not included in the list"
  end

  test "calculates correct monthly payment for fixed rate loan" do
    loan_account = Account.create! \
      family: families(:dylan_family),
      name: "Mortgage Loan",
      balance: 500000,
      currency: "USD",
      accountable: Loan.create!(
        subtype: "mortgage",
        interest_rate: 3.5,
        term_months: 360,
        rate_type: "fixed"
      )

    assert_equal BigDecimal("2245.22"), loan_account.loan.monthly_payment.amount
  end

  test "monthly payment is zero for a non-positive term" do
    loan_account = Account.create! \
      family: families(:dylan_family),
      name: "Backwards Loan",
      balance: 500000,
      currency: "USD",
      accountable: Loan.create!(
        subtype: "mortgage",
        interest_rate: 3.5,
        term_months: -360,
        rate_type: "fixed"
      )

    assert_equal 0, loan_account.loan.monthly_payment.amount
    assert_not loan_account.loan.amortizable?
  end

  # A fixed loan with no rate cannot be scheduled and has no payment, while one
  # whose payment rounds to zero still has one. Callers tell them apart with
  # `.present?`. A non-positive balance or term returns Money 0 by design, as
  # the test above pins.
  test "a fixed loan with no rate has no monthly payment while one rounding to zero does" do
    rateless = Account.create! \
      family: families(:dylan_family),
      name: "Rateless Mortgage",
      balance: 500000,
      currency: "USD",
      accountable: Loan.create!(subtype: "mortgage", interest_rate: nil, term_months: 360, rate_type: "fixed", start_date: Date.new(2024, 1, 1))
    rounds_to_zero = Account.create! \
      family: families(:dylan_family),
      name: "Interest-free Loan",
      balance: 1,
      currency: "USD",
      accountable: Loan.create!(subtype: "mortgage", interest_rate: 0, term_months: 360, rate_type: "fixed", start_date: Date.new(2024, 1, 1))

    assert_not rateless.loan.amortizable?, "premise: a loan with no rate cannot be scheduled"
    assert rounds_to_zero.loan.amortizable?, "premise: a 0% loan with a term can be scheduled"

    assert_nil rateless.loan.monthly_payment
    assert_equal Money.new(0, "USD"), rounds_to_zero.loan.monthly_payment
    assert rounds_to_zero.loan.monthly_payment.present?
  end

  # Reversed in part by #104: a variable loan now has a schedule. It still has
  # no single monthly payment, because it does not have one -- quoting the
  # payment it opened with would present a stale figure as a current one.
  test "variable rate loans have a schedule but no single monthly payment" do
    account = Account.create! \
      family: families(:dylan_family),
      name: "Variable Mortgage",
      balance: 500000,
      currency: "USD",
      accountable: Loan.create!(subtype: "mortgage", interest_rate: 3.5, term_months: 360, rate_type: "variable")

    assert_equal account, account.loan.account, "validating a Loan before attaching its Account must not cache a missing association"
    assert account.loan.amortizable?
    assert_not_nil account.loan.amortization_schedule
    assert_nil account.loan.monthly_payment
  end

  # #100 decision 8: a provider writes its own vocabulary straight into
  # rate_type (Plaid's mortgage payload says "arm", others capitalise), and a
  # loan whose rate can move is variable whatever the word for it. Only a
  # blank rate type says nothing at all.
  test "any non-blank rate type other than fixed is a variable, amortizable loan" do
    [ "arm", "Variable" ].each do |provider_rate_type|
      account = Account.create! \
        family: families(:dylan_family),
        name: "Provider Mortgage",
        balance: 500000,
        currency: "USD",
        accountable: Loan.create!(subtype: "mortgage", interest_rate: 3.5, term_months: 360, rate_type: provider_rate_type)

      assert account.loan.variable_rate_type?, "#{provider_rate_type.inspect} should read as variable"
      assert account.loan.amortizable?, "#{provider_rate_type.inspect} should amortize"
      assert_nil account.loan.monthly_payment, "a variable loan has no single monthly payment"
    end

    [ nil, "" ].each do |blank|
      account = Account.create! \
        family: families(:dylan_family),
        name: "Untyped Mortgage",
        balance: 500000,
        currency: "USD",
        accountable: Loan.create!(subtype: "mortgage", interest_rate: 3.5, term_months: 360, rate_type: blank)

      assert_not account.loan.variable_rate_type?, "#{blank.inspect} says nothing about the rate"
      assert_not account.loan.amortizable?, "#{blank.inspect} must not amortize"
    end
  end

  test "a loan with no account is not amortizable rather than raising" do
    assert_not Loan.new(interest_rate: 3.5, term_months: 360, rate_type: "variable").amortizable?
    assert_not Loan.new(interest_rate: 3.5, term_months: 360, rate_type: "fixed").amortizable?
  end

  test "a start date in the future is rejected, today and blank are not" do
    loan = Loan.new(subtype: "mortgage", interest_rate: 6, term_months: 12, rate_type: "fixed")

    loan.start_date = Date.current + 1
    assert_not loan.valid?
    assert loan.errors.of_kind?(:start_date, :less_than_or_equal_to)

    loan.start_date = Date.current
    assert loan.valid?

    loan.start_date = nil
    assert loan.valid?
  end

  # An imported loan is the case where what was borrowed and what has been seen
  # are different numbers. Plaid sends `origination_principal_amount`, which
  # lands in `initial_balance`; the first valuation the account carries is
  # whatever the balance was on the day it was linked, years of repayments in.
  #
  # 20,000 borrowed, 10,000 outstanding, 5,000 deposit, a level-term policy at
  # 0.36% a year. Every figure below was measured against the 10,000 before
  # this: the schedule amortised half a loan, the borrower had repaid "none" of
  # it, the deposit looked twice as effective as it was, and the premium was
  # half what the policy charges.
  # Four separate tests rather than four assertions, so each figure is observed
  # to fail on its own: one of them failing first would otherwise hide the rest.
  test "the principal is the recorded one, not the first tracked balance" do
    loan = build_imported_loan_account.loan

    assert_equal 20_000, loan.original_balance.amount
  end

  test "the schedule amortises what was borrowed" do
    loan = build_imported_loan_account.loan

    repaid = loan.amortization_schedule.payments.sum(BigDecimal("0")) { |payment| payment.principal.amount }

    assert_in_delta 20_000, repaid, 1, "half a loan was being amortised"
  end

  test "repaid is measured against what was borrowed" do
    loan = build_imported_loan_account.loan

    assert_in_delta 0.5, loan.balance_paid_ratio, 0.0001, "10,000 outstanding on 20,000 borrowed is half repaid"
  end

  test "leverage is measured against what was borrowed" do
    loan = build_imported_loan_account.loan

    assert_in_delta 4.0, loan.initial_leverage_ratio, 0.001, "20,000 against a 5,000 deposit"
  end

  test "a level-term premium is charged on what was borrowed" do
    loan = build_imported_loan_account.loan

    assert_equal 6, Loan::Insurance.for(loan).premium_for(1).amount.amount, "0.36% a year on 20,000"
  end

  # The fallback, which is every loan created here: no principal is recorded
  # separately from the opening valuation, and the two must not disagree.
  test "a loan with no recorded principal still reads its first valuation" do
    loan = build_loan_account(balance: 80_000, down_payment: 20_000).loan

    assert_nil loan.initial_balance
    assert_equal 80_000, loan.original_balance.amount
  end

  # An import can write either, and neither is an amount borrowed, so both fall
  # back rather than producing a zero or a negative principal.
  test "a zero or negative recorded principal falls back to the first valuation" do
    account = build_loan_account(balance: 80_000, down_payment: 20_000)

    account.loan.update!(initial_balance: 0)
    assert_equal 80_000, account.loan.reload.original_balance.amount

    account.loan.update!(initial_balance: -5_000)
    assert_equal 80_000, account.loan.reload.original_balance.amount
  end

  # The dated-rate rule every provider that reports a variable rate applies.
  # The loan answers what should be written; the provider's writer writes it.
  test "variable_rate_update_for sets the base rate on a first sighting" do
    loan = Loan.new(rate_type: "variable", interest_rate: nil)

    assert_equal({ interest_rate: BigDecimal("5.2") },
                 loan.variable_rate_update_for(5.2, as_of: Date.new(2026, 1, 15)))
  end

  test "variable_rate_update_for dates a moved rate to as_of, not today" do
    loan = Loan.new(rate_type: "variable", interest_rate: 4.5)

    update = loan.variable_rate_update_for(5.2, as_of: Date.new(2026, 1, 15))

    assert_equal({ "2026-01-15" => "5.2" }, update[:variable_rate_schedule])
    assert_not update.key?(:interest_rate), "the base rate must not move"
  end

  test "variable_rate_update_for keeps the rows already on the schedule" do
    loan = Loan.new(rate_type: "variable", interest_rate: 4.5,
                    variable_rate_schedule: { "2025-06-01" => "4.8" })

    update = loan.variable_rate_update_for(5.2, as_of: Date.new(2026, 1, 15))

    assert_equal({ "2025-06-01" => "4.8", "2026-01-15" => "5.2" }, update[:variable_rate_schedule])
  end

  test "variable_rate_update_for records nothing when the rate in force is unchanged" do
    loan = Loan.new(rate_type: "variable", interest_rate: 4.5,
                    variable_rate_schedule: { "2025-06-01" => "5.125" })

    # A four-place reading of the three-place stored rate is not a change.
    assert_nil loan.variable_rate_update_for(BigDecimal("5.1249"), as_of: Date.new(2026, 1, 15))
  end

  test "variable_rate_update_for records nothing when the as_of row already holds the rate" do
    loan = Loan.new(rate_type: "variable", interest_rate: 4.5,
                    variable_rate_schedule: { "2026-01-15" => "5.2" })

    assert_nil loan.variable_rate_update_for(5.2, as_of: Date.new(2026, 1, 15))
  end

  # A provider's own word for a moving rate ("arm") is variable, as
  # Loan#variable_rate_type? reads it.
  test "variable_rate_update_for treats a provider's rate type as variable" do
    loan = Loan.new(rate_type: "arm", interest_rate: 4.5)

    assert_equal({ "2026-01-15" => "5.2" },
                 loan.variable_rate_update_for(5.2, as_of: Date.new(2026, 1, 15))[:variable_rate_schedule])
  end

  test "variable_rate_update_for leaves a fixed loan to its caller" do
    loan = Loan.new(rate_type: "fixed", interest_rate: 4.5)

    assert_nil loan.variable_rate_update_for(5.2, as_of: Date.new(2026, 1, 15))
  end

  # The form rejects a rate outside 0..MAX_INTEREST_RATE, and nothing in the
  # model checks a schedule written any other way, so the rule every provider
  # shares carries the same bound.
  test "variable_rate_update_for records nothing for a rate outside the form's bounds" do
    as_of = Date.new(2026, 1, 15)
    moved = Loan.new(rate_type: "variable", interest_rate: 4.5)
    first = Loan.new(rate_type: "variable", interest_rate: nil)

    [ -0.001, Loan::MAX_INTEREST_RATE + 0.001, BigDecimal("Infinity"), BigDecimal("NaN") ].each do |rate|
      assert_nil moved.variable_rate_update_for(rate, as_of: as_of), "#{rate} was dated as a change"
      assert_nil first.variable_rate_update_for(rate, as_of: as_of), "#{rate} was set as the base rate"
    end
  end

  # The bound is checked before the three-place rounding, which would
  # otherwise carry a reading just outside it onto 0 or 100.
  test "variable_rate_update_for checks the bound before rounding" do
    as_of = Date.new(2026, 1, 15)
    moved = Loan.new(rate_type: "variable", interest_rate: 4.5)
    first = Loan.new(rate_type: "variable", interest_rate: nil)

    [ BigDecimal("-0.0004"), BigDecimal("100.0004") ].each do |rate|
      assert_nil moved.variable_rate_update_for(rate, as_of: as_of), "#{rate.to_s("F")} was dated as a change"
      assert_nil first.variable_rate_update_for(rate, as_of: as_of), "#{rate.to_s("F")} was set as the base rate"
    end
  end

  # A reading inside the bound that rounds onto it is still a rate.
  test "variable_rate_update_for rounds an in-bound reading after checking it" do
    as_of = Date.new(2026, 1, 15)

    assert_equal({ "2026-01-15" => "100.0" },
                 Loan.new(rate_type: "variable", interest_rate: 4.5)
                     .variable_rate_update_for(BigDecimal("99.9996"), as_of: as_of)[:variable_rate_schedule])
    assert_equal({ interest_rate: BigDecimal("100") },
                 Loan.new(rate_type: "variable", interest_rate: nil)
                     .variable_rate_update_for(BigDecimal("99.9996"), as_of: as_of))
  end

  # A provider's rate is external input. One that is not a number is ignored
  # like one out of bounds, rather than raising and costing the sync the
  # other terms it reported.
  test "variable_rate_update_for records nothing for a rate that is not a number" do
    as_of = Date.new(2026, 1, 15)
    moved = Loan.new(rate_type: "variable", interest_rate: 4.5)
    first = Loan.new(rate_type: "variable", interest_rate: nil)

    [ "n/a", "", "5.2%", true ].each do |rate|
      assert_nil moved.variable_rate_update_for(rate, as_of: as_of), "#{rate.inspect} was dated as a change"
      assert_nil first.variable_rate_update_for(rate, as_of: as_of), "#{rate.inspect} was set as the base rate"
    end
  end

  test "variable_rate_update_for accepts both ends of the form's bounds" do
    as_of = Date.new(2026, 1, 15)
    loan = Loan.new(rate_type: "variable", interest_rate: 4.5)

    assert_equal({ "2026-01-15" => "0.0" }, loan.variable_rate_update_for(0, as_of: as_of)[:variable_rate_schedule])
    assert_equal({ "2026-01-15" => "100.0" },
                 loan.variable_rate_update_for(Loan::MAX_INTEREST_RATE, as_of: as_of)[:variable_rate_schedule])
  end

  test "a balance input change during a running sync requests a full follow-up" do
    account = build_loan_account(balance: 80_000, down_payment: 20_000)
    sync = Sync.create!(syncable: account, status: :syncing)

    assert_no_difference -> { Sync.where(syncable: account).count } do
      account.loan.update!(principal_only_transfers: true)
    end

    assert sync.reload.full_resync_requested?
  end

  test "a balance input change with no running sync starts a sync" do
    account = build_loan_account(balance: 80_000, down_payment: 20_000)

    assert_difference -> { Sync.where(syncable: account).count }, 1 do
      account.loan.update!(principal_only_transfers: true)
    end
  end

  test "a balance input change ignores a syncing sync outside the visible window" do
    account = build_loan_account(balance: 80_000, down_payment: 20_000)
    sync = Sync.create!(syncable: account, status: :syncing, created_at: Sync::VISIBLE_FOR.ago - 1.minute)

    assert_difference -> { Sync.where(syncable: account).count }, 1 do
      account.loan.update!(principal_only_transfers: true)
    end

    assert_not sync.reload.full_resync_requested?
  end

  test "a balance input change ignores a cancel-requested sync" do
    account = build_loan_account(balance: 80_000, down_payment: 20_000)
    sync = Sync.create!(syncable: account, status: :syncing, cancel_requested_at: Time.current)

    assert_difference -> { Sync.where(syncable: account).count }, 1 do
      account.loan.update!(principal_only_transfers: true)
    end

    assert_not sync.reload.full_resync_requested?
  end

  test "a term change starts a sync, because the replay reads the schedule" do
    account = build_running_loan_account

    assert_difference -> { Sync.where(syncable: account).count }, 1 do
      account.loan.update!(term_change_rows: [ { effective_date: Date.current.iso8601, extra_repayment: "5000", payment_after: "recalculate" } ])
    end
  end

  test "resubmitting the same term changes starts no sync" do
    account = build_running_loan_account
    rows = [ { effective_date: Date.current.iso8601, extra_repayment: "5000", balance: "", payment: "", payment_after: "recalculate" } ]
    account.loan.update!(term_change_rows: rows)
    loan = Loan.find(account.loan.id)

    assert_no_difference -> { Sync.where(syncable: account).count } do
      loan.update!(term_change_rows: rows)
    end
  end

  test "changing a stored term change starts a sync" do
    account = build_running_loan_account
    account.loan.term_changes.create!(effective_date: Date.current, extra_repayment: 5_000, payment_after: "recalculate")

    assert_difference -> { Sync.where(syncable: account).count }, 1 do
      Loan.find(account.loan.id).update!(term_change_rows: [ { effective_date: Date.current.iso8601, extra_repayment: "6000", payment_after: "recalculate" } ])
    end
  end

  test "a fixed-until date on its own starts no sync, because the schedule does not read it" do
    account = build_running_loan_account
    origin = account.loan.origination_date
    account.loan.update!(term_change_rows: [ { effective_date: (Date.current - 1.month).iso8601, payment: "900" } ])

    assert_no_difference -> { Sync.where(syncable: account).count } do
      loan = Loan.find(account.loan.id)
      loan.update!(term_change_rows: [
        { effective_date: origin.iso8601, term_end_date: (origin + 10.years).iso8601 },
        { effective_date: (Date.current - 1.month).iso8601, payment: "900", term_end_date: (origin + 5.years).iso8601 }
      ])
      assert_not loan.unsaved_term_changes?, "the edits are forgotten once they are saved"

      Loan.find(account.loan.id).update!(term_change_rows: [
        { effective_date: (Date.current - 1.month).iso8601, payment: "900" }
      ])
    end
    assert_equal [ nil ], account.loan.reload.term_changes.map(&:term_end_date)
  end

  test "a payment choice on a row with only a fixed-until date is dropped" do
    loan = build_running_loan_account.loan
    origin = loan.origination_date

    loan.update!(term_change_rows: [
      { effective_date: origin.iso8601, term_end_date: (origin + 10.years).iso8601, payment_after: "keep" }
    ])

    assert_equal [ [ origin + 10.years, nil ] ], loan.reload.term_changes.map { |change| [ change.term_end_date, change.payment_after ] }
  end

  test "a fixed-until date saved with a new amount starts a sync" do
    account = build_running_loan_account

    assert_difference -> { Sync.where(syncable: account).count }, 1 do
      account.loan.update!(term_change_rows: [
        { effective_date: Date.current.iso8601, payment: "900", term_end_date: (Date.current + 5.years).iso8601 }
      ])
    end
  end

  test "removing a stored term change starts a sync" do
    account = build_running_loan_account
    account.loan.term_changes.create!(effective_date: Date.current, extra_repayment: 5_000, payment_after: "recalculate")

    assert_difference -> { Sync.where(syncable: account).count }, 1 do
      Loan.find(account.loan.id).update!(term_change_rows: [])
    end
  end

  test "term change rows replace the stored rows by effective date" do
    loan = build_running_loan_account.loan
    today = Date.current
    loan.update!(term_change_rows: [
      { effective_date: (today - 2).iso8601, extra_repayment: "5000", payment_after: "recalculate" },
      { effective_date: (today - 1).iso8601, payment: "900" }
    ])
    kept_id = loan.term_changes.find_by!(effective_date: today - 2).id

    loan.update!(term_change_rows: [
      { "effective_date" => (today - 2).iso8601, "extra_repayment" => "", "balance" => "70000", "payment_after" => "recalculate" },
      { effective_date: today.iso8601, payment: "975" }
    ])

    changes = loan.reload.active_term_changes
    assert_equal [ today - 2, today ], changes.map(&:effective_date)
    assert_equal kept_id, changes.first.id, "a stored row with the same date is updated in place"
    assert_nil changes.first.extra_repayment, "a blanked amount is cleared"
    assert_equal BigDecimal("70000"), changes.first.balance
    assert_equal BigDecimal("975"), changes.last.payment
  end

  test "the payment choice is stored only on a row that leaves the payment open" do
    loan = build_running_loan_account.loan
    today = Date.current

    loan.update!(term_change_rows: [
      { effective_date: (today - 3).iso8601, extra_repayment: "5000", payment: "900", payment_after: "keep" },
      { effective_date: (today - 2).iso8601, payment: "900", payment_after: "recalculate" },
      { effective_date: (today - 1).iso8601, extra_repayment: "100", payment_after: "keep" }
    ])

    assert_equal [ nil, nil, "keep" ], loan.reload.active_term_changes.map(&:payment_after)
    assert_equal [ nil, nil, "keep" ], loan.term_change_rows.map { |row| row[:payment_after] }
  end

  test "changing only the payment choice starts a sync" do
    account = build_running_loan_account
    account.loan.term_changes.create!(effective_date: Date.current, extra_repayment: 5_000, payment_after: "recalculate")

    assert_difference -> { Sync.where(syncable: account).count }, 1 do
      Loan.find(account.loan.id).update!(term_change_rows: [ { effective_date: Date.current.iso8601, extra_repayment: "5000", payment_after: "keep" } ])
    end
  end

  test "an unknown payment choice is refused as unreadable" do
    loan = build_running_loan_account.loan
    loan.term_change_rows = [ { effective_date: Date.current.iso8601, extra_repayment: "5000", payment_after: "lower" } ]

    assert_not loan.valid?
    assert_includes loan.errors.full_messages, I18n.t("activerecord.errors.models.loan.invalid_term_change")
  end

  # Both rows came from one submit, so neither replaces the other: the form
  # comes back with both and the stored rows stay as they were.
  test "two term change rows with one date are refused" do
    loan = build_running_loan_account.loan
    day = (Date.current - 1).iso8601

    loan.term_change_rows = [
      { effective_date: day, extra_repayment: "5000", payment_after: "recalculate" },
      { effective_date: day, payment: "900" }
    ]

    assert_not loan.valid?
    assert_includes loan.errors.full_messages, I18n.t("activerecord.errors.models.loan.duplicate_term_change_date")
    assert_equal [ "5000", "900" ], loan.term_change_rows.map { |row| row[:extra_repayment].presence || row[:payment] }
    assert_not loan.save
    assert_empty loan.reload.term_changes
  end

  test "term change rows drop the memoised schedule" do
    loan = build_running_loan_account.loan
    before = loan.amortization_schedule.total_interest

    loan.term_change_rows = [ { effective_date: (Date.current - 6.months).iso8601, extra_repayment: "20000", payment_after: "recalculate" } ]

    assert_operator loan.amortization_schedule.total_interest, :<, before,
                    "the schedule answers with the assigned rows before they are saved"
  end

  test "assigning term change rows twice starts from the stored rows both times" do
    loan = build_running_loan_account.loan
    today = Date.current
    loan.update!(term_change_rows: [ { effective_date: (today - 1).iso8601, payment: "900" } ])

    loan.term_change_rows = []
    loan.term_change_rows = [
      { effective_date: (today - 1).iso8601, payment: "900" },
      { effective_date: today.iso8601, payment: "950" }
    ]
    loan.save!

    assert_equal [ today - 1, today ], loan.reload.active_term_changes.map(&:effective_date)
  end

  test "the term change snapshot and the rows can be assigned in either order" do
    today = Date.current
    added = { effective_date: today.iso8601, payment: "950" }

    [ %i[term_changes_snapshot term_change_rows], %i[term_change_rows term_changes_snapshot] ].each do |order|
      loan = build_running_loan_account.loan
      loan.update!(term_change_rows: [ { effective_date: (today - 1).iso8601, payment: "900" } ])
      values = { term_changes_snapshot: "[]", term_change_rows: [ added ] }

      loan.update!(order.index_with { |name| values[name] })

      assert_equal [ today - 1, today ], loan.reload.active_term_changes.map(&:effective_date), order.inspect
    end
  end

  test "a term change snapshot applies to one save" do
    loan = build_running_loan_account.loan
    loan.update!(term_changes_snapshot: "[]", term_change_rows: [ { effective_date: Date.current.iso8601, payment: "900" } ])

    loan.update!(term_change_rows: [])

    assert_empty loan.reload.term_changes
  end

  # The form comes back with the rows that did not save, so the snapshot must
  # not show them as stored.
  test "the term change snapshot of a save that rolled back holds the stored rows" do
    loan = build_running_loan_account.loan
    stored = [ { effective_date: (Date.current - 1).iso8601, payment: "900" } ]
    loan.update!(term_change_rows: stored)

    Loan.transaction(requires_new: true) do
      loan.update!(term_change_rows: [ { effective_date: (Date.current - 1).iso8601, payment: "950" } ])
      raise ActiveRecord::Rollback
    end

    assert_equal [ "900" ], JSON.parse(loan.term_changes_snapshot).map { |row| row["payment"] }
    assert_equal [ "950" ], loan.term_change_rows.map { |row| row[:payment] }
  end

  test "an unreadable term change row is kept for the form and blocks the save" do
    loan = build_running_loan_account.loan
    loan.update!(term_change_rows: [ { effective_date: Date.current.iso8601, payment: "900" } ])

    [
      { effective_date: "", payment: "950" },
      { effective_date: "yesterday", payment: "950" },
      { effective_date: Date.current.iso8601, payment: "a lot" },
      { effective_date: Date.current.iso8601, payment: "Infinity" },
      { effective_date: "-9999999-01-01", payment: "950" },
      { effective_date: "+9999999-01-01", payment: "950" },
      { effective_date: Date.current.iso8601, payment: "950", term_end_date: "next year" },
      { effective_date: Date.current.iso8601, payment: "950", term_end_date: "+9999999-01-01" }
    ].each do |row|
      loan.term_change_rows = [ row ]

      assert_not loan.valid?, row.inspect
      assert_includes loan.errors.full_messages, I18n.t("activerecord.errors.models.loan.invalid_term_change")
      assert_includes loan.term_change_rows, {
        effective_date: row[:effective_date], extra_repayment: "", balance: "", payment: row[:payment], payment_after: "",
        term_end_date: row[:term_end_date].to_s
      }
      assert loan.changed_for_autosave?, "the account's autosave must still validate the loan"
    end

    assert_equal 1, loan.reload.term_changes.count
  end

  # The columns keep four decimals, so 0.00001 would be stored as zero and
  # break the database's own check.
  test "an extra repayment too small to store is rejected, not raised" do
    loan = build_running_loan_account.loan

    loan.term_change_rows = [ { effective_date: Date.current.iso8601, extra_repayment: "0.00001", payment_after: "recalculate" } ]

    assert_not loan.valid?
    assert_not loan.save
  end

  test "an amount too large to store is kept as typed and blocks the save" do
    loan = build_running_loan_account.loan

    loan.term_change_rows = [ { effective_date: Date.current.iso8601, extra_repayment: "1e400000000", payment_after: "recalculate" } ]

    assert_not loan.valid?
    assert_includes loan.errors.full_messages, I18n.t("activerecord.errors.models.loan.invalid_term_change")
    assert_equal "1e400000000", loan.term_change_rows.last[:extra_repayment]
  end

  test "assigned rows count as a change until the loan has saved" do
    loan = build_running_loan_account.loan
    loan = Loan.find(loan.id)

    loan.term_change_rows = []
    assert loan.changed_for_autosave?, "the save validates the stored rows"

    loan.save!
    assert_not loan.changed_for_autosave?, "a later save of the account leaves the loan alone"
  end

  test "an amount is stored to the column's four decimals" do
    loan = build_running_loan_account.loan

    loan.update!(term_change_rows: [ { effective_date: Date.current.iso8601, extra_repayment: "2500.12345", payment_after: "recalculate" } ])

    assert_equal BigDecimal("2500.1235"), loan.reload.term_changes.first.extra_repayment
  end

  test "the replay is active for a replayable loan in a family with the preview on" do
    account = build_running_loan_account
    loan = account.loan
    loan.update!(initial_balance: 80_000)
    account.entries.create!(name: "Opening", date: loan.start_date, amount: 80_000, currency: "USD",
                            entryable: Valuation.new(kind: "opening_anchor"))
    loan = Loan.find(loan.id)

    assert_not loan.principal_replay_active?, "the preview is off"

    account.family.users.each do |user|
      user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => true))
    end
    assert Loan.find(loan.id).principal_replay_active?

    Loan.find(loan.id).tap { |unanchored| unanchored.update!(initial_balance: 70_000) }
    assert_not Loan.find(loan.id).principal_replay_active?, "the anchor is no longer the amount borrowed"
  end

  test "a term change before the loan began is rejected" do
    loan = build_running_loan_account.loan

    loan.term_change_rows = [ { effective_date: (Date.current - 2.years).iso8601, payment: "900" } ]

    assert_not loan.valid?
    assert_includes loan.errors.full_messages, I18n.t("activerecord.errors.models.loan.term_change_not_after_origination")
  end

  test "a fixed-until date on the day the loan began records the period it opened with" do
    loan = build_running_loan_account.loan
    origin = loan.origination_date
    payment = loan.monthly_payment

    loan.update!(term_change_rows: [ { effective_date: origin.iso8601, term_end_date: (origin + 10.years).iso8601 } ])
    loan = Loan.find(loan.id)

    assert_equal origin + 10.years, loan.current_term_end_date
    assert_not loan.term_changes?, "the schedule has nothing to follow"
    assert_empty loan.schedule_term_changes
    assert_not loan.repayment_varies?
    assert_equal payment, loan.monthly_payment
    assert_equal [
      { effective_date: origin.iso8601, extra_repayment: nil, balance: nil, payment: nil, payment_after: nil, term_end_date: (origin + 10.years).iso8601 }
    ], loan.term_change_rows
  end

  test "a fixed-until date before the loan began is rejected" do
    loan = build_running_loan_account.loan

    loan.term_change_rows = [
      { effective_date: (Date.current - 2.years).iso8601, term_end_date: (Date.current + 1.year).iso8601 }
    ]

    assert_not loan.valid?
    assert_includes loan.errors.full_messages, I18n.t("activerecord.errors.models.loan.term_change_before_origination")
  end

  test "the fixed period in force is the latest one that has started" do
    loan = build_running_loan_account.loan
    today = Date.current
    loan.update!(term_change_rows: [
      { effective_date: (today - 6.months).iso8601, payment: "900", term_end_date: (today + 2.years).iso8601 },
      { effective_date: (today - 1.month).iso8601, extra_repayment: "1000", payment_after: "recalculate" },
      { effective_date: (today + 1.month).iso8601, payment: "950", term_end_date: (today + 5.years).iso8601 }
    ])
    loan = Loan.find(loan.id)

    assert_equal today + 1.month, loan.current_term_end_date, "the next recorded change ends the period early"
    assert_equal today + 1.month, loan.current_term_end_date(as_of: today + 1.month - 1)
    assert_equal today + 5.years, loan.current_term_end_date(as_of: today + 1.month)
    assert_nil loan.current_term_end_date(as_of: today - 7.months), "no period had started"
  end

  test "a later change without an end date leaves the fixed period running" do
    loan = build_running_loan_account.loan
    today = Date.current
    loan.update!(term_change_rows: [
      { effective_date: (today - 6.months).iso8601, payment: "900", term_end_date: (today + 2.years).iso8601 },
      { effective_date: (today - 1.month).iso8601, extra_repayment: "1000", payment_after: "recalculate" }
    ])

    assert_equal today + 2.years, Loan.find(loan.id).current_term_end_date
  end

  test "a payment announced inside the fixed period leaves it running" do
    loan = build_running_loan_account.loan
    today = Date.current
    loan.update!(term_change_rows: [
      { effective_date: (today - 6.months).iso8601, payment: "900", term_end_date: (today + 2.years).iso8601 },
      { effective_date: (today + 1.month).iso8601, payment: "950" }
    ])
    loan = Loan.find(loan.id)

    assert_equal today + 2.years, loan.current_term_end_date
    assert_equal today + 2.years, loan.current_term_end_date(as_of: today + 1.month),
      "the same day before and after the payment takes effect"
  end

  test "a fixed-until date after the end of the loan's term is rejected" do
    loan = build_running_loan_account.loan
    maturity = loan.origination_date >> loan.term_months

    loan.term_change_rows = [ { effective_date: Date.current.iso8601, payment: "900", term_end_date: maturity.iso8601 } ]
    assert loan.valid?, loan.errors.full_messages.to_sentence

    loan.term_change_rows = [ { effective_date: Date.current.iso8601, payment: "900", term_end_date: (maturity + 1).iso8601 } ]
    assert_not loan.valid?
    assert_includes loan.errors.full_messages, I18n.t("activerecord.errors.models.loan.term_change_fixed_past_maturity")
  end

  test "moving the start date so the term ends before a stored fixed-until date is rejected" do
    loan = build_running_loan_account.loan
    maturity = loan.origination_date >> loan.term_months
    loan.update!(term_change_rows: [
      { effective_date: Date.current.iso8601, payment: "900", term_end_date: maturity.iso8601 }
    ])
    loan = Loan.find(loan.id)

    loan.start_date = loan.start_date - 1.month

    assert_not loan.valid?
    assert_includes loan.errors.full_messages, I18n.t("activerecord.errors.models.loan.term_change_fixed_past_maturity")
  end

  test "a change announced for after the fixed period does not shorten it" do
    loan = build_running_loan_account.loan
    today = Date.current
    loan.update!(term_change_rows: [
      { effective_date: (today - 6.months).iso8601, payment: "900", term_end_date: (today + 2.years).iso8601 },
      { effective_date: (today + 3.years).iso8601, payment: "950" }
    ])

    assert_equal today + 2.years, Loan.find(loan.id).current_term_end_date
  end

  test "a fixed period that has run out is not in force" do
    loan = build_running_loan_account.loan
    today = Date.current
    loan.update!(term_change_rows: [
      { effective_date: (today - 6.months).iso8601, payment: "900", term_end_date: today.iso8601 }
    ])
    loan = Loan.find(loan.id)

    assert_equal today, loan.current_term_end_date, "the last day still counts"
    assert_nil loan.current_term_end_date(as_of: today + 1)
    assert_nil loan.current_term_end(as_of: today + 1)
  end

  test "a loan without a recorded fixed period has no end of one" do
    loan = build_running_loan_account.loan
    loan.update!(term_change_rows: [ { effective_date: (Date.current - 1.month).iso8601, payment: "900" } ])

    assert_nil Loan.find(loan.id).current_term_end_date
    assert_nil Loan.find(loan.id).current_term_end
  end

  test "moving the start date past a stored term change is rejected" do
    loan = build_running_loan_account.loan
    loan.update!(term_change_rows: [ { effective_date: (Date.current - 6.months).iso8601, payment: "900" } ])
    loan = Loan.find(loan.id)

    loan.start_date = Date.current - 1.month

    assert_not loan.valid?
    assert_includes loan.errors.full_messages, I18n.t("activerecord.errors.models.loan.term_change_not_after_origination")
  end

  test "a stored term change does not block saving an unrelated field later" do
    loan = build_running_loan_account.loan
    loan.update!(term_change_rows: [ { effective_date: Date.current.iso8601, payment: "900" } ])

    travel_to Date.current - 1.day do
      loan = Loan.find(loan.id)
      loan.term_changes.load

      assert loan.update(down_payment: 25_000), "a stored row is not re-validated against today"
    end
  end

  private
    # A loan imported part way through its life: the principal it was written
    # for is recorded, and the only valuation the account carries is the
    # balance on the day it was linked.
    def build_imported_loan_account
      account = Account.create!(
        family: families(:dylan_family),
        name: "Imported #{SecureRandom.hex(3)}",
        balance: 10_000,
        currency: "USD",
        accountable: Loan.create!(
          subtype: "mortgage", interest_rate: 5, term_months: 120, rate_type: "fixed",
          initial_balance: 20_000, down_payment: 5_000,
          insurance_rate: 0.36, insurance_rate_type: "level_term",
          start_date: 5.years.ago.to_date
        )
      )
      account.entries.create!(
        name: "Starting balance", amount: 10_000, currency: "USD",
        date: 5.years.ago.to_date, entryable: Valuation.new(kind: "opening_anchor")
      )
      account
    end

    def build_loan_account(balance:, down_payment:, start_date: nil)
      Account.create!(
        family: families(:dylan_family),
        name: "Leveraged #{SecureRandom.hex(3)}",
        balance: balance,
        currency: "USD",
        accountable: Loan.create!(
          subtype: "mortgage", interest_rate: 5, term_months: 120,
          rate_type: "fixed", down_payment: down_payment, start_date: start_date
        )
      )
    end

    # A loan that began a year ago, so a term change can be dated after it.
    def build_running_loan_account
      build_loan_account(balance: 80_000, down_payment: 20_000, start_date: Date.current - 1.year)
    end
end
