require "test_helper"

class RetirementPlanTest < ActiveSupport::TestCase
  include EntriesTestHelper

  AS_OF = Date.new(2026, 3, 15)

  setup do
    @family = families(:dylan_family)
    @admin = users(:family_admin)
    @member = users(:family_member)
    RetirementPlan.where(user: [ @admin, @member ]).delete_all
    # The fixtures share admin accounts, with their transactions, into the
    # member's finances. Removed so every figure below is made only of what
    # each test adds, and a family-wide scope cannot pass by coincidence.
    AccountShare.where(user: @member).delete_all
  end

  test "a user with no saved plan gets the defaults, and nothing is written" do
    assert_no_difference "RetirementPlan.count" do
      plan = RetirementPlan.for(@admin)

      assert plan.new_record?
      assert_equal @admin, plan.user
      assert_equal BigDecimal("0.04"), plan.safe_withdrawal_rate
      assert_equal BigDecimal("0.05"), plan.expected_annual_return
      assert_nil plan.savings_rate
      assert_nil plan.retirement_date
    end
  end

  test "a user's saved plan is the one returned" do
    saved = RetirementPlan.create!(user: @admin, safe_withdrawal_rate: BigDecimal("0.035"))

    assert_equal saved, RetirementPlan.for(@admin)
    assert RetirementPlan.for(@member).new_record?
  end

  test "a withdrawal rate of zero, above one, or blank is refused" do
    [ 0, BigDecimal("1.5"), nil ].each do |rate|
      plan = RetirementPlan.new(user: @admin, safe_withdrawal_rate: rate)

      assert_not plan.valid?, "#{rate.inspect} should be refused"
      assert plan.errors.key?(:safe_withdrawal_rate)
    end
    assert RetirementPlan.new(user: @admin, safe_withdrawal_rate: 1).valid?
  end

  test "a return of -100% or less, or above 100%, is refused" do
    [ -1, BigDecimal("1.01") ].each do |rate|
      assert_not RetirementPlan.new(user: @admin, expected_annual_return: rate).valid?, "#{rate} should be refused"
    end
    assert RetirementPlan.new(user: @admin, expected_annual_return: BigDecimal("-0.99")).valid?
  end

  test "a savings rate outside 0 to 100% is refused, and a blank one means derive it" do
    assert_not RetirementPlan.new(user: @admin, savings_rate: BigDecimal("-0.01")).valid?
    assert_not RetirementPlan.new(user: @admin, savings_rate: BigDecimal("1.01")).valid?
    assert RetirementPlan.new(user: @admin, savings_rate: nil).valid?
    assert RetirementPlan.new(user: @admin, savings_rate: 0).valid?
  end

  # "abc".to_d is 0, so reading the input that way would save an explicit 0%
  # savings rate, which switches off the derived rate, from a typo.
  test "a percent that is not a number is refused rather than read as zero" do
    plan = RetirementPlan.new(user: @admin, savings_rate: BigDecimal("0.3"))

    plan.savings_rate_percent = "abc"

    assert_not plan.valid?
    assert plan.errors.key?(:savings_rate_percent)
    assert_equal BigDecimal("0.3"), plan.savings_rate, "the value already held is kept"

    plan.savings_rate_percent = "12"

    assert plan.valid?, "a later valid entry clears the error"
    assert_equal BigDecimal("0.12"), plan.savings_rate
  end

  test "the database refuses a withdrawal rate of zero that bypasses the model" do
    plan = RetirementPlan.create!(user: @admin)

    assert_raises(ActiveRecord::StatementInvalid) { plan.update_columns(safe_withdrawal_rate: 0) }
  end

  test "one plan per user" do
    RetirementPlan.create!(user: @admin)

    assert_raises(ActiveRecord::RecordNotUnique) { RetirementPlan.new(user: @admin).save!(validate: false) }
  end

  test "deleting the user deletes their plan" do
    RetirementPlan.create!(user: @member)

    assert_difference "RetirementPlan.count", -1 do
      @member.destroy
    end
  end

  # --- Inputs: what the projection is built from ---------------------------

  test "assets count only the accounts the viewer counts in their finances" do
    own_account(owner: @member, amount: 1_000)
    admins = own_account(owner: @admin, amount: 5_000)
    plan = RetirementPlan.for(@member)

    before = plan.projection(as_of: AS_OF).current_assets
    admins.share_with!(@member, permission: "read_only", include_in_finances: false)
    shared_out = RetirementPlan.for(@member).projection(as_of: AS_OF).current_assets
    AccountShare.where(account: admins, user: @member).update_all(include_in_finances: true)
    shared_in = RetirementPlan.for(@member).projection(as_of: AS_OF).current_assets

    assert_equal BigDecimal("1000"), before
    assert_equal before, shared_out, "an account shared outside the member's finances must not count"
    assert_equal BigDecimal("6000"), shared_in
  end

  test "an admin's own accounts count for the admin" do
    before = RetirementPlan.for(@admin).projection(as_of: AS_OF).current_assets
    own_account(owner: @admin, amount: 5_000)

    assert_equal before + 5_000, RetirementPlan.for(@admin).projection(as_of: AS_OF).current_assets
  end

  test "cash, investments and crypto count as liquid and investment assets; cards, loans and property do not" do
    own_account(owner: @member, amount: 1_000)
    plan = RetirementPlan.for(@member)
    base = plan.projection(as_of: AS_OF).current_assets

    own_account(owner: @member, amount: 700, accountable: CreditCard.new)
    own_account(owner: @member, amount: 90_000, accountable: Loan.new)
    own_account(owner: @member, amount: 400_000, accountable: Property.new)
    assert_equal base, RetirementPlan.for(@member).projection(as_of: AS_OF).current_assets

    own_account(owner: @member, amount: 2_000, accountable: Investment.new)
    own_account(owner: @member, amount: 300, accountable: Crypto.new)
    assert_equal base + 2_300, RetirementPlan.for(@member).projection(as_of: AS_OF).current_assets
  end

  test "each account counts at its latest balance on or before the reference date" do
    account = own_account(owner: @member, amount: 1_000, date: AS_OF - 10)
    Balance.create!(account: account, date: AS_OF - 1, balance: 1_500, currency: "USD")
    Balance.create!(account: account, date: AS_OF + 1, balance: 9_999, currency: "USD")

    assert_equal BigDecimal("1500"), RetirementPlan.for(@member).projection(as_of: AS_OF).current_assets
  end

  test "a balance in another currency is converted at the reference date's rate" do
    own_account(owner: @member, amount: 1_000, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: AS_OF, rate: 1.1)
    # A later rate, so converting at today's date instead would show.
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: AS_OF + 30, rate: 2.0)

    assert_equal BigDecimal("1100"), RetirementPlan.for(@member).projection(as_of: AS_OF).current_assets
  end

  # Converting the assets can fetch and store a missing rate. The spending
  # median reads stored rates only, so it has to come after, or the first
  # projection for a new currency pair counts that spending as nothing.
  test "spending reads the rate the asset conversion fetched" do
    account = own_account(owner: @member, amount: 1_000, currency: "EUR")
    create_transaction(account: account, date: AS_OF - 1.month, amount: 1_000, currency: "EUR")
    provider = mock
    provider.stubs(:fetch_exchange_rate).returns(Provider::Response.new(
      success?: true, error: nil,
      data: Provider::ExchangeRateConcept::Rate.new(date: AS_OF, from: "EUR", to: "USD", rate: 1.1)
    ))
    ExchangeRate.stubs(:provider).returns(provider)

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("1100"), projection.current_assets
    assert_equal BigDecimal("13200"), projection.annual_expenses
  end

  # With funding links the plan is funded from the linked accounts only, but
  # spending is the user's whole spending, so every account is still
  # converted first and fetches its rate: an unlinked EUR account's spending
  # would otherwise drop out of the medians.
  test "spending reads the rate fetched for an account the plan is not funded from" do
    linked = own_account(owner: @member, amount: 5_000)
    unlinked = own_account(owner: @member, amount: 1_000, currency: "EUR")
    create_transaction(account: unlinked, date: AS_OF - 1.month, amount: 1_000, currency: "EUR")
    provider = mock
    provider.stubs(:fetch_exchange_rate).returns(Provider::Response.new(
      success?: true, error: nil,
      data: Provider::ExchangeRateConcept::Rate.new(date: AS_OF, from: "EUR", to: "USD", rate: 1.1)
    ))
    ExchangeRate.stubs(:provider).returns(provider)
    plan = RetirementPlan.create!(user: @member)
    plan.funding_links.create!(account: linked)

    projection = RetirementPlan.find(plan.id).projection(as_of: AS_OF)

    assert_equal BigDecimal("5000"), projection.current_assets
    assert_equal BigDecimal("13200"), projection.annual_expenses
  end

  test "an account with no exchange rate is left out, and the plan says how many were" do
    own_account(owner: @member, amount: 1_000)
    own_account(owner: @member, amount: 500, currency: "GBP")
    plan = RetirementPlan.for(@member)

    assert_equal BigDecimal("1000"), plan.projection(as_of: AS_OF).current_assets
    assert_equal 1, plan.unconverted_account_count(as_of: AS_OF)
  end

  test "an account excluded from reports counts in neither assets nor spending" do
    kept = own_account(owner: @member, amount: 1_000)
    create_transaction(account: kept, date: AS_OF - 1.month, amount: 1_000)
    hidden = own_account(owner: @member, amount: 50_000)
    create_transaction(account: hidden, date: AS_OF - 1.month, amount: 9_000)
    hidden.update!(exclude_from_reports: true)

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("1000"), projection.current_assets
    assert_equal BigDecimal("12000"), projection.annual_expenses
  end

  test "a disabled account's spending does not count" do
    kept = own_account(owner: @member, amount: 1_000)
    create_transaction(account: kept, date: AS_OF - 1.month, amount: 1_000)
    closed = own_account(owner: @member, amount: 0)
    create_transaction(account: closed, date: AS_OF - 1.month, amount: 9_000)
    closed.update_columns(status: "disabled")

    assert_equal BigDecimal("12000"), RetirementPlan.for(@member).projection(as_of: AS_OF).annual_expenses
  end

  test "only the balance in the account's own currency counts" do
    account = own_account(owner: @member, amount: 1_000, date: AS_OF - 1)
    # Later than the USD row, so it is the one taken if currency is ignored.
    Balance.create!(account: account, date: AS_OF, balance: 777, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: AS_OF, rate: 1.1)

    assert_equal BigDecimal("1000"), RetirementPlan.for(@member).projection(as_of: AS_OF).current_assets
  end

  test "spending and income come from the viewer's accounts, not the whole family's" do
    mine = own_account(owner: @member, amount: 1_000)
    theirs = own_account(owner: @admin, amount: 1_000)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 1_000)
    create_transaction(account: theirs, date: AS_OF - 1.month, amount: 5_000)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: -3_000)

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("12000"), projection.annual_expenses
    assert_equal BigDecimal("36000"), projection.annual_income
  end

  # A family that counts investing as spending has IncomeStatement count a
  # transfer into an investment account as an expense. For a FIRE plan that
  # money is saving: counting it as spending would raise the FI number and
  # lower the derived savings rate at the same time.
  test "money moved into investments is saving, not spending" do
    @family.update!(investment_contributions_as_spending: true)
    mine = own_account(owner: @member, amount: 1_000)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 1_000)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000, kind: "investment_contribution")
    create_transaction(account: mine, date: AS_OF - 1.month, amount: -6_000)

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("12000"), projection.annual_expenses
    assert_equal BigDecimal("300000"), projection.fi_number
  end

  # With the family setting off the contribution is classified as invested,
  # not spent; the plan reads the same either way.
  test "money moved into investments is saving whatever the family counts as spending" do
    @family.update!(investment_contributions_as_spending: false)
    mine = own_account(owner: @member, amount: 1_000)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 1_000)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000, kind: "investment_contribution")
    create_transaction(account: mine, date: AS_OF - 1.month, amount: -6_000)

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("12000"), projection.annual_expenses
    assert_equal BigDecimal("300000"), projection.fi_number
  end

  # The FI number is what a retired portfolio has to fund every year. A loan
  # payment stops when the loan is paid off, so it is left out; until then it
  # is money the user has to find, so the savings rate still counts it.
  test "the FI number leaves out loan payments, which the savings rate still counts" do
    mine = own_account(owner: @member, amount: 1_000)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 1_500, kind: "loan_payment")
    create_transaction(account: mine, date: AS_OF - 1.month, amount: -5_000)

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("600000"), projection.fi_number
    assert_equal BigDecimal("42000"), projection.annual_expenses
    assert_equal BigDecimal("0.3"), projection.effective_savings_rate
  end

  # Interest charged on a loan the user pays from their own accounts is paid
  # by that loan payment, which the savings rate counts and the loan's own
  # planner stream covers, so it is neither living costs nor a second expense.
  test "interest on a loan paid from the user's accounts counts in neither living costs nor spending" do
    mine = own_account(owner: @member, amount: 1_000)
    loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
    create_transfer(from_account: mine, to_account: loan, amount: 1_500, date: AS_OF - 1.month).outflow_transaction.update!(kind: "loan_payment")
    create_transaction(account: loan, date: AS_OF - 1.month, amount: 600)

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("24000"), projection.annual_living_costs
    assert_equal BigDecimal("42000"), projection.annual_expenses
  end

  # Paid from an account outside the user's finances, the loan's charges are
  # the only record of what it costs, so they stay.
  test "interest on a loan paid from elsewhere still counts" do
    mine = own_account(owner: @member, amount: 1_000)
    theirs = own_account(owner: @admin, amount: 1_000)
    loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
    create_transfer(from_account: theirs, to_account: loan, amount: 1_500, date: AS_OF - 1.month).outflow_transaction.update!(kind: "loan_payment")
    create_transaction(account: loan, date: AS_OF - 1.month, amount: 600)

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("31200"), projection.annual_living_costs
    assert_equal BigDecimal("31200"), projection.annual_expenses
  end

  # The exclusion rests on a loan payment the plan counts: one dated in the
  # window, of the loan_payment kind and not excluded.
  test "a loan payment the plan does not count leaves the loan's interest in" do
    {
      "before the window" => ->(transfer) { transfer.outflow_transaction.update!(kind: "loan_payment") },
      "a plain transfer" => ->(transfer) { },
      "excluded" => ->(transfer) {
        transfer.outflow_transaction.update!(kind: "loan_payment")
        transfer.outflow_transaction.entry.update!(excluded: true)
      }
    }.each do |label, setup|
      mine = own_account(owner: @member, amount: 1_000)
      loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
      create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
      paid_on = label == "before the window" ? Date.new(2025, 2, 28) : AS_OF - 1.month
      setup.call(create_transfer(from_account: mine, to_account: loan, amount: 1_500, date: paid_on))
      create_transaction(account: loan, date: AS_OF - 1.month, amount: 600)

      projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

      assert_equal BigDecimal("31200"), projection.annual_living_costs, label
      [ mine, loan ].each(&:destroy!)
    end
  end

  # The income statement leaves out a provider-pending payment and one from a
  # tax-advantaged account, so neither pays the loan's interest in the plan.
  test "a loan payment the income statement leaves out leaves the loan's interest in" do
    {
      "pending" => [ Depository.new, { "simplefin" => { "pending" => true } } ],
      "from a tax-advantaged account" => [ Investment.new(subtype: "401k"), {} ]
    }.each do |label, (source, extra)|
      mine = own_account(owner: @member, amount: 1_000)
      from = own_account(owner: @member, amount: 1_000, accountable: source)
      loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
      create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
      create_transfer(from_account: from, to_account: loan, amount: 1_500, date: AS_OF - 1.month)
        .outflow_transaction.update!(kind: "loan_payment", extra: extra)
      create_transaction(account: loan, date: AS_OF - 1.month, amount: 600)

      # A fresh family: it memoizes its tax-advantaged account ids.
      projection = RetirementPlan.for(@member.reload).projection(as_of: AS_OF)

      assert_equal BigDecimal("31200"), projection.annual_living_costs, label
      [ mine, from, loan ].each(&:destroy!)
    end
  end

  test "a card paid from the user's accounts keeps its charges" do
    mine = own_account(owner: @member, amount: 1_000)
    card = own_account(owner: @member, amount: 500, accountable: CreditCard.new)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
    create_transfer(from_account: mine, to_account: card, amount: 400, date: AS_OF - 1.month).outflow_transaction.update!(kind: "cc_payment")
    create_transaction(account: card, date: AS_OF - 1.month, amount: 600)

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("31200"), projection.annual_living_costs
    assert_equal BigDecimal("31200"), projection.annual_expenses
  end

  # A repayment the provider records on the loan, with no matching entry in
  # another account, is a loan_payment the income statement counts. One
  # matched month must not take the other eleven repayments with it.
  test "repayments recorded on the loan still count when one month's payment is matched" do
    mine = own_account(owner: @member, amount: 1_000)
    loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
    12.times do |i|
      date = Date.new(2025, 3, 15) + i.months
      create_transaction(account: mine, date: date, amount: 2_000)
      if i < 11
        create_transaction(account: loan, date: date, amount: -1_500, kind: "loan_payment")
      else
        create_transfer(from_account: mine, to_account: loan, amount: 1_500, date: date).outflow_transaction.update!(kind: "loan_payment")
      end
    end

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("42000"), projection.annual_expenses
    assert_equal BigDecimal("24000"), projection.annual_living_costs
  end

  test "a repayment recorded on the loan pays that month's interest" do
    mine = own_account(owner: @member, amount: 1_000)
    loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
    create_transaction(account: loan, date: AS_OF - 1.month, amount: -1_500, kind: "loan_payment")
    create_transaction(account: loan, date: AS_OF - 1.month, amount: 600)

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("24000"), projection.annual_living_costs
    assert_equal BigDecimal("42000"), projection.annual_expenses
  end

  # With principal-only transfers the user records the interest separately, so
  # the transfer pays none of it: 2,000 + 900 + 600 a month. The planner's
  # scheduled payment does cover it, so living costs leave it out.
  test "interest beside a principal-only transfer is still spending" do
    mine = own_account(owner: @member, amount: 1_000)
    loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
    loan.loan.update!(principal_only_transfers: true)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
    create_transfer(from_account: mine, to_account: loan, amount: 900, date: AS_OF - 1.month).outflow_transaction.update!(kind: "loan_payment")
    create_transaction(account: loan, date: AS_OF - 1.month, amount: 600)

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("42000"), projection.annual_expenses
    assert_equal BigDecimal("24000"), projection.annual_living_costs
  end

  # An import marks the credit on the loan as a loan_payment, which counts as a
  # full repayment. A suggested match says nothing about it until the user
  # confirms one: 2,000 + 900 on each side, before, during and after.
  test "a suggested match leaves a principal-only loan's spending as it was" do
    mine = own_account(owner: @member, amount: 1_000)
    loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
    loan.loan.update!(principal_only_transfers: true)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
    create_transaction(account: loan, date: AS_OF - 1.month, amount: 600)
    paid, received = { mine => 900, loan => -900 }.map do |account, amount|
      create_transaction(account: account, date: AS_OF - 1.month, amount: amount, kind: "loan_payment").transaction
    end
    expenses = -> { RetirementPlan.for(@member).projection(as_of: AS_OF).annual_expenses }

    assert_equal BigDecimal("45600"), expenses.call
    suggestion = Transfer.create!(outflow_transaction: paid, inflow_transaction: received, status: "pending")
    assert_equal BigDecimal("45600"), expenses.call
    suggestion.reject!
    assert_equal BigDecimal("45600"), expenses.call
  end

  # A repayment recorded on the loan itself is a full one whatever the option
  # says (Loan::PrincipalPayments), so it pays the interest: 2,000 + 900 + 1,000.
  test "a full repayment beside a principal-only transfer pays the month's interest" do
    mine = own_account(owner: @member, amount: 1_000)
    loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
    loan.loan.update!(principal_only_transfers: true)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
    create_transfer(from_account: mine, to_account: loan, amount: 900, date: AS_OF - 1.month).outflow_transaction.update!(kind: "loan_payment")
    create_transaction(account: loan, date: AS_OF - 1.month, amount: -1_000, kind: "loan_payment")
    create_transaction(account: loan, date: AS_OF - 1.month, amount: 600)

    assert_equal BigDecimal("46800"), RetirementPlan.for(@member).projection(as_of: AS_OF).annual_expenses
  end

  # What a repayment does not cover is still spending: 2,000 + 900 of principal,
  # the repayment, and the rest of the 600 of interest and the fee of 50.
  test "a repayment covers no more of a loan's charges than it paid" do
    { 20 => 630, 599 => 51, 600 => 50, 625 => 25, 650 => 0, 1_000 => 0 }.each do |repaid, uncovered|
      mine = own_account(owner: @member, amount: 1_000)
      loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
      loan.loan.update!(principal_only_transfers: true)
      create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
      create_transfer(from_account: mine, to_account: loan, amount: 900, date: AS_OF - 1.month).outflow_transaction.update!(kind: "loan_payment")
      create_transaction(account: loan, date: AS_OF - 1.month, amount: -repaid, kind: "loan_payment")
      [ 600, 50 ].each { |charge| create_transaction(account: loan, date: AS_OF - 1.month, amount: charge) }

      projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

      assert_equal (2_900 + repaid + uncovered) * 12, projection.annual_expenses, "#{repaid} repaid"
      assert_equal BigDecimal("24600"), projection.annual_living_costs, "#{repaid} repaid: the fee alone"
      [ mine, loan ].each(&:destroy!)
    end
  end

  # Two matched payments of 200 and 300 against 600 of interest and one of 400
  # against another loan's 300: 2,000 + 900 + the 100 left on the first.
  test "each loan's payments cover its own charges" do
    mine = own_account(owner: @member, amount: 1_000)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
    { [ 200, 300 ] => 600, [ 400 ] => 300 }.each do |payments, interest|
      loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
      payments.each { |amount| create_transfer(from_account: mine, to_account: loan, amount: amount, date: AS_OF - 1.month).outflow_transaction.update!(kind: "loan_payment") }
      create_transaction(account: loan, date: AS_OF - 1.month, amount: interest)
    end

    assert_equal BigDecimal("36000"), RetirementPlan.for(@member).projection(as_of: AS_OF).annual_expenses
  end

  # January's 650 covers its 600 of interest and none of February's:
  # 2,000 + 650, and 2,000 + 20 + 580.
  test "a repayment covers the charges of its own month" do
    mine = own_account(owner: @member, amount: 1_000)
    loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
    { 2 => 650, 1 => 20 }.each do |months, repaid|
      create_transaction(account: mine, date: AS_OF - months.months, amount: 2_000)
      create_transaction(account: loan, date: AS_OF - months.months, amount: -repaid, kind: "loan_payment")
      create_transaction(account: loan, date: AS_OF - months.months, amount: 600)
    end

    assert_equal BigDecimal("31500"), RetirementPlan.for(@member).projection(as_of: AS_OF).annual_expenses
  end

  # 800 pays the 1,000 charged less the 300 given back.
  test "a repayment covers a loan's charges net of what the lender credits back" do
    mine = own_account(owner: @member, amount: 1_000)
    loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
    create_transaction(account: loan, date: AS_OF - 1.month, amount: -800, kind: "loan_payment")
    [ 1_000, -300 ].each { |amount| create_transaction(account: loan, date: AS_OF - 1.month, amount: amount) }

    assert_equal BigDecimal("33600"), RetirementPlan.for(@member).projection(as_of: AS_OF).annual_expenses
  end

  # 5,000 in, 2,000 spent and 800 repaid leave 2,200 a month. A credit that
  # pays charges is not income too, only what is left of it: 100 of the 300
  # when 200 was charged. A month with no repayment counts both as they are.
  test "a lender's credit that pays the loan's charges is not income as well" do
    { [ 1_000, 800 ] => [ 5_000, 2_800, 2_200 ], [ 600, 800 ] => [ 5_000, 2_800, 2_200 ],
      [ 200, 800 ] => [ 5_100, 2_800, 2_300 ], [ 1_000, nil ] => [ 5_300, 3_000, 2_300 ] }.each do |(charged, repaid), (income, expenses, saved)|
      mine = own_account(owner: @member, amount: 1_000)
      loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
      [ -5_000, 2_000 ].each { |amount| create_transaction(account: mine, date: AS_OF - 1.month, amount: amount) }
      create_transaction(account: loan, date: AS_OF - 1.month, amount: -repaid, kind: "loan_payment") if repaid
      [ charged, -300 ].each { |amount| create_transaction(account: loan, date: AS_OF - 1.month, amount: amount) }

      projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

      assert_equal [ income, expenses, saved ].map { |amount| amount * 12 },
                   [ projection.annual_income, projection.annual_expenses, projection.annual_contribution.round(2) ], "charged #{charged}, repaid #{repaid}"
      [ mine, loan ].each(&:destroy!)
    end
  end

  # Pounds have a rate into dollars and none into the loan's euros, so nothing
  # says how much of the credit paid charges.
  test "a lender's credit that cannot be compared with the loan's charges is income" do
    mine = own_account(owner: @member, amount: 1_000)
    loan = own_account(owner: @member, amount: 200_000, currency: "EUR", accountable: amortising_loan)
    %w[EUR GBP].each { |currency| ExchangeRate.create!(from_currency: currency, to_currency: "USD", date: AS_OF - 1.month, rate: 1) }
    create_transaction(account: mine, date: AS_OF - 1.month, amount: -5_000)
    create_transaction(account: loan, date: AS_OF - 1.month, amount: -800, currency: "EUR", kind: "loan_payment")
    create_transaction(account: loan, date: AS_OF - 1.month, amount: -300, currency: "GBP")

    assert_equal BigDecimal("63600"), RetirementPlan.for(@member).projection(as_of: AS_OF).annual_income
  end

  # Neither has a rate into the loan's euros, but both are in pounds. Of 300
  # credited against 200, 100 is income. A credit in yen says nothing about a
  # charge in pounds. Beside those in pounds, a charge of 900 euros is covered
  # by the payment and a credit of 50, up to 850.
  test "a lender's credit pays charges in its own currency with no rate into the loan's" do
    { [ [ 1_000, "GBP" ], [ -300, "GBP" ] ] => [ 5_000, 2_800 ], [ [ 200, "GBP" ], [ -300, "GBP" ] ] => [ 5_100, 2_800 ],
      [ [ 1_000, "GBP" ], [ -300, "JPY" ] ] => [ 5_300, 2_800 ],
      [ [ 1_000, "GBP" ], [ -300, "GBP" ], [ 900, "EUR" ], [ -50, "EUR" ] ] => [ 5_000, 2_850 ] }.each do |rows, (income, expenses)|
      mine = own_account(owner: @member, amount: 1_000)
      loan = own_account(owner: @member, amount: 200_000, currency: "EUR", accountable: amortising_loan)
      %w[EUR GBP JPY].each { |currency| ExchangeRate.find_or_create_by!(from_currency: currency, to_currency: "USD", date: AS_OF - 1.month) { |rate| rate.rate = 1 } }
      [ -5_000, 2_000 ].each { |amount| create_transaction(account: mine, date: AS_OF - 1.month, amount: amount) }
      create_transaction(account: loan, date: AS_OF - 1.month, amount: -800, currency: "EUR", kind: "loan_payment")
      rows.each { |amount, currency| create_transaction(account: loan, date: AS_OF - 1.month, amount: amount, currency: currency) }

      projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

      assert_equal [ income, expenses, income - expenses ].map { |amount| amount * 12 },
                   [ projection.annual_income, projection.annual_expenses, projection.annual_contribution.round(2) ], rows.inspect
      [ mine, loan ].each(&:destroy!)
    end
  end

  # Nothing here has a rate into the loan's euros. In pounds alone, 100 repaid
  # and 300 credited leave 600 of the 1,000 charged. Beside a charge in euros,
  # or a repayment in euros or yen, the payments cover what they can't be
  # compared with, and a principal-only transfer pays none of it.
  test "a repayment covers no more than it paid of charges in its own currency" do
    { [ [ [ -100, "GBP" ] ], [ [ 1_000, "GBP" ], [ -300, "GBP" ] ] ] => 2_700,
      [ [ [ -100, "GBP" ] ], [ [ 1_000, "GBP" ] ] ] => 3_000,
      [ [ [ -60, "GBP" ], [ -40, "GBP" ] ], [ [ 1_000, "GBP" ] ] ] => 3_000,
      [ [ [ -1_000, "GBP" ] ], [ [ 1_000, "GBP" ] ] ] => 3_000,
      [ [ [ -1_200, "GBP" ] ], [ [ 1_000, "GBP" ] ] ] => 3_200,
      [ [ [ -100, "GBP" ] ], [ [ 1_000, "GBP" ], [ 500, "EUR" ] ] ] => 3_000,
      [ [ [ -100, "GBP" ], [ -100, "EUR" ] ], [ [ 1_000, "GBP" ] ] ] => 2_200,
      [ [ [ -100, "GBP" ], [ -100, "JPY" ] ], [ [ 1_000, "GBP" ] ] ] => 2_200 }.each do |(repaid, rows), expenses|
      mine = own_account(owner: @member, amount: 1_000)
      loan = own_account(owner: @member, amount: 200_000, currency: "EUR", accountable: amortising_loan)
      %w[EUR GBP JPY].each { |currency| ExchangeRate.find_or_create_by!(from_currency: currency, to_currency: "USD", date: AS_OF - 1.month) { |rate| rate.rate = 1 } }
      [ -5_000, 2_000 ].each { |amount| create_transaction(account: mine, date: AS_OF - 1.month, amount: amount) }
      repaid.each { |amount, currency| create_transaction(account: loan, date: AS_OF - 1.month, amount: amount, currency: currency, kind: "loan_payment") }
      rows.each { |amount, currency| create_transaction(account: loan, date: AS_OF - 1.month, amount: amount, currency: currency) }

      projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

      assert_equal [ 5_000, expenses, 5_000 - expenses ].map { |amount| amount * 12 },
                   [ projection.annual_income, projection.annual_expenses, projection.annual_contribution ].map { |amount| amount.round(2) }, "#{repaid} against #{rows}"
      [ mine, loan ].each(&:destroy!)
    end
  end

  # The 100 repaid covers 100 of the 1,000 charged, with or without 900 of
  # principal moved beside it.
  test "a principal-only transfer pays no charges in a currency with no rate into the loan's" do
    [ true, false ].each do |transferred|
      mine = own_account(owner: @member, amount: 1_000)
      loan = own_account(owner: @member, amount: 200_000, currency: "EUR", accountable: amortising_loan)
      loan.loan.update!(principal_only_transfers: true)
      %w[EUR GBP].each { |currency| ExchangeRate.find_or_create_by!(from_currency: currency, to_currency: "USD", date: AS_OF - 1.month) { |rate| rate.rate = 1 } }
      create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
      create_transfer(from_account: mine, to_account: loan, amount: 900, date: AS_OF - 1.month).outflow_transaction.update!(kind: "loan_payment") if transferred
      create_transaction(account: loan, date: AS_OF - 1.month, amount: -100, currency: "GBP", kind: "loan_payment")
      create_transaction(account: loan, date: AS_OF - 1.month, amount: 1_000, currency: "GBP")

      expected = 2_000 + 100 + 900 + (transferred ? 900 : 0)
      assert_equal expected * 12, RetirementPlan.for(@member).projection(as_of: AS_OF).annual_expenses.round(2), "transferred: #{transferred}"
      [ mine, loan ].each(&:destroy!)
    end
  end

  # The payment counts through its rate into dollars, so the interest would be
  # counted beside it.
  test "a repayment that cannot be compared with the loan's charges covers them" do
    { "GBP" => "EUR", "EUR" => "GBP" }.each do |repaid_in, charged_in|
      mine = own_account(owner: @member, amount: 1_000)
      loan = own_account(owner: @member, amount: 200_000, currency: "EUR", accountable: amortising_loan)
      %w[EUR GBP].each { |currency| ExchangeRate.find_or_create_by!(from_currency: currency, to_currency: "USD", date: AS_OF - 1.month) { |rate| rate.rate = 1 } }
      create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
      create_transaction(account: loan, date: AS_OF - 1.month, amount: -1_000, currency: repaid_in, kind: "loan_payment")
      create_transaction(account: loan, date: AS_OF - 1.month, amount: 600, currency: charged_in)

      assert_equal BigDecimal("36000"), RetirementPlan.for(@member).projection(as_of: AS_OF).annual_expenses, "repaid in #{repaid_in}"
      [ mine, loan ].each(&:destroy!)
    end
  end

  # The planner budgets the scheduled principal and interest, so a premium
  # charged to the loan is a living cost of its own, whether or not the month's
  # interest is posted beside it. The loan is charged 600 of interest a month,
  # which a lender can post in several rows.
  test "a premium charged to the loan stays in living costs" do
    { [ 610, 200 ] => 200, [ 200, 580 ] => 200, [ 200 ] => 200, [ 600, 900 ] => 900,
      [ 150, 150, 150, 150, 45 ] => 45, [ 350, 250, 200 ] => 200, [ 700, 600 ] => 700, [ 400, 350, 250 ] => 400,
      [ 590, 10 ] => 10, [ 540, 60 ] => 60, [ 350, 380 ] => 350, [ 20 ] * 30 => 0,
      [ 300 ] => 0, [ 299 ] => 299, [ 720 ] => 0, [ 721 ] => 721 }.each do |charges, kept|
      mine, loan = loan_charged(charges)

      projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

      assert_equal (2_000 + kept) * 12, projection.annual_living_costs, "charges of #{charges}"
      assert_equal BigDecimal("42000"), projection.annual_expenses, "charges of #{charges}"
      [ mine, loan ].each(&:destroy!)
    end
  end

  # The loan is charged about 20 of interest a day. In February 2026 that is 28
  # postings, or 20 on weekdays, where a Monday's covers three days in one
  # posting, two or three, or a Friday's does. One lender missed a day, and one
  # was shut for five. On the 1st and the 28th, weekend days, a premium has
  # postings on one side of it only.
  test "a premium beside interest posted daily stays in living costs" do
    february = Date.new(2026, 2, 1)..Date.new(2026, 2, 28)
    weekdays = february.select(&:on_weekday?)
    postings = {
      "every day" => february.map { |date| [ date, 20 ] },
      "Mondays in one" => weekdays.map { |date| [ date, date.monday? ? 60 : 20 ] },
      "a day missed" => february.reject { |date| date.day == 12 }.map { |date| [ date, date.day == 13 ? 40 : 20 ] },
      "Fridays in one" => weekdays.map { |date| [ date, date.friday? ? 60 : 20 ] },
      "Mondays in two" => weekdays.flat_map { |date| date.monday? ? [ [ date, 20 ], [ date, 40 ] ] : [ [ date, 20 ] ] },
      "Mondays in three" => weekdays.flat_map { |date| [ [ date, 19 ] ] * (date.monday? ? 3 : 1) },
      "a long holiday" => february.reject { |date| date.day.in?(5..8) }.map { |date| [ date, date.day == 9 ? 100 : 20 ] }
    }

    postings.each do |label, interest|
      { [] => 0, [ [ 11, 45 ] ] => 45, [ [ 7, 15 ] ] => 15, [ [ 11, 200 ] ] => 200, [ [ 2, 45 ], [ 7, 200 ] ] => 245, [ [ 1, 65 ] ] => 65, [ [ 28, 65 ] ] => 65 }.each do |others, kept|
        mine, loan = loan_charged([])
        (interest + others.map { |day, amount| [ Date.new(2026, 2, day), amount ] })
          .each { |date, amount| create_transaction(account: loan, date: date, amount: amount) }

        assert_equal (2_000 + kept) * 12, RetirementPlan.for(@member).projection(as_of: AS_OF).annual_living_costs, "#{label} and #{others}"
        [ mine, loan ].each(&:destroy!)
      end
    end
  end

  # The days a premium of two days' interest would be for already have interest:
  # the weekend's comes with Monday's, or ahead with Friday's.
  test "a premium on a weekend no interest is posted on stays in living costs" do
    february = Date.new(2026, 2, 1)..Date.new(2026, 2, 28)
    weekdays = february.select(&:on_weekday?)
    after = weekdays.map { |date| [ date, date.monday? ? 60 : 20 ] }
    ahead = weekdays.map { |date| [ date, date.friday? ? 60 : 20 ] }
    in_two = weekdays.flat_map { |date| date.monday? ? [ [ date, 20 ], [ date, 40 ] ] : [ [ date, 20 ] ] }

    [ [ after, 7, 43, 43 ], [ after, 8, 43, 43 ], [ after, 14, 37, 37 ], [ in_two, 7, 43, 43 ],
      [ ahead, 7, 43, 43 ], [ ahead, 14, 37, 37 ] ].each do |interest, day, amount, kept|
      mine, loan = loan_charged([])
      [ *interest, [ Date.new(2026, 2, day), amount ] ].each { |date, posted| create_transaction(account: loan, date: date, amount: posted) }

      assert_equal (2_000 + kept) * 12, RetirementPlan.for(@member).projection(as_of: AS_OF).annual_living_costs, "#{amount} on the #{day}th beside #{interest.first(6).map(&:last)}"
      [ mine, loan ].each(&:destroy!)
    end
  end

  # The lender posts weekends after them and a holiday ahead of it, or the other
  # way round, or both after. With no premium, all 560 is interest.
  test "a premium on a weekend stays in living costs whichever way a holiday is posted" do
    weekdays = (Date.new(2026, 2, 1)..Date.new(2026, 2, 28)).select(&:on_weekday?)
    holiday_ahead = weekdays.reject { |date| date.day == 12 }.map { |date| [ date, date.monday? ? 60 : (date.day == 11 ? 40 : 20) ] }
    holiday_after = weekdays.reject { |date| date.day == 11 }.map { |date| [ date, date.friday? ? 60 : (date.day == 12 ? 40 : 20) ] }

    both_after = weekdays.reject { |date| date.day == 11 }.map { |date| [ date, date.monday? ? 60 : (date.day == 12 ? 40 : 20) ] }

    [ holiday_ahead, holiday_after, both_after ].each do |interest|
      { 7 => 43, 8 => 43, 14 => 37, 21 => 43, nil => 0 }.each do |day, kept|
        mine, loan = loan_charged([])
        loan.loan.update!(interest_rate: BigDecimal("3.65"), day_count_convention: "actual_365")
        interest.each { |date, posted| create_transaction(account: loan, date: date, amount: posted) }
        create_transaction(account: loan, date: Date.new(2026, 2, day), amount: kept) if day

        assert_equal (2_000 + kept) * 12, RetirementPlan.for(@member).projection(as_of: AS_OF).annual_living_costs, "#{kept} on the #{day}th beside #{interest.first(9).map(&:last)}"
        [ mine, loan ].each(&:destroy!)
      end
    end
  end

  # Each premium is near three days' interest, but the other postings already
  # make up the month, day by day or with weekends together.
  test "a premium worth several days' interest stays when the month adds up without it" do
    [ 60, 65 ].each do |premium|
      { [ 20 ] * 28 => premium, [ 20 ] * 30 => premium, [ 20 ] * 16 + [ 60 ] * 4 => premium,
        [ BigDecimal("19.97") ] * 16 + [ BigDecimal("59.92") ] * 4 => premium, [ 20 ] * 15 + [ 60 ] * 4 => 0 }.each do |interest, kept|
        mine, loan = loan_charged(interest + [ premium ])

        assert_equal (2_000 + kept) * 12, RetirementPlan.for(@member).projection(as_of: AS_OF).annual_living_costs, "#{premium} beside #{interest.tally}"
        [ mine, loan ].each(&:destroy!)
      end
    end
  end

  # September 2025 opens on a Monday, whose posting has two days of August in it,
  # and Thursday the 4th is a holiday: 32 days, and 30 without Friday's two. In
  # October the lender posts ahead: Friday the 31st has two days of November, and
  # Wednesday the 22nd the holiday after it. A lender that posts weekends after
  # them can still post a holiday ahead, as on Wednesday the 3rd of September, or
  # one holiday after it and the next ahead, as on the 3rd and the 4th, or on
  # Friday the 17th of October and Monday the 20th.
  test "several days' interest beside days with no posting is not taken for a premium" do
    [ [ 9, [ 4 ], ->(date) { date.monday? ? 60 : (date.day == 5 ? 40 : 20) } ],
      [ 9, [ 4 ], ->(date) { date.monday? ? 60 : (date.day == 3 ? 40 : 20) } ],
      [ 9, [ 2, 5 ], ->(date) { date.monday? ? 60 : (date.day.in?([ 3, 4 ]) ? 40 : 20) } ],
      [ 10, [ 16, 21 ], ->(date) { date.day == 17 ? 80 : (date.friday? ? 60 : (date.day == 20 ? 40 : 20)) } ],
      [ 10, [ 23 ], ->(date) { date.friday? ? 60 : (date.day == 22 ? 40 : 20) } ] ].each do |month, holidays, interest|
      mine = own_account(owner: @member, amount: 1_000)
      loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
      days = Date.new(2025, month, 1).all_month
      create_transaction(account: mine, date: days.first, amount: 2_000)
      create_transfer(from_account: mine, to_account: loan, amount: 1_500, date: days.first).outflow_transaction.update!(kind: "loan_payment")
      days.select(&:on_weekday?).reject { |date| date.day.in?(holidays) }.each { |date| create_transaction(account: loan, date: date, amount: interest.call(date)) }

      assert_equal BigDecimal("24000"), RetirementPlan.for(@member).projection(as_of: AS_OF).annual_living_costs, "month #{month}, holidays #{holidays}"
      [ mine, loan ].each(&:destroy!)
    end
  end

  # Read the way the lender posts weekends, the premium on Sunday the 30th of
  # March 2025 runs into April, and the one on Saturday the 2nd of August into
  # July. Those days have no postings in the month to compare with.
  test "a premium at either end of a month stays in living costs beside a holiday posted the other way" do
    [ [ Date.new(2025, 3, 30), 28, ->(date) { date.monday? ? 60 : (date.day == 27 ? 40 : 20) } ],
      [ Date.new(2025, 8, 2), 4, ->(date) { date.friday? ? 60 : (date.day == 5 ? 40 : 20) } ] ].each do |premium, holiday, interest|
      mine = own_account(owner: @member, amount: 1_000)
      loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
      days = premium.all_month
      create_transaction(account: mine, date: days.first, amount: 2_000)
      create_transfer(from_account: mine, to_account: loan, amount: 1_500, date: days.first).outflow_transaction.update!(kind: "loan_payment")
      days.select(&:on_weekday?).reject { |date| date.day == holiday }.each { |date| create_transaction(account: loan, date: date, amount: interest.call(date)) }
      create_transaction(account: loan, date: premium, amount: 65)

      assert_equal BigDecimal("24780"), RetirementPlan.for(@member).projection(as_of: AS_OF).annual_living_costs, "premium on #{premium}"
      [ mine, loan ].each(&:destroy!)
    end
  end

  # December 2025 opens on a Monday, whose posting has two days of November in
  # it. A repayment on the 9th takes the day's interest from 22 to 20, so the rest
  # comes to 30 days of 20, or nearly. So it does with Wednesday the 3rd a holiday
  # posted ahead, on Tuesday.
  test "a weekend's interest on the first of the month is not taken for a premium" do
    [ nil, 3 ].each do |holiday|
      mine = own_account(owner: @member, amount: 1_000)
      loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
      december = Date.new(2025, 12, 1).all_month
      create_transaction(account: mine, date: december.first, amount: 2_000)
      create_transfer(from_account: mine, to_account: loan, amount: 1_500, date: december.first).outflow_transaction.update!(kind: "loan_payment")
      december.select(&:on_weekday?).reject { |date| date.day == holiday }.each do |date|
        day = date.day < 10 ? 22 : 20
        create_transaction(account: loan, date: date, amount: date.monday? ? day * 3 : (date.day + 1 == holiday ? day * 2 : day))
      end

      assert_equal BigDecimal("24000"), RetirementPlan.for(@member).projection(as_of: AS_OF).annual_living_costs, "holiday on #{holiday.inspect}"
      [ mine, loan ].each(&:destroy!)
    end
  end

  # Two days' interest of 25 is not a day's 20, so it is left with the others.
  # With weekends all posted after them, the days it was for do not matter.
  test "a premium stays when two days of the month have another amount of interest" do
    mine = own_account(owner: @member, amount: 1_000)
    loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
    december = Date.new(2025, 12, 1).all_month
    create_transaction(account: mine, date: december.first, amount: 2_000)
    create_transfer(from_account: mine, to_account: loan, amount: 1_500, date: december.first).outflow_transaction.update!(kind: "loan_payment")
    december.select(&:on_weekday?).each { |date| create_transaction(account: loan, date: date, amount: date.monday? ? 60 : (date.day.in?([ 10, 17 ]) ? 25 : 20)) }
    create_transaction(account: loan, date: Date.new(2025, 12, 13), amount: 43)

    assert_equal (2_000 + 43 + 50) * 12, RetirementPlan.for(@member).projection(as_of: AS_OF).annual_living_costs
  end

  # An extra repayment on the 14th takes the day's interest from 20 to 19.50.
  test "a premium beside weekends posted together stays when the daily interest changes" do
    { 11 => 60, nil => 0 }.each do |premium_on, kept|
      mine, loan = loan_charged([])
      (Date.new(2026, 2, 1)..Date.new(2026, 2, 28)).select(&:on_weekday?).each do |date|
        day = date.day > 14 ? BigDecimal("19.5") : 20
        create_transaction(account: loan, date: date, amount: date.monday? ? day * 3 : day)
      end
      create_transaction(account: loan, date: Date.new(2026, 2, premium_on), amount: 60) if premium_on

      assert_equal (2_000 + kept) * 12, RetirementPlan.for(@member).projection(as_of: AS_OF).annual_living_costs
      [ mine, loan ].each(&:destroy!)
    end
  end

  # 200,000 at 3.6% is 600 for a twelfth of a year. By the day it is 552.33 for
  # February's 28, or 611.51 for the 31 to a payment on the 15th. The premium of
  # 45 brings February's near 600.
  test "a month's interest is judged by the loan's day count" do
    { [ "actual_365", 276.16, 276.17, 45 ] => 45, [ "actual_actual", 276.16, 276.17, 45 ] => 45,
      [ "actual_365", 305.75, 305.76, 45 ] => 45, [ "thirty_360", 300, 300, 45 ] => 45 }.each do |(convention, *charges), kept|
      mine, loan = loan_charged(charges)
      loan.loan.update!(day_count_convention: convention, start_date: Date.new(2025, 6, 15))

      assert_equal (2_000 + kept) * 12, RetirementPlan.for(@member).projection(as_of: AS_OF).annual_living_costs, "#{charges} by #{convention}"
      [ mine, loan ].each(&:destroy!)
    end
  end

  # 600 is a month's interest to the cent.
  test "a transfer's fee on the loan is not taken for the month's interest" do
    mine, loan = loan_charged([])
    fee = create_transaction(account: loan, date: AS_OF - 1.month, amount: 600).transaction
    Transfer.find_by!(outflow_transaction: mine.transactions.loan_payment.sole).fee_transactions << fee

    assert_equal BigDecimal("31200"), RetirementPlan.for(@member).projection(as_of: AS_OF).annual_living_costs
  end

  # Due on the 15th, so the payment of 15 February pays the interest from 15
  # January: 600 at 3.6%, or 266.67 at 1.6%. A lender that charges by the
  # calendar month has February's at the rate it opened on.
  test "a month's interest is judged at the rate its payment period or the month opened on" do
    { [ "2026-02-01", 600 ] => 0, [ "2026-02-01", 267 ] => 0, [ "2026-02-01", 267, 400 ] => 400, [ "2026-01-16", 600 ] => 0,
      [ "2026-01-15", 600 ] => 600, [ "2026-02-02", 267 ] => 267 }.each do |(reset_on, interest, premium), kept|
      loan = own_account(owner: @member, amount: 200_000,
                         accountable: Loan.new(rate_type: "variable", interest_rate: 3.6, term_months: 300, initial_balance: 200_000,
                                               start_date: Date.new(2025, 6, 15), variable_rate_schedule: { reset_on => "1.6" }))
      mine = pay_loan_with_interest(loan, interest: interest)
      create_transaction(account: loan, date: AS_OF - 1.month, amount: premium) if premium

      assert_equal (2_000 + kept) * 12, RetirementPlan.for(@member).projection(as_of: AS_OF).annual_living_costs, "#{[ interest, premium ].compact} with a reset on #{reset_on}"
      [ mine, loan ].each(&:destroy!)
    end
  end

  # A provider can date a loan's first rate on the day it starts.
  test "a loan's first interest is judged at the rate it started on" do
    loan = own_account(owner: @member, amount: 200_000,
                       accountable: Loan.new(rate_type: "variable", interest_rate: 3.6, term_months: 300, initial_balance: 200_000,
                                             start_date: Date.new(2026, 2, 10), variable_rate_schedule: { "2026-02-10" => "1.6" }))
    pay_loan_with_interest(loan, interest: 267)

    assert_equal BigDecimal("24000"), RetirementPlan.for(@member).projection(as_of: AS_OF).annual_living_costs
  end

  # 150,000 of the 200,000 was repaid after the month: its interest was on the
  # whole amount.
  test "a month's interest is judged on what was owed then" do
    _, loan = loan_charged([ 600, 200 ], owing: 50_000)
    Balance.create!(account: loan, date: AS_OF - 2.months, balance: 200_000, start_non_cash_balance: 200_000, currency: "USD")

    assert_equal BigDecimal("26400"), RetirementPlan.for(@member).projection(as_of: AS_OF).annual_living_costs
  end

  # Half was repaid on 25 January. The period from 15 January to 15 February
  # opened on 200,000, so its interest is 600; February opened on 100,000, so by
  # the month it is 300. A payment on the 15th is not in what the period opened on.
  test "a month's interest is judged on what was owed as its own period opened" do
    { [ 600 ] => 0, [ 300 ] => 0, [ 300, 300 ] => 300, [ 305, 290 ] => 290, [ 600, 200 ] => 200, [ 300, 100 ] => 100, [ 721 ] => 721 }.each do |charges, kept|
      loan = own_account(owner: @member, amount: 100_000,
                         accountable: Loan.new(rate_type: "fixed", interest_rate: 3.6, term_months: 300, initial_balance: 200_000, start_date: Date.new(2025, 6, 15)))
      { 14 => 400_000, 15 => 200_000, 25 => 100_000 }.each { |day, owed| Balance.create!(account: loan, date: Date.new(2026, 1, day), balance: owed, start_non_cash_balance: owed, currency: "USD") }
      mine = pay_loan_with_interest(loan, interest: charges.first)
      charges.drop(1).each { |amount| create_transaction(account: loan, date: AS_OF - 1.month, amount: amount) }

      assert_equal (2_000 + kept) * 12, RetirementPlan.for(@member).projection(as_of: AS_OF).annual_living_costs, "charges of #{charges}"
      [ mine, loan ].each(&:destroy!)
    end
  end

  # Splitting an entry leaves it excluded beside its parts.
  test "an entry left out of reports is not taken for the month's interest" do
    _, loan = loan_charged([ 400, 200 ])
    create_transaction(account: loan, date: AS_OF - 1.month, amount: 600).update!(excluded: true)
    create_transaction(account: loan, date: AS_OF - 1.month, amount: 600).transaction.update!(extra: { "plaid" => { "pending" => true } })
    create_transaction(account: loan, date: AS_OF - 1.month, amount: 600, kind: "one_time")

    assert_equal BigDecimal("24000"), RetirementPlan.for(@member).projection(as_of: AS_OF).annual_living_costs
  end

  test "interest in another currency is judged in the loan's" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: AS_OF - 1.month, rate: 2.4)
    _, loan = loan_charged([])
    create_transaction(account: loan, date: AS_OF - 1.month, amount: 250, currency: "EUR")

    assert_equal BigDecimal("24000"), RetirementPlan.for(@member).projection(as_of: AS_OF).annual_living_costs
  end

  # Auto-match can pair a loan payment with an unrelated credit of the same
  # amount on the loan. Until the user confirms it, it says nothing about the
  # loan: 2,000 + 1,500 + 600 a month.
  test "an unconfirmed match pays none of the loan's interest" do
    mine = own_account(owner: @member, amount: 1_000)
    loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
    transfer = create_transfer(from_account: mine, to_account: loan, amount: 1_500, date: AS_OF - 1.month)
    transfer.outflow_transaction.update!(kind: "loan_payment")
    transfer.inflow_transaction.update!(kind: "standard")
    transfer.update!(status: "pending")
    create_transaction(account: loan, date: AS_OF - 1.month, amount: 600)

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("31200"), projection.annual_living_costs
    assert_equal BigDecimal("49200"), projection.annual_expenses
  end

  # A loan_payment recorded on the loan going out of it (positive), with no
  # match, pays some other loan: it is spending, but none of this loan's
  # interest.
  test "a payment out of the loan pays none of its interest" do
    mine = own_account(owner: @member, amount: 1_000)
    loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
    create_transaction(account: loan, date: AS_OF - 1.month, amount: 1_000, kind: "loan_payment")
    create_transaction(account: loan, date: AS_OF - 1.month, amount: 600)

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("31200"), projection.annual_living_costs
    assert_equal BigDecimal("43200"), projection.annual_expenses
  end

  # Paid in February only: January's interest has no payment to cover it.
  # January is 2,600 and February 2,000 (3,500 with the payment), so the
  # medians are 2,300 and 3,050 a month.
  test "interest in a month with no counted payment stays" do
    mine = own_account(owner: @member, amount: 1_000)
    loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
    [ Date.new(2026, 1, 15), Date.new(2026, 2, 15) ].each do |date|
      create_transaction(account: mine, date: date, amount: 2_000)
      create_transaction(account: loan, date: date, amount: 600)
    end
    create_transfer(from_account: mine, to_account: loan, amount: 1_500, date: Date.new(2026, 2, 15)).outflow_transaction.update!(kind: "loan_payment")

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("27600"), projection.annual_living_costs
    assert_equal BigDecimal("36600"), projection.annual_expenses
  end

  # Checking pays Loan A and Loan A pays Loan B. Both payments are spending;
  # only the two loans' interest goes.
  test "a loan's payment to another loan still counts" do
    mine = own_account(owner: @member, amount: 1_000)
    loan_a = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
    loan_b = own_account(owner: @member, amount: 50_000, accountable: amortising_loan)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
    create_transfer(from_account: mine, to_account: loan_a, amount: 1_500, date: AS_OF - 1.month).outflow_transaction.update!(kind: "loan_payment")
    create_transfer(from_account: loan_a, to_account: loan_b, amount: 1_000, date: AS_OF - 1.month).outflow_transaction.update!(kind: "loan_payment")
    create_transaction(account: loan_a, date: AS_OF - 1.month, amount: 600)
    create_transaction(account: loan_b, date: AS_OF - 1.month, amount: 150)

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("54000"), projection.annual_expenses
    assert_equal BigDecimal("24000"), projection.annual_living_costs
  end

  # A GBP payment into a USD loan with no GBP to USD rate is left out of the
  # income statement, so it pays none of the loan's interest. With a rate,
  # the same payment counts and the interest goes.
  test "a payment with no rate into the family's currency leaves the interest in" do
    pounds = own_account(owner: @member, amount: 1_000, currency: "GBP")
    mine = own_account(owner: @member, amount: 1_000)
    loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
    create_transfer(from_account: pounds, to_account: loan, amount: 1_000, date: AS_OF - 1.month, currency: "GBP")
      .outflow_transaction.update!(kind: "loan_payment")
    create_transaction(account: loan, date: AS_OF - 1.month, amount: 600)

    without_rate = RetirementPlan.for(@member).projection(as_of: AS_OF)
    ExchangeRate.create!(from_currency: "GBP", to_currency: "USD", date: AS_OF - 1.month, rate: 1.5)
    with_rate = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal [ BigDecimal("31200"), BigDecimal("31200") ], [ without_rate.annual_living_costs, without_rate.annual_expenses ]
    assert_equal [ BigDecimal("24000"), BigDecimal("42000") ], [ with_rate.annual_living_costs, with_rate.annual_expenses ]
  end

  # Spending on a line of credit is drawn on the loan itself, so its rows are
  # not only interest. They all stay, paid or not.
  test "a line of credit keeps its charges" do
    mine = own_account(owner: @member, amount: 1_000)
    line = own_account(owner: @member, amount: 5_000, accountable: amortising_loan(subtype: "line_of_credit"))
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
    create_transfer(from_account: mine, to_account: line, amount: 500, date: AS_OF - 1.month).outflow_transaction.update!(kind: "loan_payment")
    create_transaction(account: line, date: AS_OF - 1.month, amount: 600)

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("31200"), projection.annual_living_costs
    assert_equal BigDecimal("37200"), projection.annual_expenses
  end

  # A home-equity loan is often drawn on like a line of credit, so it is
  # spared the same way: a draw on it stays spending in a month it is paid.
  test "a home-equity loan keeps its charges" do
    mine = own_account(owner: @member, amount: 1_000)
    loan = own_account(owner: @member, amount: 50_000, accountable: amortising_loan(subtype: "home_equity"))
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
    create_transfer(from_account: mine, to_account: loan, amount: 500, date: AS_OF - 1.month).outflow_transaction.update!(kind: "loan_payment")
    create_transaction(account: loan, date: AS_OF - 1.month, amount: 600)

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("31200"), projection.annual_living_costs
    assert_equal BigDecimal("37200"), projection.annual_expenses
  end

  # A loan with no repayment terms has no stream of its own, and may be a
  # line of credit linked as a Loan with no subtype, so its rows stay
  # spending in a month it is repaid.
  test "a loan with no repayment terms keeps its charges" do
    mine = own_account(owner: @member, amount: 1_000)
    line = own_account(owner: @member, amount: 5_000, accountable: Loan.new)
    12.times do |i|
      date = Date.new(2025, 3, 15) + i.months
      create_transaction(account: mine, date: date, amount: 2_000)
      create_transaction(account: line, date: date, amount: -300, kind: "loan_payment")
      create_transaction(account: line, date: date, amount: 40)
    end

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("24480"), projection.annual_living_costs
    assert_equal BigDecimal("28080"), projection.annual_expenses
  end

  # Its term is over but 5,000 is still owed, so the planner gives it no
  # repayment stream and its charges are the only record of its cost. The
  # savings rate counts the payment itself, so its spending leaves them out.
  test "a loan still owed after its last scheduled payment keeps its charges in living costs" do
    pay_loan_with_interest(ended_loan(balance: 5_000))

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("31200"), projection.annual_living_costs
    assert_equal BigDecimal("42000"), projection.annual_expenses
  end

  # The line seeded on the first save and the FI number agree, and the loan
  # gets no line of its own.
  test "the seeded living costs keep the charges of a loan its schedule no longer covers" do
    pay_loan_with_interest(ended_loan(balance: 5_000))
    plan = RetirementPlan.create!(user: @member, birth_year: 1980)

    plan.seed_streams!(as_of: AS_OF)

    assert_equal [ [ "seeded_living_costs", BigDecimal("31200") ] ], plan.streams.pluck(:source, :annual_amount)
    assert_equal BigDecimal("31200"), RetirementPlan.find(plan.id).projection(as_of: AS_OF).annual_living_costs
  end

  # A payment due on the reference date is no longer ahead; one due the day
  # after is, and the planner seeds its repayment. It is charged 25 a
  # month on the 5,000 owed.
  test "a loan's charges leave living costs while a scheduled payment is still ahead" do
    { AS_OF => "24300", AS_OF + 1.day => "24000" }.each do |last_payment, living_costs|
      loan = ended_loan(balance: 5_000, last_payment: last_payment)
      assert_equal last_payment, loan.loan.amortization_schedule.payoff_date, "premise: the last payment"
      mine = pay_loan_with_interest(loan, interest: 25)

      projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

      assert_equal BigDecimal(living_costs), projection.annual_living_costs, "last payment on #{last_payment}"
      assert_equal BigDecimal("42000"), projection.annual_expenses, "last payment on #{last_payment}"
      [ mine, loan ].each(&:destroy!)
    end
  end

  test "a paid-off loan's charges leave living costs" do
    pay_loan_with_interest(ended_loan(balance: 0))

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("24000"), projection.annual_living_costs
    assert_equal BigDecimal("42000"), projection.annual_expenses
  end

  test "beside a running loan, only the loan past its last payment keeps its charges" do
    mine = pay_loan_with_interest(ended_loan(balance: 5_000))
    running = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
    create_transfer(from_account: mine, to_account: running, amount: 1_000, date: AS_OF - 1.month).outflow_transaction.update!(kind: "loan_payment")
    create_transaction(account: running, date: AS_OF - 1.month, amount: 700)

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("31200"), projection.annual_living_costs
    assert_equal BigDecimal("54000"), projection.annual_expenses
  end

  # Paying the loan off changes no transaction, so only the ids left out tell
  # the two cached medians apart.
  test "a cached living-costs figure is not reused once the loan is paid off" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    loan = ended_loan(balance: 5_000)
    pay_loan_with_interest(loan)
    living_costs = -> { RetirementPlan.for(User.find(@member.id)).projection(as_of: AS_OF).annual_living_costs }

    assert_equal BigDecimal("31200"), living_costs.call
    loan.update_columns(balance: 0)
    assert_equal BigDecimal("24000"), living_costs.call
  end

  # Some of the loans have no start date or principal of their own, which are then
  # read from the account's first valuation. Others have no valuation either, and
  # start on the day before the account's first entry.
  test "more loans add no queries" do
    loans = -> do
      2.times { pay_loan_with_interest(ended_loan(balance: 5_000)) }
      2.times do
        loan = own_account(owner: @member, amount: 200_000, accountable: Loan.new(rate_type: "fixed", interest_rate: 6, term_months: 300))
        create_valuation(account: loan, date: AS_OF - 2.years, amount: 200_000)
        pay_loan_with_interest(loan)
      end
      2.times { pay_loan_with_interest(own_account(owner: @member, amount: 200_000, accountable: amortising_loan)) }
    end
    queries = -> do
      count = 0
      counter = ->(*, payload) { count += 1 unless payload[:cached] || payload[:name] == "SCHEMA" }
      plan = RetirementPlan.for(User.find(@member.id))
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        ActiveRecord::Base.uncached { plan.projection(as_of: AS_OF) }
      end
      count
    end
    loans.call
    queries.call
    before = queries.call
    loans.call

    assert_equal before, queries.call
  end

  test "beside a loan with repayment terms, a loan without them keeps its charges" do
    mine = own_account(owner: @member, amount: 1_000)
    loan = own_account(owner: @member, amount: 200_000, accountable: amortising_loan)
    line = own_account(owner: @member, amount: 5_000, accountable: Loan.new)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
    [ loan, line ].each { |account| create_transaction(account: account, date: AS_OF - 1.month, amount: -300, kind: "loan_payment") }
    create_transaction(account: loan, date: AS_OF - 1.month, amount: 600)
    create_transaction(account: line, date: AS_OF - 1.month, amount: 40)

    # 2,000 + 300 + 300, the 300 of interest the repayment left, and the line's 40.
    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    assert_equal BigDecimal("24480"), projection.annual_living_costs
    assert_equal BigDecimal("35280"), projection.annual_expenses
  end

  # AS_OF is 15 March 2026, so the window is 1 March 2025 to 28 February 2026.
  test "the FI number reads the 12 whole months before the reference month" do
    mine = own_account(owner: @member, amount: 1_000)
    create_transaction(account: mine, date: Date.new(2025, 3, 1), amount: 1_000)
    create_transaction(account: mine, date: Date.new(2026, 2, 28), amount: 3_000)
    create_transaction(account: mine, date: Date.new(2025, 2, 28), amount: 9_000)
    create_transaction(account: mine, date: Date.new(2026, 3, 1), amount: 9_000)

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    # The median of 1,000 and 3,000; either day outside would make it 3,000.
    assert_equal BigDecimal("24000"), projection.annual_living_costs
    assert_equal BigDecimal("600000"), projection.fi_number
    # The savings rate's spending reads the same window.
    assert_equal BigDecimal("24000"), projection.annual_expenses
  end

  # Over all history, years of sparse early months would set the median: the
  # savings rate compares the same 12 whole months the FI number reads.
  test "the savings rate reads income over the 12 whole months before the reference month" do
    mine = own_account(owner: @member, amount: 1_000)
    create_transaction(account: mine, date: Date.new(2025, 3, 1), amount: -4_000)
    create_transaction(account: mine, date: Date.new(2026, 2, 28), amount: -6_000)
    [ Date.new(2024, 1, 10), Date.new(2024, 2, 10), Date.new(2025, 2, 28), Date.new(2026, 3, 1) ].each do |date|
      create_transaction(account: mine, date: date, amount: -100)
    end

    projection = RetirementPlan.for(@member).projection(as_of: AS_OF)

    # The median of 4,000 and 6,000; any month outside would pull it down.
    assert_equal BigDecimal("60000"), projection.annual_income
  end

  test "the settings form's savings figures read the same window" do
    mine = own_account(owner: @member, amount: 1_000)
    create_transaction(account: mine, date: Date.new(2026, 2, 10), amount: -5_000)
    create_transaction(account: mine, date: Date.new(2026, 2, 10), amount: 1_000)
    create_transaction(account: mine, date: Date.new(2026, 3, 1), amount: -100)
    create_transaction(account: mine, date: Date.new(2026, 3, 1), amount: 9_000)

    projection = RetirementPlan.for(@member).savings_projection(as_of: AS_OF)

    assert_equal BigDecimal("60000"), projection.annual_income
    assert_equal BigDecimal("12000"), projection.annual_expenses
  end

  test "the projection runs on the plan's own settings" do
    mine = own_account(owner: @member, amount: 1_000)
    create_transaction(account: mine, date: AS_OF - 1.month, amount: 1_000)
    plan = RetirementPlan.new(user: @member, safe_withdrawal_rate: BigDecimal("0.05"),
                              expected_annual_return: BigDecimal("0.07"), savings_rate: BigDecimal("0.3"),
                              retirement_date: AS_OF.advance(years: 10))

    projection = plan.projection(as_of: AS_OF)

    assert_equal BigDecimal("240000"), projection.fi_number
    assert_equal BigDecimal("0.3"), projection.effective_savings_rate
  end

  test "the plan's figures come from its own user, never the current request" do
    mine = own_account(owner: @member, amount: 1_000)
    create_transaction(account: mine, date: AS_OF, amount: 1_000)
    plan = RetirementPlan.new(user: @member)
    Current.expects(:user).never
    Current.expects(:family).never

    assert_equal BigDecimal("1000"), plan.projection(as_of: AS_OF).current_assets
    assert_equal 0, plan.unconverted_account_count(as_of: AS_OF)
  end

  private
    # Rate, term and principal: enough for Loan#amortizable?. Owing 200,000 it
    # is charged 600 of interest a month.
    def amortising_loan(subtype: nil)
      Loan.new(subtype: subtype, rate_type: "fixed", interest_rate: 3.6, term_months: 300, initial_balance: 200_000)
    end

    # A twelve-payment loan, the last of them due on `last_payment`.
    def ended_loan(balance:, last_payment: AS_OF - 2.months)
      loan = Loan.new(rate_type: "fixed", interest_rate: 6, term_months: 12, initial_balance: 60_000, start_date: last_payment - 12.months)
      own_account(owner: @member, amount: balance, accountable: loan)
    end

    # The member spends 2,000 last month and pays 1,500 to a running loan with
    # these charges. Returns the paying account and the loan.
    def loan_charged(amounts, owing: 200_000)
      mine = own_account(owner: @member, amount: 1_000)
      loan = own_account(owner: @member, amount: owing, accountable: amortising_loan)
      create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
      create_transfer(from_account: mine, to_account: loan, amount: 1_500, date: AS_OF - 1.month).outflow_transaction.update!(kind: "loan_payment")
      amounts.each { |amount| create_transaction(account: loan, date: AS_OF - 1.month, amount: amount) }
      [ mine, loan ]
    end

    # The member spends 2,000 last month and pays the loan 1,500, which was
    # charged 600 of interest. Returns the paying account.
    def pay_loan_with_interest(loan, interest: 600)
      mine = own_account(owner: @member, amount: 1_000)
      create_transaction(account: mine, date: AS_OF - 1.month, amount: 2_000)
      create_transfer(from_account: mine, to_account: loan, amount: 1_500, date: AS_OF - 1.month).outflow_transaction.update!(kind: "loan_payment")
      create_transaction(account: loan, date: AS_OF - 1.month, amount: interest)
      mine
    end

    def own_account(owner:, amount:, currency: "USD", accountable: Depository.new, date: AS_OF)
      account = Account.create!(
        family: @family, owner: owner, accountable: accountable,
        name: "#{accountable.class.name} #{SecureRandom.hex(3)}", currency: currency, balance: amount
      )
      Balance.create!(account: account, date: date, balance: amount, currency: currency)
      account
    end
end
