require "test_helper"

class Assistant::Function::GetAccountsTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @family = @user.family
    @fn = Assistant::Function::GetAccounts.new(@user)
  end

  test "has correct name" do
    assert_equal "get_accounts", @fn.name
  end

  test "has a description" do
    assert_not_empty @fn.description
  end

  test "is not in strict mode" do
    refute @fn.to_definition[:strict]
  end

  test "returns account ids and omits the balance series by default" do
    result = @fn.call

    assert result[:accounts].any?

    result[:accounts].each do |account|
      assert account[:id].present?
      assert_not account.key?(:historical_balances)
    end
  end

  test "excludes hidden accounts" do
    hidden = @family.accounts.visible.first
    hidden.update!(status: "disabled")

    result = @fn.call

    assert_not_includes result[:accounts].map { |a| a[:id] }, hidden.id
  end

  test "includes a balance series bounded by the requested period when asked" do
    result = @fn.call({ "include_balance_series" => true, "series_period" => "last_30_days" })

    account = result[:accounts].first
    series = account[:historical_balances]

    assert series.present?
    assert series[:start_date] >= 30.days.ago.to_date
    assert_equal Date.current, series[:end_date]
    assert(series[:values].all? { |v| v.is_a?(Numeric) })
  end

  test "falls back to last_365_days for an unknown series period" do
    result = @fn.call({ "include_balance_series" => true, "series_period" => "bogus" })

    series = result[:accounts].first[:historical_balances]

    assert series[:start_date] >= 366.days.ago.to_date
  end

  test "an account starting beyond the period skips its series without failing the call" do
    future_account = @family.accounts.create!(
      name: "Future Start Account",
      balance: 0,
      currency: "USD",
      accountable: Depository.new
    )
    future_account.entries.create!(
      name: "Scheduled opening deposit",
      date: 30.days.from_now.to_date,
      amount: -100,
      currency: "USD",
      entryable: Transaction.new
    )

    result = @fn.call({ "include_balance_series" => true, "series_period" => "last_7_days" })

    assert_not result.key?(:error)

    future_payload = result[:accounts].find { |a| a[:id] == future_account.id }

    assert_not_nil future_payload
    assert_not future_payload.key?(:historical_balances)
    assert(result[:accounts].any? { |a| a.key?(:historical_balances) })
  end

  test "exposes a loan's borrowing terms" do
    result = @fn.call

    loan = result[:accounts].find { |a| a[:id] == accounts(:loan).id }
    terms = loan[:terms]

    assert_equal "Loan", loan[:type]
    assert_equal 3.5, terms[:interest_rate].to_f
    assert_equal 360, terms[:term_months]
    assert_equal "fixed", terms[:rate_type]
    assert terms[:monthly_payment].present?, "a fixed-rate loan has a computable payment"
    assert terms[:monthly_payment_formatted].present?
    assert_not terms.key?(:base_interest_rate)
  end

  # The loan's Overview tab quotes the rate and repayment in force today. Reading
  # the interest_rate column instead told the assistant the loan still charged
  # the rate it opened at, next to a schedule that no longer used it.
  test "reports the rate and repayment in force for a variable-rate loan with a recorded change" do
    loan = accounts(:loan).loan
    base_payment = loan.monthly_payment.amount
    loan.update!(
      rate_type: "variable",
      start_date: Date.current - 2.years,
      rate_changes: [ { effective_date: (Date.current - 1.year).iso8601, rate: "5.0" } ]
    )

    terms = @fn.call[:accounts].find { |a| a[:id] == accounts(:loan).id }[:terms]

    assert_equal "variable", terms[:rate_type]
    assert_equal 5.0, terms[:interest_rate].to_f
    assert_equal 3.5, terms[:base_interest_rate].to_f
    assert_equal loan.reload.amortization_schedule.payment_in_force(Date.current).amount, terms[:monthly_payment]
    assert_operator terms[:monthly_payment], :>, base_payment, "the repayment is resized at the higher rate"
    assert terms[:monthly_payment_formatted].present?
  end

  test "reports the day a loan's current terms stop being fixed" do
    loan = accounts(:loan).loan
    start_date = Date.current - 2.years
    loan.update!(start_date: start_date)
    terms = @fn.call[:accounts].find { |a| a[:id] == accounts(:loan).id }[:terms]
    assert_not terms.key?(:fixed_until)

    loan.update!(term_change_rows: [ { effective_date: start_date.iso8601, term_end_date: (Date.current + 3.years).iso8601 } ])
    terms = @fn.call[:accounts].find { |a| a[:id] == accounts(:loan).id }[:terms]

    assert_equal Date.current + 3.years, terms[:fixed_until]
    assert_equal loan.reload.monthly_payment.amount, terms[:monthly_payment], "the schedule is unchanged"
  end

  # A fixed loan with a recorded term change has more than one repayment too,
  # and the Overview tab quotes the one in force.
  test "reports the repayment in force for a fixed-rate loan with a recorded term change" do
    loan = accounts(:loan).loan
    base_payment = loan.monthly_payment.amount
    loan.update!(
      start_date: Date.current - 2.years,
      term_change_rows: [ { effective_date: (Date.current - 1.year).iso8601, extra_repayment: "100000", payment_after: "recalculate" } ]
    )

    terms = @fn.call[:accounts].find { |a| a[:id] == accounts(:loan).id }[:terms]

    assert_equal "fixed", terms[:rate_type]
    assert_equal loan.reload.amortization_schedule.payment_in_force(Date.current).amount, terms[:monthly_payment]
    assert_operator terms[:monthly_payment], :<, base_payment, "the repayment is resized on the lower balance"
    assert terms[:monthly_payment_formatted].present?
  end

  test "a variable-rate loan with no recorded change reports its base rate and repayment" do
    loan = accounts(:loan).loan
    base_payment = loan.monthly_payment.amount
    loan.update!(rate_type: "variable")

    terms = @fn.call[:accounts].find { |a| a[:id] == accounts(:loan).id }[:terms]

    assert_equal 3.5, terms[:interest_rate].to_f
    assert_not terms.key?(:base_interest_rate)
    assert_equal base_payment, terms[:monthly_payment]
  end

  test "omits monthly_payment for a variable-rate loan whose schedule has run out rather than reporting zero" do
    accounts(:loan).loan.update!(rate_type: "variable", term_months: 12, start_date: Date.current - 3.years)

    terms = @fn.call[:accounts].find { |a| a[:id] == accounts(:loan).id }[:terms]

    assert_equal "variable", terms[:rate_type]
    assert_equal 12, terms[:term_months]
    assert_not terms.key?(:monthly_payment)
    assert_not terms.key?(:monthly_payment_formatted)
  end

  # Switching a loan back to fixed keeps its recorded changes in the column so a
  # later switch can reveal them. They must not leak into a fixed loan's terms.
  test "a fixed-rate loan ignores rate changes left over from a variable period" do
    accounts(:loan).loan.update!(rate_changes: [ { effective_date: (Date.current - 1.year).iso8601, rate: "5.0" } ])

    terms = @fn.call[:accounts].find { |a| a[:id] == accounts(:loan).id }[:terms]

    assert_equal "fixed", terms[:rate_type]
    assert_equal 3.5, terms[:interest_rate].to_f
    assert_not terms.key?(:base_interest_rate)
  end

  test "exposes a credit card's terms" do
    terms = @fn.call[:accounts].find { |a| a[:id] == accounts(:credit_card).id }[:terms]

    assert_equal 18.99, terms[:apr].to_f
    assert_equal 100.0, terms[:minimum_payment].to_f
    assert_equal 95.0, terms[:annual_fee].to_f
    assert_equal 5000.0, terms[:available_credit].to_f
    assert_not terms.key?(:credit_limit)
  end

  test "reports a credit card's percentage minimum on its last statement" do
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, minimum_payment: 100,
                                minimum_payment_percent: 2, minimum_payment_floor: 20)
    # The fixture payment is dated 3 days ago, which lands before or after the
    # 10th depending on today; keep it out of the closed statement.
    entries(:transfer_in).update!(date: Date.current + 1)
    account.entries.create!(name: "Charge", date: Date.current - 40, amount: 2242.12, currency: "USD", entryable: Transaction.new)
    Balance::Materializer.new(account, strategy: :forward).materialize_balances

    terms = @fn.call[:accounts].find { |a| a[:id] == account.id }[:terms]

    assert_equal 44.84, terms[:last_statement_minimum].to_f
    assert_equal 100.0, terms[:minimum_payment].to_f
    assert_equal 2.0, terms[:minimum_payment_percent].to_f
    assert_equal 20.0, terms[:minimum_payment_floor].to_f
  end

  test "keeps a card's stored minimum when its percentage minimum cannot be worked out" do
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: nil, minimum_payment: 100, minimum_payment_percent: 2, minimum_payment_floor: 20)

    terms = @fn.call[:accounts].find { |a| a[:id] == account.id }[:terms]

    assert_equal 100.0, terms[:minimum_payment].to_f
    assert_not terms.key?(:last_statement_minimum)
  end

  test "reports no last statement minimum for a card without a percentage" do
    account = accounts(:credit_card)
    account.credit_card.update!(statement_close_day: 10, due_day: 26, minimum_payment: 100)
    account.entries.create!(name: "Charge", date: Date.current - 40, amount: 2242.12, currency: "USD", entryable: Transaction.new)
    Balance::Materializer.new(account, strategy: :forward).materialize_balances

    terms = @fn.call[:accounts].find { |a| a[:id] == account.id }[:terms]

    assert_not terms.key?(:last_statement_minimum)
  end

  test "reports a card's APR in force today and its step-up" do
    accounts(:credit_card).credit_card.update!(apr: 0, after_intro_apr: 22.9, intro_apr_expires_on: Date.current + 30)

    terms = @fn.call[:accounts].find { |a| a[:id] == accounts(:credit_card).id }[:terms]
    assert_not_nil terms[:apr]
    assert_equal 0.0, terms[:apr].to_f
    assert_equal 22.9, terms[:after_intro_apr].to_f
    assert_equal Date.current + 30, terms[:intro_apr_expires_on]

    accounts(:credit_card).credit_card.update!(intro_apr_expires_on: Date.current)
    terms = @fn.call[:accounts].find { |a| a[:id] == accounts(:credit_card).id }[:terms]
    assert_equal 22.9, terms[:apr].to_f
  end

  test "describes a card's APR in force and its intro rate keys" do
    assert_match(/`apr` is the APR in force on `as_of_date`/, @fn.description)
    assert_match(/`after_intro_apr`.*`intro_apr_expires_on`/m, @fn.description)
  end

  test "reports a credit card's stored credit limit" do
    accounts(:credit_card).credit_card.update!(credit_limit: 6000)

    terms = @fn.call[:accounts].find { |a| a[:id] == accounts(:credit_card).id }[:terms]

    assert_equal 6000.0, terms[:credit_limit].to_f
  end

  test "omits terms entirely for an account type that carries none" do
    depository = @family.accounts.visible.find_by(accountable_type: "Depository")

    payload = @fn.call[:accounts].find { |a| a[:id] == depository.id }

    assert_not payload.key?(:terms)
  end

  test "omits a term the user never entered" do
    accounts(:loan).loan.update!(interest_rate: nil, rate_type: nil, term_months: nil)

    terms = @fn.call[:accounts].find { |a| a[:id] == accounts(:loan).id }[:terms]

    assert_not terms.key?(:interest_rate)
    assert_not terms.key?(:term_months)
    assert_not terms.key?(:monthly_payment)
  end
end
