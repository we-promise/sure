require "test_helper"

class CreditCardTest < ActiveSupport::TestCase
  test "debt from available credit is the limit minus the reported amount" do
    assert_equal BigDecimal("16.17"),
      CreditCard.debt_from_available_credit(credit_limit: BigDecimal("5000"), available_credit: BigDecimal("4983.83"), clamp_overpayment: false)
  end

  test "an overpayment stays a credit balance unless clamped" do
    assert_equal BigDecimal("-20"),
      CreditCard.debt_from_available_credit(credit_limit: BigDecimal("5000"), available_credit: BigDecimal("5020"), clamp_overpayment: false)
    assert_equal 0,
      CreditCard.debt_from_available_credit(credit_limit: BigDecimal("5000"), available_credit: BigDecimal("5020"), clamp_overpayment: true)
  end

  test "the debt is unknown without a positive limit" do
    assert_nil CreditCard.debt_from_available_credit(credit_limit: nil, available_credit: BigDecimal("10"), clamp_overpayment: true)
    assert_nil CreditCard.debt_from_available_credit(credit_limit: BigDecimal("0"), available_credit: BigDecimal("10"), clamp_overpayment: true)
  end

  test "utilization is the share of the credit limit the balance uses, to one decimal" do
    account = accounts(:credit_card)
    account.update!(balance: 533.10)
    account.credit_card.update!(credit_limit: 6000)

    # 8.885%: rounding gives 8.9, truncation would give 8.8.
    assert_equal BigDecimal("8.9"), account.credit_card.utilization_percent
    assert_equal Money.new(6000, "USD"), account.credit_card.credit_limit_money
  end

  test "utilization is exact at the limit's boundaries" do
    account = accounts(:credit_card)
    account.credit_card.update!(credit_limit: 6000)

    account.update!(balance: 4800)
    assert_equal BigDecimal("80"), account.reload.credit_card.utilization_percent

    account.update!(balance: 6600)
    assert_equal BigDecimal("110"), account.reload.credit_card.utilization_percent
  end

  test "an overpaid card uses none of its limit" do
    account = accounts(:credit_card)
    account.update!(balance: -100)
    account.credit_card.update!(credit_limit: 6000)

    assert_equal BigDecimal("0"), account.credit_card.utilization_percent
  end

  test "without a positive credit limit there is no utilization" do
    card = accounts(:credit_card).credit_card
    assert card.available_credit.positive?, "the fixture's available credit must not stand in for the limit"

    card.update!(credit_limit: nil)
    assert_nil card.utilization_percent
    assert_nil card.credit_limit_money

    card.update!(credit_limit: 0)
    assert_nil card.utilization_percent

    card.credit_limit = -50
    assert_nil card.utilization_percent
  end

  test "a credit limit cannot be negative" do
    card = accounts(:credit_card).credit_card

    card.credit_limit = -0.01
    assert_not card.valid?
    assert card.errors[:credit_limit].present?

    card.credit_limit = 0
    assert card.valid?

    card.credit_limit = nil
    assert card.valid?
  end

  test "a credit limit must fit its column" do
    card = accounts(:credit_card).credit_card

    card.credit_limit = BigDecimal("99999999.99")
    assert card.valid?

    card.credit_limit = 100_000_000
    assert_not card.valid?
    assert card.errors[:credit_limit].present?
  end

  test "available credit, APR and annual fee must fit their columns" do
    card = accounts(:credit_card).credit_card

    %i[available_credit apr annual_fee].each do |attribute|
      card[attribute] = BigDecimal("99999999.99")
      assert card.valid?, "#{attribute} just below the ceiling"

      card[attribute] = 100_000_000
      assert_not card.valid?, "#{attribute} at the ceiling"
      assert card.errors[attribute].present?, attribute

      card[attribute] = BigDecimal("-99999999.99")
      assert card.valid?, "#{attribute} just above the floor"

      card[attribute] = -100_000_000
      assert_not card.valid?, "#{attribute} at the floor"
      assert card.errors[attribute].present?, attribute

      card[attribute] = nil
    end
  end

  test "statement cycle days are bounded to a real day of the month" do
    card = CreditCard.new

    card.statement_close_day = 0
    assert_not card.valid?
    assert card.errors[:statement_close_day].present?

    card.statement_close_day = 32
    assert_not card.valid?
    assert card.errors[:statement_close_day].present?

    card.statement_close_day = 31
    card.due_day = 31
    assert card.valid?
  end

  test "a card with no account has no statement cycle" do
    assert_not CreditCard.new(statement_close_day: 25, due_day: 5).statement_cycle_configured?
  end

  test "a close day alone is not a cycle without an account" do
    card = CreditCard.new(statement_close_day: 25)
    card.account = accounts(:credit_card)

    assert card.statement_cycle_configured?
  end

  test "a card with no close day has no cycle dates" do
    card = CreditCard.new(due_day: 5)
    card.account = accounts(:credit_card)

    assert_not card.statement_cycle_configured?
    assert_nil card.last_statement_close_date
    assert_nil card.previous_statement_close_date
    assert_nil card.next_statement_close_date
    assert_nil card.next_payment_due_date
    assert_nil card.days_until_due
    assert_nil card.last_statement_balance_money
    assert_nil card.accrued_since_last_close_money
  end

  test "a close day without a due day still closes but never falls due" do
    card = CreditCard.new(statement_close_day: 25)
    card.account = accounts(:credit_card)

    assert_equal Date.new(2026, 10, 25), card.next_statement_close_date(as_of: Date.new(2026, 10, 16))
    assert_nil card.next_payment_due_date(as_of: Date.new(2026, 10, 16))
    assert_nil card.days_until_due(as_of: Date.new(2026, 10, 16))
  end

  test "the last close is the close already past, and today counts as closed" do
    card = statement_card(close_day: 25, due_day: 5)

    assert_equal Date.new(2026, 9, 25), card.last_statement_close_date(as_of: Date.new(2026, 10, 16))
    assert_equal Date.new(2026, 10, 25), card.last_statement_close_date(as_of: Date.new(2026, 10, 25))
    assert_equal Date.new(2026, 9, 25), card.last_statement_close_date(as_of: Date.new(2026, 10, 24))
  end

  test "the previous close is one cycle back and the next one is one cycle on" do
    card = statement_card(close_day: 25, due_day: 5)

    assert_equal Date.new(2026, 8, 25), card.previous_statement_close_date(as_of: Date.new(2026, 10, 16))
    assert_equal Date.new(2026, 10, 25), card.next_statement_close_date(as_of: Date.new(2026, 10, 16))
    assert_equal Date.new(2026, 11, 25), card.next_statement_close_date(as_of: Date.new(2026, 10, 25))
  end

  test "a close day past the month end clamps to the last day of that month" do
    card = statement_card(close_day: 31, due_day: 20)

    assert_equal Date.new(2026, 10, 31), card.last_statement_close_date(as_of: Date.new(2026, 11, 3))
    assert_equal Date.new(2026, 11, 30), card.next_statement_close_date(as_of: Date.new(2026, 11, 3))
    assert_equal Date.new(2028, 2, 29), card.last_statement_close_date(as_of: Date.new(2028, 3, 1))
    assert_equal Date.new(2027, 2, 28), card.last_statement_close_date(as_of: Date.new(2027, 3, 1))
  end

  test "a due day after the close day falls in the following month" do
    card = statement_card(close_day: 25, due_day: 5)

    assert_equal Date.new(2026, 11, 5), card.next_payment_due_date(as_of: Date.new(2026, 10, 16))
    assert_equal 20, card.days_until_due(as_of: Date.new(2026, 10, 16))
  end

  # The close and the due day both landing in the same calendar month is the
  # case a "next close" anchor gets wrong: the statement that closed on the
  # 16th of this month is due on the 26th of this month.
  test "a card closing early in the month is due later in the same month" do
    card = statement_card(close_day: 10, due_day: 26)

    assert_equal Date.new(2026, 10, 10), card.last_statement_close_date(as_of: Date.new(2026, 10, 16))
    assert_equal Date.new(2026, 10, 26), card.next_payment_due_date(as_of: Date.new(2026, 10, 16))
    assert_equal 10, card.days_until_due(as_of: Date.new(2026, 10, 16))
  end

  test "a card is still due today on the due date itself" do
    card = statement_card(close_day: 10, due_day: 26)

    assert_equal Date.new(2026, 10, 26), card.next_payment_due_date(as_of: Date.new(2026, 10, 26))
    assert_equal 0, card.days_until_due(as_of: Date.new(2026, 10, 26))
  end

  test "a passed due date gives way to the following statement" do
    card = statement_card(close_day: 10, due_day: 26)

    assert_equal Date.new(2026, 11, 26), card.next_payment_due_date(as_of: Date.new(2026, 10, 27))
    assert_equal 30, card.days_until_due(as_of: Date.new(2026, 10, 27))
  end

  test "the amount the next payment is made on is the statement already closed" do
    card = statement_card(close_day: 10, due_day: 26)
    account = card.account
    as_of = Date.new(2026, 10, 16)

    charge(account, Date.new(2026, 9, 20), 300)
    charge(account, Date.new(2026, 10, 12), 40)
    charge(account, Date.new(2026, 10, 14), 60)

    # The 300 statement is due on the 26th of this month, which is the payment
    # the cardholder is being asked about. The 40 and 60 land on the statement
    # that closes on the 10th of November and are still building.
    assert_equal 300, card.last_statement_balance_money(as_of: as_of).amount
    assert_equal 100, card.accrued_since_last_close_money(as_of: as_of).amount
  end

  test "a due day later in the same month is due this month" do
    card = statement_card(close_day: 5, due_day: 25)

    assert_equal Date.new(2026, 10, 25), card.next_payment_due_date(as_of: Date.new(2026, 10, 16))
    assert_equal 9, card.days_until_due(as_of: Date.new(2026, 10, 16))
  end

  test "a due day landing on the close day is left alone" do
    card = statement_card(close_day: 15, due_day: 15)

    # Same day is a real arrangement, so the payment is not pushed a month out
    # for being equal to the close; it simply falls due the day it closes.
    assert_equal Date.new(2026, 10, 15), card.payment_due_date_for(Date.new(2026, 10, 15))
    # Read the day after, that one has passed and the next statement is due.
    assert_equal Date.new(2026, 11, 15), card.next_payment_due_date(as_of: Date.new(2026, 10, 16))
  end

  test "a due day earlier than the close day wraps even when clamping collapses both onto one day" do
    card = statement_card(close_day: 31, due_day: 28)

    # February collapses the 31st and the 28th onto the same day. The cardholder
    # configured the due day BEFORE the close day, so the statement that closed
    # on 28 February is due on 28 March -- not due the day it closes, and not
    # skipped over for 28 April once March arrives.
    travel_to Date.new(2026, 3, 1) do
      assert_equal Date.new(2026, 2, 28), card.last_statement_close_date
      assert_equal Date.new(2026, 3, 28), card.payment_due_date_for(Date.new(2026, 2, 28))
      assert_equal Date.new(2026, 3, 28), card.next_payment_due_date
    end
  end

  test "an unpaid passed due date stays overdue rather than giving way" do
    card = statement_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), 300)

    # The statement that closed on 10 October came to $300 and nothing has paid
    # it: the 26th passing does not make the debt go away.
    travel_to Date.new(2026, 10, 27) do
      assert_equal Date.new(2026, 10, 26), card.next_payment_due_date
      assert_equal(-1, card.days_until_due)
    end
  end

  test "a settled statement gives way to the following one once its due date passes" do
    card = statement_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), 300)
    # Paid after the statement closed but before it fell due.
    charge(card.account, Date.new(2026, 10, 20), -300)

    travel_to Date.new(2026, 10, 27) do
      assert_equal Date.new(2026, 11, 26), card.next_payment_due_date
      assert_equal 30, card.days_until_due
    end
  end

  test "a partly paid statement keeps its due date until it is paid in full" do
    card = statement_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), 300)
    charge(card.account, Date.new(2026, 10, 20), -100)

    travel_to Date.new(2026, 10, 27) do
      assert_equal Date.new(2026, 10, 26), card.next_payment_due_date
      assert_equal(-1, card.days_until_due)
    end
  end

  test "the last statement balance is everything owed through the close" do
    card = statement_card(close_day: 25, due_day: 5)
    account = card.account
    as_of = Date.new(2026, 10, 16)

    # The statement that closed on 25 September bills the debt carried in plus
    # this cycle's activity: $1,999 from before the window, $100 charged in it,
    # less the $40 paid in it -- not merely the $60 the window sums to.
    charge_in_window = charge(account, Date.new(2026, 9, 10), 100)
    charge_before_window = charge(account, Date.new(2026, 8, 20), 999)
    charge_on_previous_close = charge(account, Date.new(2026, 8, 25), 1_000)
    payment_in_window = charge(account, Date.new(2026, 9, 20), -40)

    # Charges after the close belong to the statement still building, not this one.
    charge_after_close = charge(account, Date.new(2026, 9, 26), 500)

    assert_equal 2_059, card.last_statement_balance_money(as_of: as_of).amount
    assert_equal "USD", card.last_statement_balance_money(as_of: as_of).currency.iso_code

    assert charge_in_window.persisted?
    assert charge_before_window.persisted?
    assert charge_on_previous_close.persisted?
    assert payment_in_window.persisted?
    assert charge_after_close.persisted?
  end

  test "the balance since the last close counts only what has been charged since" do
    card = statement_card(close_day: 25, due_day: 5)
    account = card.account
    as_of = Date.new(2026, 10, 16)

    charge(account, Date.new(2026, 9, 10), 100)
    charge(account, Date.new(2026, 9, 26), 500)
    charge(account, Date.new(2026, 10, 3), 20)

    assert_equal 520, card.accrued_since_last_close_money(as_of: as_of).amount
    assert_equal 100, card.last_statement_balance_money(as_of: as_of).amount
  end

  test "a charge on the close day lands on the statement that closes that day" do
    card = statement_card(close_day: 25, due_day: 5)
    account = card.account
    as_of = Date.new(2026, 10, 16)

    charge(account, Date.new(2026, 9, 25), 70)

    assert_equal 70, card.last_statement_balance_money(as_of: as_of).amount
    assert_equal 0, card.accrued_since_last_close_money(as_of: as_of).amount
  end

  test "a card with no entries in the window has a zero statement, not an unknown one" do
    card = statement_card(close_day: 25, due_day: 5)

    assert_equal 0, card.last_statement_balance_money(as_of: Date.new(2026, 10, 16)).amount
    assert_equal 0, card.accrued_since_last_close_money(as_of: Date.new(2026, 10, 16)).amount
  end

  test "pending entries and split parents stay out of the statement, as they do of the balance" do
    card = statement_card(close_day: 25, due_day: 5)
    account = card.account
    as_of = Date.new(2026, 10, 16)

    charge(account, Date.new(2026, 9, 10), 100)

    pending = charge(account, Date.new(2026, 9, 11), 500)
    Transaction.find(pending.entryable_id).update!(extra: { "plaid" => { "pending" => true } })

    # A split parent is replaced by its children, so the 300 stays in the
    # statement once and the parent row itself never counts.
    parent = charge(account, Date.new(2026, 9, 12), 300)
    [ 200, 100 ].each do |portion|
      account.entries.create!(
        name: "Split portion",
        date: Date.new(2026, 9, 12),
        amount: portion,
        currency: "USD",
        parent_entry: parent,
        entryable: Transaction.new
      )
    end

    materialize_balances(account)
    assert_equal 400, card.last_statement_balance_money(as_of: as_of).amount
  end

  test "a balance update after an unknown closed balance does not invent an adjustment from mixed currencies" do
    card = statement_card(close_day: 25, due_day: 5)
    account = card.account
    as_of = Date.new(2026, 10, 16)

    account.entries.create!(
      name: "Foreign charge before close", date: Date.new(2026, 9, 11), amount: 100,
      currency: "EUR", entryable: Transaction.new
    )
    charge(account, Date.new(2026, 10, 1), 50)
    balance_update(account, Date.new(2026, 10, 10), 200)

    summary = card.statement_summary(as_of: as_of, viewer: users(:family_admin))

    assert_nil summary.balance
    assert_equal 50, summary.charges.amount
    assert_equal 0, summary.adjustments.amount
    assert_equal 50, summary.accrued.amount
  end

  test "a card with entries in another currency reports no statement rather than a wrong one" do
    card = statement_card(close_day: 25, due_day: 5)
    account = card.account

    charge(account, Date.new(2026, 9, 10), 100)
    foreign = account.entries.create!(
      name: "Foreign charge",
      date: Date.new(2026, 9, 11),
      amount: 500,
      currency: "EUR",
      entryable: Transaction.new
    )

    assert_nil card.last_statement_balance_money(as_of: Date.new(2026, 10, 16))
    assert_equal 0, card.accrued_since_last_close_money(as_of: Date.new(2026, 10, 16)).amount

    foreign.destroy!
    materialize_balances(account)
    assert_equal 100, card.last_statement_balance_money(as_of: Date.new(2026, 10, 16)).amount
  end

  test "an entry with no currency reports no statement rather than a partial one" do
    card = statement_card(close_day: 25, due_day: 5)
    account = card.account

    charge(account, Date.new(2026, 9, 10), 100)
    before_close = charge(account, Date.new(2026, 9, 11), 500)
    after_close = charge(account, Date.new(2026, 9, 26), 250)
    before_close.update_column(:currency, nil)
    after_close.update_column(:currency, nil)

    # An entry with no currency is one we cannot add up. where.not(currency:)
    # would not match it, so without the refusal it would drop out of the sum
    # and the Overview would quote a partial total as the whole statement.
    assert_nil card.last_statement_balance_money(as_of: Date.new(2026, 10, 16))
    assert_nil card.accrued_since_last_close_money(as_of: Date.new(2026, 10, 16))
  end

  test "the minimum payment shortfall reads against the last statement" do
    travel_to Date.new(2026, 10, 16) do
      card = statement_card(close_day: 25, due_day: 5, minimum_payment: 100)

      charge(card.account, Date.new(2026, 9, 10), 250)
      assert card.minimum_payment_shortfall?

      card.update!(minimum_payment: 500)
      assert_not card.minimum_payment_shortfall?
    end
  end

  test "a card with no minimum payment recorded is not in shortfall" do
    card = statement_card(close_day: 25, due_day: 5, minimum_payment: nil)

    charge(card.account, Date.new(2026, 9, 10), 250)

    assert_not card.minimum_payment_shortfall?
  end

  test "a balance update before the close replaces the running total instead of adding to it" do
    card = statement_card(close_day: 16, due_day: 6)
    account = card.account
    as_of = Date.new(2026, 10, 16)

    balance_update(account, Date.new(2025, 1, 1), 200)
    charge(account, Date.new(2026, 9, 1), 600)
    balance_update(account, Date.new(2026, 10, 1), 800)

    # The 800 already includes the 600 charged, so counting both would show
    # 1,400 against a debt of 800.
    assert_equal 800, card.last_statement_balance_money(as_of: as_of).amount
    assert_equal 0, card.accrued_since_last_close_money(as_of: as_of).amount
  end

  test "a balance update inside the open cycle is its own adjustment, not a second copy of the charges" do
    card = statement_card(close_day: 16, due_day: 6)
    account = card.account
    as_of = Date.new(2026, 10, 30)

    charge(account, Date.new(2026, 10, 1), 800)
    charge(account, Date.new(2026, 10, 20), 100)
    balance_update(account, Date.new(2026, 10, 25), 1_000)

    summary = card.statement_summary(as_of: as_of, viewer: users(:family_admin))

    assert_equal 800, summary.balance.amount
    assert_equal 800, summary.remaining.amount
    assert_equal 100, summary.charges.amount
    assert_equal 0, summary.credits.amount
    assert_equal 100, summary.adjustments.amount
    assert_equal 200, summary.accrued.amount
    assert_equal 1_000, summary.remaining.amount + summary.accrued.amount
  end

  test "a balance update and a payment inside the open cycle still add up to the debt" do
    card = statement_card(close_day: 16, due_day: 6)
    account = card.account
    as_of = Date.new(2026, 10, 30)

    charge(account, Date.new(2026, 10, 1), 800)
    charge(account, Date.new(2026, 10, 20), 300)
    balance_update(account, Date.new(2026, 10, 25), 1_000)
    charge(account, Date.new(2026, 10, 28), -200)

    summary = card.statement_summary(as_of: as_of, viewer: users(:family_admin))

    # The update drops the open cycle by 100 against what was charged. The
    # payment settles the closed bill first, so none of it reduces the open cycle.
    assert_equal 800, summary.balance.amount
    assert_equal 600, summary.remaining.amount
    assert_equal 300, summary.charges.amount
    assert_equal(-200, summary.credits.amount)
    assert_equal(-100, summary.adjustments.amount)
    assert_equal 200, summary.accrued.amount
    assert_equal 800, summary.remaining.amount + summary.accrued.amount
  end

  test "an opening anchor and reconciliations before the close do not inflate the closed statement" do
    card = statement_card(close_day: 16, due_day: 6)
    account = card.account
    as_of = Date.new(2026, 10, 16)

    balance_update(account, Date.new(2024, 4, 16), 100)
    charge(account, Date.new(2026, 9, 1), 2_789.51)
    balance_update(account, Date.new(2026, 10, 12), 2_892.54)

    assert_equal BigDecimal("2892.54"), card.last_statement_balance_money(as_of: as_of).amount
    assert_equal 0, card.accrued_since_last_close_money(as_of: as_of).amount
  end

  test "the statement summary reports the remaining amount and partial status" do
    card = statement_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), 300)
    charge(card.account, Date.new(2026, 10, 12), -100)

    summary = card.statement_summary(as_of: Date.new(2026, 10, 16), viewer: users(:family_admin))

    assert_equal 300, summary.balance.amount
    assert_equal 200, summary.remaining.amount
    assert_equal 0, summary.charges.amount
    assert_equal(-100, summary.credits.amount)
    # The payment settles part of the closed bill, not the open cycle.
    assert_equal 0, summary.accrued.amount
    assert_equal Date.new(2026, 10, 26), summary.due_date
    assert_equal Date.new(2026, 10, 26), summary.last_due_date
    assert_equal :partial, summary.status
  end

  test "post-close payments settle the closed bill first and only the surplus reduces new charges" do
    card = statement_card(close_day: 16, due_day: 6)
    charge(card.account, Date.new(2026, 10, 1), 800)
    charge(card.account, Date.new(2026, 10, 20), 300)
    charge(card.account, Date.new(2026, 10, 25), -1000)

    summary = card.statement_summary(as_of: Date.new(2026, 10, 30), viewer: users(:family_admin))

    assert_equal 800, summary.balance.amount
    assert_equal 0, summary.remaining.amount
    assert_equal :paid, summary.status
    assert_equal 100, summary.accrued.amount
    assert_equal 100, card.accrued_since_last_close_money(as_of: Date.new(2026, 10, 30)).amount
  end

  test "the payments applied line is only the surplus that reduced the open cycle" do
    card = statement_card(close_day: 16, due_day: 6)
    charge(card.account, Date.new(2026, 10, 1), 800)
    charge(card.account, Date.new(2026, 10, 20), 300)
    charge(card.account, Date.new(2026, 10, 25), -1000)

    summary = card.statement_summary(as_of: Date.new(2026, 10, 30), viewer: users(:family_admin))

    assert_equal 200, summary.payments_applied.amount
    assert_equal 100, summary.accrued.amount
  end

  test "the statement summary marks a settled statement as paid and moves to the next due date" do
    card = statement_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), 300)
    charge(card.account, Date.new(2026, 10, 20), -300)

    summary = card.statement_summary(as_of: Date.new(2026, 10, 27), viewer: users(:family_admin))

    assert_equal 0, summary.remaining.amount
    assert_equal :paid, summary.status
    assert_equal Date.new(2026, 11, 26), summary.due_date
    assert_equal Date.new(2026, 10, 26), summary.last_due_date
  end

  test "the statement summary keeps an unpaid passed bill overdue" do
    card = statement_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), 300)

    summary = card.statement_summary(as_of: Date.new(2026, 10, 27), viewer: users(:family_admin))

    assert_equal 300, summary.remaining.amount
    assert_equal :overdue, summary.status
    assert_equal Date.new(2026, 10, 26), summary.due_date
  end

  test "a closed statement that is a credit stays a credit rather than being shown as zero" do
    card = statement_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), -100)

    summary = card.statement_summary(as_of: Date.new(2026, 10, 16), viewer: users(:family_admin))

    assert_equal(-100, summary.balance.amount)
    assert_equal(-100, summary.remaining.amount)
    assert_equal 0, summary.accrued.amount
    assert_equal :no_balance, summary.status
  end

  test "the statement summary reports no balance when the statement is zero" do
    card = statement_card(close_day: 10, due_day: 26)

    summary = card.statement_summary(as_of: Date.new(2026, 10, 16), viewer: users(:family_admin))

    assert_equal 0, summary.balance.amount
    assert_equal 0, summary.remaining.amount
    assert_equal :no_balance, summary.status
  end

  test "the statement summary surfaces an overdue open payment instead of the stale hint" do
    travel_to Date.new(2026, 10, 16) do
      card = accounts(:credit_card).credit_card
      card.update!(statement_close_day: 10, due_day: 26)
      series = scheduled_payment_series(card, source: accounts(:depository), stale: 45.days.ago.to_date)

      assert_operator series.next_expected_date, :<, Date.current

      summary = card.statement_summary(as_of: Date.current, viewer: users(:family_admin))
      open_due = series.recurring_occurrences.open_status.minimum(:due_on)

      assert_equal series.id, summary.scheduled_payment.payment.id
      assert_equal open_due, summary.scheduled_payment.due_date
      assert_operator summary.scheduled_payment.due_date, :>, series.next_expected_date
      assert_operator summary.scheduled_payment.due_date, :<, Date.current
    end
  end

  test "the statement summary hides a scheduled payment the viewer cannot reach" do
    card = accounts(:credit_card).credit_card
    card.update!(statement_close_day: 10, due_day: 26)
    scheduled_payment_series(card, source: accounts(:investment), stale: 45.days.ago.to_date)

    member_summary = card.statement_summary(as_of: Date.current, viewer: users(:family_member))
    admin_summary = card.statement_summary(as_of: Date.current, viewer: users(:family_admin))

    assert_nil member_summary.scheduled_payment
    assert admin_summary.scheduled_payment.present?
  end

  test "the statement summary shows the interest the open cycle has accrued so far" do
    card = statement_card(close_day: 10, due_day: 26)
    card.update!(apr: 12)
    charge(card.account, Date.new(2026, 9, 20), 1200)

    summary = card.statement_summary(as_of: Date.new(2026, 10, 16), viewer: users(:family_admin))

    # 1,200 unpaid over 11-16 Oct: 1,200 x 6 x 0.12 / 365 = 2.367
    assert_equal BigDecimal("2.37"), summary.estimated_interest.amount
    assert_equal BigDecimal(12) / 365, summary.daily_rate
  end

  test "the statement summary rounds interest to the account currency precision" do
    card = statement_card(close_day: 10, due_day: 26, currency: "KWD")
    card.update!(apr: 12)
    charge(card.account, Date.new(2026, 9, 20), 0.40)

    summary = card.statement_summary(as_of: Date.new(2026, 10, 16), viewer: users(:family_admin))

    # 0.40 x 6 x 0.12 / 365 = 0.00079, which rounds to 0.001 at three places
    assert_equal BigDecimal("0.001"), summary.estimated_interest.amount
    assert_equal "KWD", summary.estimated_interest.currency.iso_code
  end

  test "the statement summary reports no interest on a zero remaining balance" do
    card = statement_card(close_day: 10, due_day: 26)
    card.update!(apr: 12)

    summary = card.statement_summary(as_of: Date.new(2026, 10, 16), viewer: users(:family_admin))

    assert_equal 0, summary.estimated_interest.amount
  end

  test "the daily rate divides the APR by the card's interest basis days" do
    card = statement_card(close_day: 10, due_day: 26)

    # A fractional APR, so rounding it to a whole percent (19 / 365 = 0.05205%) fails.
    assert_equal "actual_365", card.day_count_convention
    assert_equal "0.05203%", ActiveSupport::NumberHelper.number_to_percentage(card.daily_rate, precision: 5)

    card.update!(day_count_convention: "actual_360")
    assert_equal "0.05275%", ActiveSupport::NumberHelper.number_to_percentage(card.daily_rate, precision: 5)
  end

  test "cycle interest charges the daily rate the Overview shows" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 8, 20), 1000)
    card.update!(apr: BigDecimal("36.5"))
    assert_equal BigDecimal("0.1"), card.daily_rate

    # 1,000 over 11 Sep-10 Oct: 1,000 x 30 x 0.1% = 30.00; the 18% APR / 365 would give 14.79
    interest = card.cycle_interest_money(last_close: Date.new(2026, 9, 10), as_of: Date.new(2026, 10, 10))

    assert_equal BigDecimal("30"), interest.amount
  end

  test "cycle interest rounds once when the daily rate repeats" do
    card = interest_card(close_day: 10, due_day: 26)
    card.update!(apr: BigDecimal("19.02"), day_count_convention: "actual_360")
    charge(card.account, Date.new(2026, 8, 20), 100)

    # 100 x 30 days x 19.02% / 360 = 1.585 exactly, so 1.59. Truncating the
    # daily rate (0.05283...%) first leaves 1.58499..., which rounds to 1.58.
    interest = card.cycle_interest_money(last_close: Date.new(2026, 9, 10), as_of: Date.new(2026, 10, 10))

    assert_equal BigDecimal("1.59"), interest.amount
  end

  test "the statement summary has no interest estimate without an APR" do
    card = statement_card(close_day: 10, due_day: 26)
    card.update!(apr: nil)
    charge(card.account, Date.new(2026, 9, 20), 1200)

    summary = card.statement_summary(as_of: Date.new(2026, 10, 16), viewer: users(:family_admin))

    assert_nil summary.estimated_interest
    assert_nil summary.daily_rate
  end

  test "cycle interest charges each day's balance, a payment from the day after it posts" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 8, 20), 1000)
    charge(card.account, Date.new(2026, 9, 20), -500)

    # 1,000 over 11-20 Sep (the payment day included), 500 over 21 Sep-10 Oct:
    # (1,000 x 10 + 500 x 20) x 0.18 / 365 = 9.863
    interest = card.cycle_interest_money(last_close: Date.new(2026, 9, 10), as_of: Date.new(2026, 10, 10))

    assert_equal BigDecimal("9.86"), interest.amount
    assert_equal "USD", interest.currency.iso_code
  end

  test "cycle interest follows the number of days in each cycle" do
    card = interest_card(close_day: 31, due_day: 25)
    charge(card.account, Date.new(2025, 12, 15), 1000)

    assert_equal BigDecimal("13.81"), card.cycle_interest_money(last_close: Date.new(2026, 1, 31), as_of: Date.new(2026, 2, 28)).amount
    assert_equal BigDecimal("14.79"), card.cycle_interest_money(last_close: Date.new(2026, 8, 31), as_of: Date.new(2026, 9, 30)).amount
    assert_equal BigDecimal("15.29"), card.cycle_interest_money(last_close: Date.new(2026, 9, 30), as_of: Date.new(2026, 10, 31)).amount
  end

  test "cycle interest stops at the cycle's close" do
    card = interest_card(close_day: 31, due_day: 25)
    charge(card.account, Date.new(2025, 12, 15), 1000)

    assert_equal BigDecimal("14.79"), card.cycle_interest_money(last_close: Date.new(2026, 8, 31), as_of: Date.new(2026, 10, 20)).amount
  end

  test "a purchase accrues from the day it posts" do
    card = interest_card(close_day: 31, due_day: 25)
    charge(card.account, Date.new(2026, 8, 15), 500)
    charge(card.account, Date.new(2026, 9, 15), 1000)

    # 500 x 30 + 1,000 x 16 (15-30 Sep) = 31,000 balance-days; 15 days would give 14.79
    assert_equal BigDecimal("15.29"), card.cycle_interest_money(last_close: Date.new(2026, 8, 31), as_of: Date.new(2026, 9, 30)).amount
  end

  test "a day in credit charges nothing instead of offsetting other days" do
    card = interest_card(close_day: 31, due_day: 25)
    charge(card.account, Date.new(2026, 8, 15), 1000)
    charge(card.account, Date.new(2026, 9, 28), -1500)

    # 1,000 x 28 days, then two days 500 in credit that count as zero:
    # 28,000 x 0.18 / 365 = 13.81; netting the credit would give 13.32.
    # The balance records end with the last entry, so these two days carry it.
    assert_equal BigDecimal("13.81"), card.cycle_interest_money(last_close: Date.new(2026, 8, 31), as_of: Date.new(2026, 9, 30)).amount

    # A later charge gives those days records of their own, still in credit
    charge(card.account, Date.new(2026, 9, 30), 100)
    assert_equal BigDecimal("13.81"), card.cycle_interest_money(last_close: Date.new(2026, 8, 31), as_of: Date.new(2026, 9, 30)).amount
  end

  test "new purchases accrue nothing when the last statement was paid in full on its due date" do
    card = interest_card(close_day: 31, due_day: 25)
    charge(card.account, Date.new(2026, 8, 15), 1000)
    charge(card.account, Date.new(2026, 9, 5), 200)
    charge(card.account, Date.new(2026, 9, 25), -1000)

    assert_equal 0, card.cycle_interest_money(last_close: Date.new(2026, 8, 31), as_of: Date.new(2026, 9, 30)).amount
  end

  test "a statement paid in full a day late leaves the whole cycle accruing" do
    card = interest_card(close_day: 31, due_day: 25)
    charge(card.account, Date.new(2026, 8, 15), 1000)
    charge(card.account, Date.new(2026, 9, 5), 200)
    charge(card.account, Date.new(2026, 9, 26), -1000)

    # 1,000 x 4 + 1,200 x 22 (5-26 Sep) + 200 x 4 = 31,200 balance-days
    assert_equal BigDecimal("15.39"), card.cycle_interest_money(last_close: Date.new(2026, 8, 31), as_of: Date.new(2026, 9, 30)).amount
  end

  test "a due day on the close day leaves the cycle accruing, as the statement falls due the day it closes" do
    card = interest_card(close_day: 28, due_day: 28)
    charge(card.account, Date.new(2026, 9, 15), 500)
    charge(card.account, Date.new(2026, 10, 1), -500)

    # Due 28 September, so the 1 October payment is late: 500 x 3 (29 Sep-1 Oct) x 0.18 / 365
    summary = card.statement_summary(as_of: Date.new(2026, 10, 27), viewer: users(:family_admin))
    assert_equal Date.new(2026, 9, 28), summary.last_due_date
    assert_equal BigDecimal("0.74"), summary.estimated_interest.amount
    assert_not summary.residual_interest
  end

  test "a cycle after a carried statement still accrues when the next statement is paid in full" do
    card = interest_card(close_day: 31, due_day: 25)
    charge(card.account, Date.new(2026, 8, 15), 1000)
    charge(card.account, Date.new(2026, 9, 20), -400)
    charge(card.account, Date.new(2026, 10, 20), -600)

    # August's $1,000 was not paid by 25 September, so the October cycle has no
    # grace even though September's $600 was paid in full on 20 October:
    # 600 x 20 (1-20 Oct) x 0.18 / 365 = 5.92
    assert_equal BigDecimal("5.92"), card.cycle_interest_money(last_close: Date.new(2026, 9, 30), as_of: Date.new(2026, 10, 31)).amount
  end

  test "a cycle accrues nothing when the last two statements were paid in full" do
    card = interest_card(close_day: 31, due_day: 25)
    charge(card.account, Date.new(2026, 8, 15), 1000)
    charge(card.account, Date.new(2026, 9, 20), -1000)
    charge(card.account, Date.new(2026, 9, 22), 600)
    charge(card.account, Date.new(2026, 10, 20), -600)

    assert_equal 0, card.cycle_interest_money(last_close: Date.new(2026, 9, 30), as_of: Date.new(2026, 10, 31)).amount
  end

  test "a cycle accrues nothing when the earlier statement cannot be read" do
    card = interest_card(close_day: 31, due_day: 25)
    charge(card.account, Date.new(2026, 7, 15), 1000)
    charge(card.account, Date.new(2026, 8, 20), -1000)
    charge(card.account, Date.new(2026, 8, 22), 600)
    charge(card.account, Date.new(2026, 9, 20), -600)
    card.account.balances.where(date: ..Date.new(2026, 7, 31)).delete_all

    # No balance record covers July's close, so that statement is unreadable;
    # August was paid in full by its due date, so the cycle keeps its grace.
    assert_equal 0, card.cycle_interest_money(last_close: Date.new(2026, 8, 31), as_of: Date.new(2026, 9, 30)).amount
  end

  test "the statement summary flags interest that accrues only for an earlier carried statement" do
    card = interest_card(close_day: 31, due_day: 25)
    charge(card.account, Date.new(2026, 8, 15), 1000)
    charge(card.account, Date.new(2026, 9, 20), -400)
    charge(card.account, Date.new(2026, 10, 20), -600)

    summary = card.statement_summary(as_of: Date.new(2026, 10, 30), viewer: users(:family_admin))
    assert_equal BigDecimal("5.92"), summary.estimated_interest.amount
    assert summary.residual_interest

    # Read before September's statement is paid, August's carried balance
    # still charges the cycle however September is paid
    summary = card.statement_summary(as_of: Date.new(2026, 10, 10), viewer: users(:family_admin))
    assert summary.estimated_interest.positive?
    assert summary.residual_interest
  end

  test "the statement summary does not flag a cycle in grace" do
    card = interest_card(close_day: 31, due_day: 25)
    charge(card.account, Date.new(2026, 8, 15), 1000)
    charge(card.account, Date.new(2026, 9, 20), -1000)
    charge(card.account, Date.new(2026, 9, 22), 600)
    charge(card.account, Date.new(2026, 10, 20), -600)

    summary = card.statement_summary(as_of: Date.new(2026, 10, 30), viewer: users(:family_admin))
    assert_equal 0, summary.estimated_interest.amount
    assert_not summary.residual_interest

    # Before September is paid the cycle accrues, but paying it in full removes that
    summary = card.statement_summary(as_of: Date.new(2026, 10, 10), viewer: users(:family_admin))
    assert summary.estimated_interest.positive?
    assert_not summary.residual_interest
  end

  test "new purchases accrue nothing after a statement with no balance" do
    card = interest_card(close_day: 31, due_day: 25)
    charge(card.account, Date.new(2026, 9, 15), 1000)

    assert_equal 0, card.cycle_interest_money(last_close: Date.new(2026, 8, 31), as_of: Date.new(2026, 9, 30)).amount
  end

  test "without a due day, a payment after the cycle closed does not restore its grace" do
    card = interest_card(close_day: 31, due_day: 25)
    card.update!(due_day: nil)
    charge(card.account, Date.new(2026, 8, 15), 1000)
    charge(card.account, Date.new(2026, 10, 15), -1000)

    # Unpaid through the September cycle: 1,000 x 30 x 0.18 / 365
    assert_equal BigDecimal("14.79"), card.cycle_interest_money(last_close: Date.new(2026, 8, 31), as_of: Date.new(2026, 10, 20)).amount
  end

  test "without a due day, paying the next statement keeps the residual interest from a carried one" do
    card = interest_card(close_day: 31, due_day: nil)
    charge(card.account, Date.new(2026, 8, 15), 1000)
    charge(card.account, Date.new(2026, 9, 20), -400)

    # August's $1,000 was carried into September, so October accrues on
    # September's $600: 600 x 19 (1-19 Oct) x 0.18 / 365 = 5.62
    summary = card.statement_summary(as_of: Date.new(2026, 10, 19), viewer: users(:family_admin))
    assert_equal BigDecimal("5.62"), summary.estimated_interest.amount
    assert summary.residual_interest

    # Paying September's $600 on 20 October settles September, not August:
    # 600 x 20 (1-20 Oct, the payment day included) x 0.18 / 365 = 5.92
    charge(card.account, Date.new(2026, 10, 20), -600)
    summary = card.statement_summary(as_of: Date.new(2026, 10, 20), viewer: users(:family_admin))
    assert_equal BigDecimal("5.92"), summary.estimated_interest.amount
    assert summary.residual_interest
  end

  test "without a due day, an earlier statement paid within its own cycle leaves the next cycle in grace" do
    card = interest_card(close_day: 31, due_day: nil)
    charge(card.account, Date.new(2026, 8, 15), 1000)
    charge(card.account, Date.new(2026, 9, 20), -1000)
    charge(card.account, Date.new(2026, 9, 22), 600)
    charge(card.account, Date.new(2026, 10, 20), -600)

    summary = card.statement_summary(as_of: Date.new(2026, 10, 20), viewer: users(:family_admin))
    assert_equal 0, summary.estimated_interest.amount
    assert_not summary.residual_interest
  end

  # A linked card's balances are calculated back from the provider's, so with
  # no entry on or before the close, what was owed there comes from the
  # balance record, not from an empty scope read as nothing owed.
  test "a linked card's closed bill with no earlier entry is read from its balance record" do
    card = interest_card(close_day: 10, due_day: 26)
    card.account.update!(plaid_account: plaid_accounts(:one))
    charge(card.account, Date.new(2026, 10, 14), 100)
    card.account.balances.create!(date: Date.new(2026, 10, 10), balance: 1000, start_cash_balance: 1000, cash_balance: 1000, currency: "USD")

    summary = card.statement_summary(as_of: Date.new(2026, 10, 16), viewer: users(:family_admin))

    assert_equal Money.new(1000, "USD"), summary.balance
    assert_equal :unpaid, summary.status
    assert summary.estimated_interest.positive?
  end

  # Without that record the closed bill is unknown, so neither the status
  # nor the interest claims it was paid.
  test "a linked card's closed bill with no earlier entry or record is unknown" do
    card = interest_card(close_day: 10, due_day: 26)
    card.account.update!(plaid_account: plaid_accounts(:one))
    charge(card.account, Date.new(2026, 10, 14), 100)

    summary = card.statement_summary(as_of: Date.new(2026, 10, 16), viewer: users(:family_admin))

    assert_nil summary.balance
    assert_nil summary.status
    assert_nil summary.estimated_interest
  end

  # With the bill unknown, a passed due date is not shown as overdue: nothing
  # says a bill was owed or that it went unpaid.
  test "an unknown closed bill does not keep its passed due date" do
    card = interest_card(close_day: 10, due_day: 26)
    card.account.update!(plaid_account: plaid_accounts(:one))
    charge(card.account, Date.new(2026, 10, 14), 100)

    summary = card.statement_summary(as_of: Date.new(2026, 10, 27), viewer: users(:family_admin))

    assert_nil summary.remaining
    assert_nil summary.status
    assert_nil summary.due_date
    assert_equal Date.new(2026, 10, 26), summary.last_due_date
  end

  # The other side: before it passes, the due date is the cycle's own and
  # stays, whatever is known about the bill.
  test "an unknown closed bill keeps its due date until it passes" do
    card = interest_card(close_day: 10, due_day: 26)
    card.account.update!(plaid_account: plaid_accounts(:one))
    charge(card.account, Date.new(2026, 10, 14), 100)

    assert_equal Date.new(2026, 10, 26), card.statement_summary(as_of: Date.new(2026, 10, 16), viewer: users(:family_admin)).due_date
    assert_equal Date.new(2026, 10, 26), card.statement_summary(as_of: Date.new(2026, 10, 26), viewer: users(:family_admin)).due_date
  end

  # A bill read from the records whose payments cannot be added up is still a
  # bill, so its passed due date stays.
  test "a known closed bill with payments that cannot be read keeps its passed due date" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 10, 1), 100)
    card.account.entries.create!(
      name: "Foreign credit", date: Date.new(2026, 10, 15), amount: -1, currency: "EUR", entryable: Transaction.new
    )

    summary = card.statement_summary(as_of: Date.new(2026, 10, 27), viewer: users(:family_admin))

    assert_equal Money.new(100, "USD"), summary.balance
    assert_nil summary.remaining
    assert_equal Date.new(2026, 10, 26), summary.due_date
  end

  # The other side: a manual card's balances start from zero, so no entry by
  # the close means nothing was owed.
  test "a manual card with no entry by the close owed nothing at it" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 10, 14), 100)

    summary = card.statement_summary(as_of: Date.new(2026, 10, 16), viewer: users(:family_admin))

    assert_equal Money.new(0, "USD"), summary.balance
    assert_equal :no_balance, summary.status
    assert_equal Money.new(0, "USD"), summary.estimated_interest
  end

  test "cycle interest is unknown while a backdated entry waits for its sync" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), 1000)
    charge(card.account, Date.new(2026, 10, 15), 100)
    as_of = Date.new(2026, 10, 16)

    # 1,000 over 11-16 Oct and 100 over 15-16 Oct: 6,200 x 0.18 / 365 = 3.06
    assert_equal BigDecimal("3.06"), card.cycle_interest_money(last_close: Date.new(2026, 10, 10), as_of: as_of).amount

    # Saved as the transaction form saves it: the entry, then a sync from its date.
    # The latest balance record is still 15 October, so the records look current.
    entry = card.account.entries.create!(
      name: "Backdated charge", date: Date.new(2026, 10, 12), amount: 500, currency: "USD", entryable: Transaction.new
    )
    entry.sync_account_later
    assert_nil card.cycle_interest_money(last_close: Date.new(2026, 10, 10), as_of: as_of)

    # 1,000 x 1 + 1,500 x 3 + 1,600 x 2 = 8,700 x 0.18 / 365 = 4.29
    card.account.syncs.incomplete.sole.perform
    assert_equal BigDecimal("4.29"), card.reload.cycle_interest_money(last_close: Date.new(2026, 10, 10), as_of: as_of).amount
  end

  # The Overview says why interest is unknown while a covering sync is still
  # to finish, and says nothing once it has.
  test "the statement summary marks interest awaiting a sync only while one is" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), 1000)
    charge(card.account, Date.new(2026, 10, 15), 100)
    as_of = Date.new(2026, 10, 16)

    assert_not card.statement_summary(as_of: as_of, viewer: users(:family_admin)).interest_awaiting_sync

    entry = card.account.entries.create!(
      name: "Backdated charge", date: Date.new(2026, 10, 12), amount: 500, currency: "USD", entryable: Transaction.new
    )
    entry.sync_account_later
    waiting = card.statement_summary(as_of: as_of, viewer: users(:family_admin))
    assert_nil waiting.estimated_interest
    assert waiting.interest_awaiting_sync

    card.account.syncs.incomplete.sole.perform
    done = card.reload.statement_summary(as_of: as_of, viewer: users(:family_admin))
    assert_equal BigDecimal("4.29"), done.estimated_interest.amount
    assert_not done.interest_awaiting_sync
  end

  # The other side: interest unknown for another reason, with no sync to wait
  # for, gets no such note.
  test "the statement summary does not mark interest unknown for another reason as awaiting a sync" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), 1000)
    card.account.entries.create!(
      name: "Foreign charge", date: Date.new(2026, 10, 14), amount: 50, currency: "EUR", entryable: Transaction.new
    )
    assert_empty card.account.syncs.incomplete

    summary = card.statement_summary(as_of: Date.new(2026, 10, 16), viewer: users(:family_admin))
    assert_nil summary.estimated_interest
    assert_not summary.interest_awaiting_sync
  end

  # A new entry dated after the newest balance record, with its sync queued:
  # that sync will make interest known, so the note shows.
  test "the statement summary marks interest awaiting a sync for an entry after the newest record" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), 1000)
    entry = card.account.entries.create!(
      name: "New charge", date: Date.new(2026, 10, 16), amount: 50, currency: "USD", entryable: Transaction.new
    )
    entry.sync_account_later

    summary = card.statement_summary(as_of: Date.new(2026, 10, 16), viewer: users(:family_admin))
    assert_nil summary.estimated_interest
    assert summary.interest_awaiting_sync
  end

  # A sync would not make interest known while an entry in another currency
  # keeps it unknown, so the note does not promise that it will.
  test "the statement summary does not mark interest awaiting a sync when another currency keeps it unknown" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), 1000)
    card.account.entries.create!(
      name: "Foreign charge", date: Date.new(2026, 10, 14), amount: 50, currency: "EUR", entryable: Transaction.new
    )
    entry = card.account.entries.create!(
      name: "Backdated charge", date: Date.new(2026, 10, 12), amount: 500, currency: "USD", entryable: Transaction.new
    )
    entry.sync_account_later
    assert card.account.syncs.incomplete.exists?

    summary = card.statement_summary(as_of: Date.new(2026, 10, 16), viewer: users(:family_admin))
    assert_nil summary.estimated_interest
    assert_not summary.interest_awaiting_sync
  end

  test "cycle interest stays known while a sync covers only days after the cycle's last day" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), 1000)
    charge(card.account, Date.new(2026, 10, 15), 100)

    card.account.sync_later(window_start_date: Date.new(2026, 10, 17))

    assert_equal BigDecimal("3.06"), card.cycle_interest_money(last_close: Date.new(2026, 10, 10), as_of: Date.new(2026, 10, 16)).amount
  end

  test "cycle interest is unknown while a sync starts on the cycle's last day or rebuilds every day" do
    [ Date.new(2026, 10, 16), nil ].each do |window_start|
      card = interest_card(close_day: 10, due_day: 26)
      charge(card.account, Date.new(2026, 9, 20), 1000)
      charge(card.account, Date.new(2026, 10, 15), 100)

      card.account.sync_later(window_start_date: window_start)

      assert_nil card.cycle_interest_money(last_close: Date.new(2026, 10, 10), as_of: Date.new(2026, 10, 16)), "window from #{window_start.inspect}"
    end
  end

  # A sync that never rebuilt the records leaves them as they were, so the
  # figure stays unknown until a sync that covers its days completes, however
  # long that takes and however it ended.
  test "cycle interest stays unknown when a pending sync was cancelled or its job was lost" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), 1000)
    charge(card.account, Date.new(2026, 10, 15), 100)
    last_close = Date.new(2026, 10, 10)
    as_of = Date.new(2026, 10, 16)

    sync = card.account.sync_later(window_start_date: Date.new(2026, 10, 12))
    assert_nil card.cycle_interest_money(last_close: last_close, as_of: as_of)

    sync.update_columns(cancel_requested_at: Time.current, status: "stale")
    assert_nil card.cycle_interest_money(last_close: last_close, as_of: as_of)

    sync.update_columns(cancel_requested_at: nil, status: "pending", created_at: (Sync::STALE_AFTER + 1.minute).ago)
    assert_nil card.cycle_interest_money(last_close: last_close, as_of: as_of)

    card.account.syncs.create!(window_start_date: Date.new(2026, 10, 12)).update_columns(status: "completed")
    assert_equal BigDecimal("3.06"), card.cycle_interest_money(last_close: last_close, as_of: as_of).amount
  end

  # A failed sync rebuilt nothing either: the backdated 500 is left out
  # (3.06) until a rebuild that includes it completes (4.29).
  test "cycle interest stays unknown after a backdated entry's sync fails, until a rebuild covers it" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), 1000)
    charge(card.account, Date.new(2026, 10, 15), 100)
    last_close = Date.new(2026, 10, 10)
    as_of = Date.new(2026, 10, 16)

    entry = card.account.entries.create!(
      name: "Backdated charge", date: Date.new(2026, 10, 12), amount: 500, currency: "USD", entryable: Transaction.new
    )
    entry.sync_account_later
    card.account.syncs.incomplete.sole.update_columns(status: "failed")
    assert_nil card.cycle_interest_money(last_close: last_close, as_of: as_of)

    card.account.sync_later(window_start_date: Date.new(2026, 10, 12)).perform
    assert_equal BigDecimal("4.29"), card.reload.cycle_interest_money(last_close: last_close, as_of: as_of).amount
  end

  # A running sync has already read its window, so a backdated entry saved
  # while it runs is not in what it rebuilds. It is asked for a full resync
  # once it finishes, and the figure stays unknown until that has run.
  test "cycle interest stays unknown when a backdated entry is saved during a running sync" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), 1000)
    charge(card.account, Date.new(2026, 10, 15), 100)
    last_close = Date.new(2026, 10, 10)
    as_of = Date.new(2026, 10, 16)

    running = card.account.sync_later(window_start_date: Date.new(2026, 10, 15))
    running.start!
    entry = card.account.entries.create!(
      name: "Backdated charge", date: Date.new(2026, 10, 12), amount: 500, currency: "USD", entryable: Transaction.new
    )
    entry.sync_account_later
    card.account.perform_sync(running)
    running.finalize_if_all_children_finalized
    assert running.reload.completed?
    assert_nil card.reload.cycle_interest_money(last_close: last_close, as_of: as_of)

    follow_up = card.account.syncs.incomplete.sole
    assert_nil follow_up.window_start_date
    follow_up.perform
    assert_equal BigDecimal("4.29"), card.reload.cycle_interest_money(last_close: last_close, as_of: as_of).amount
  end

  test "cycle interest stays unknown while a long sync is still running" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), 1000)
    charge(card.account, Date.new(2026, 10, 15), 100)

    sync = card.account.sync_later(window_start_date: Date.new(2026, 10, 12))
    sync.update_columns(status: "syncing", created_at: (Sync::VISIBLE_FOR + 1.minute).ago)

    assert_nil card.cycle_interest_money(last_close: Date.new(2026, 10, 10), as_of: Date.new(2026, 10, 16))
  end

  # A restart can leave a sync marked running that will never finish. Once a
  # newer sync on the account has completed, the records have been rebuilt
  # after it, so it no longer counts; a completed sync from before it does
  # not clear it.
  test "cycle interest ignores an orphaned sync once a newer one has completed" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), 1000)
    charge(card.account, Date.new(2026, 10, 15), 100)
    last_close = Date.new(2026, 10, 10)
    as_of = Date.new(2026, 10, 16)

    orphan = card.account.syncs.create!(window_start_date: Date.new(2026, 10, 12))
    orphan.update_columns(status: "syncing", created_at: 10.minutes.ago)
    earlier = card.account.syncs.create!
    earlier.update_columns(status: "completed", created_at: 20.minutes.ago)
    assert_nil card.cycle_interest_money(last_close: last_close, as_of: as_of)

    newer = card.account.syncs.create!
    newer.update_columns(status: "completed", created_at: 5.minutes.ago)
    assert_equal BigDecimal("3.06"), card.cycle_interest_money(last_close: last_close, as_of: as_of).amount
  end

  # A manual account's newer sync rebuilds only from its own window's start,
  # so it clears an older one only when that window covers the older one's.
  test "cycle interest stays unknown when a newer sync rebuilt only later days" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), 1000)
    charge(card.account, Date.new(2026, 10, 15), 100)
    last_close = Date.new(2026, 10, 10)
    as_of = Date.new(2026, 10, 16)

    running = card.account.syncs.create!(window_start_date: Date.new(2026, 10, 1))
    running.update_columns(status: "syncing", created_at: 10.minutes.ago)
    newer = card.account.syncs.create!(window_start_date: Date.current)
    newer.update_columns(status: "completed", created_at: 5.minutes.ago)
    assert_nil card.cycle_interest_money(last_close: last_close, as_of: as_of)

    # A newer window starting the same day, or earlier, covers it
    newer.update_columns(window_start_date: Date.new(2026, 10, 1))
    assert_equal BigDecimal("3.06"), card.cycle_interest_money(last_close: last_close, as_of: as_of).amount
    newer.update_columns(window_start_date: Date.new(2026, 9, 25))
    assert_equal BigDecimal("3.06"), card.cycle_interest_money(last_close: last_close, as_of: as_of).amount

    # A running full rebuild is covered only by another full rebuild
    running.update_columns(window_start_date: nil)
    assert_nil card.cycle_interest_money(last_close: last_close, as_of: as_of)
    newer.update_columns(window_start_date: nil)
    assert_equal BigDecimal("3.06"), card.cycle_interest_money(last_close: last_close, as_of: as_of).amount
  end

  # A linked account's balances are rebuilt from the provider's balance on
  # every sync, whatever the window, so any newer completed sync clears an
  # older one.
  test "on a linked card a newer completed sync clears an older one whatever its window" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), 1000)
    charge(card.account, Date.new(2026, 10, 15), 100)
    card.account.update!(plaid_account: plaid_accounts(:one))
    last_close = Date.new(2026, 10, 10)
    as_of = Date.new(2026, 10, 16)

    stuck = card.account.syncs.create!(window_start_date: Date.new(2026, 10, 1))
    stuck.update_columns(status: "syncing", created_at: 10.minutes.ago)
    assert_nil card.cycle_interest_money(last_close: last_close, as_of: as_of)

    newer = card.account.syncs.create!(window_start_date: Date.new(2026, 10, 15))
    newer.update_columns(status: "completed", created_at: 5.minutes.ago)
    assert_equal BigDecimal("3.06"), card.cycle_interest_money(last_close: last_close, as_of: as_of).amount
  end

  # A linked account's balances are calculated back from the provider's
  # balance on every sync, whatever the window, so an entry dated after the
  # cycle still moves the cycle's records.
  test "cycle interest on a linked card is unknown while any sync is pending" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), 1000)
    charge(card.account, Date.new(2026, 10, 15), 100)
    card.account.update!(plaid_account: plaid_accounts(:one))

    card.account.sync_later(window_start_date: Date.new(2026, 10, 17))

    assert_nil card.cycle_interest_money(last_close: Date.new(2026, 10, 10), as_of: Date.new(2026, 10, 16))
  end

  # The earlier statement counts payments up to and including the close that
  # ends its following cycle: one on that close day settles August, one the
  # day after goes to September and leaves August carried.
  test "without a due day, a payment on the following close day settles the earlier statement" do
    { Date.new(2026, 9, 30) => false, Date.new(2026, 10, 1) => true }.each do |paid_on, residual|
      card = interest_card(close_day: 31, due_day: nil)
      charge(card.account, Date.new(2026, 8, 15), 1000)
      charge(card.account, paid_on, -1000)
      charge(card.account, Date.new(2026, 10, 5), 500)

      summary = card.statement_summary(as_of: Date.new(2026, 10, 20), viewer: users(:family_admin))
      assert_equal residual, summary.residual_interest, "paid on #{paid_on}"
      assert_equal residual, summary.estimated_interest.positive?, "paid on #{paid_on}"
    end
  end

  test "an actual/360 card divides the APR by 360 days" do
    card = interest_card(close_day: 10, due_day: 26)
    card.update!(day_count_convention: "actual_360")
    charge(card.account, Date.new(2026, 8, 20), 1000)
    charge(card.account, Date.new(2026, 9, 20), -500)

    # 20,000 balance-days x 0.18 / 360
    assert_equal BigDecimal("10.00"), card.cycle_interest_money(last_close: Date.new(2026, 9, 10), as_of: Date.new(2026, 10, 10)).amount
  end

  test "a balance update that lowers the balance counts from its own day" do
    card = interest_card(close_day: 31, due_day: 25)
    charge(card.account, Date.new(2026, 8, 15), 1000)
    balance_update(card.account, Date.new(2026, 9, 21), 500)

    # A balance update is not a payment, so it has no next-day rule:
    # 1,000 x 20 (1-20 Sep) + 500 x 10 (21-30 Sep) = 25,000 balance-days.
    # From the next day it would be 25,500, or 12.58.
    assert_equal BigDecimal("12.33"), card.cycle_interest_money(last_close: Date.new(2026, 8, 31), as_of: Date.new(2026, 9, 30)).amount
  end

  test "cycle interest is unknown without an APR" do
    card = interest_card(close_day: 10, due_day: 26)
    card.update!(apr: nil)
    charge(card.account, Date.new(2026, 8, 20), 1000)

    assert_nil card.cycle_interest_money(last_close: Date.new(2026, 9, 10), as_of: Date.new(2026, 10, 10))
  end

  test "cycle interest is unknown when the cycle holds an entry in another currency" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 8, 20), 1000)
    card.account.entries.create!(
      name: "Foreign charge", date: Date.new(2026, 9, 15), amount: 50, currency: "EUR", entryable: Transaction.new
    )

    assert_nil card.cycle_interest_money(last_close: Date.new(2026, 9, 10), as_of: Date.new(2026, 10, 10))
  end

  test "cycle interest is unknown when an entry in the cycle is newer than the balance records" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 8, 20), 1000)
    charge(card.account, Date.new(2026, 10, 5), 100)
    assert_not_nil card.cycle_interest_money(last_close: Date.new(2026, 9, 10), as_of: Date.new(2026, 10, 10))

    # Posted after the last sync built the balance records, which end on 5 October.
    card.account.entries.create!(
      name: "Unsynced charge", date: Date.new(2026, 10, 8), amount: 2000, currency: "USD", entryable: Transaction.new
    )

    assert_nil card.cycle_interest_money(last_close: Date.new(2026, 9, 10), as_of: Date.new(2026, 10, 10))
  end

  test "cycle interest is unknown when an entry before the cycle is newer than the balance records" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 5), 1000)
    assert_not_nil card.cycle_interest_money(last_close: Date.new(2026, 9, 10), as_of: Date.new(2026, 10, 10))

    # Posted after the records, which end on 5 September, and before the cycle opens
    card.account.entries.create!(
      name: "Unsynced charge", date: Date.new(2026, 9, 8), amount: 2000, currency: "USD", entryable: Transaction.new
    )

    assert_nil card.cycle_interest_money(last_close: Date.new(2026, 9, 10), as_of: Date.new(2026, 10, 10))
  end

  test "cycle interest is unknown rather than in grace when a stale record shows the statement cleared" do
    card = interest_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 1), 100)
    charge(card.account, Date.new(2026, 9, 5), -100)
    assert_equal 0, card.cycle_interest_money(last_close: Date.new(2026, 9, 10), as_of: Date.new(2026, 10, 10)).amount

    # The records end at 0 on 5 September; this charge is in the closed statement
    card.account.entries.create!(
      name: "Unsynced charge", date: Date.new(2026, 9, 8), amount: 2000, currency: "USD", entryable: Transaction.new
    )

    assert_nil card.cycle_interest_money(last_close: Date.new(2026, 9, 10), as_of: Date.new(2026, 10, 10))
  end

  test "a card takes actual/365 by default and accepts only the listed bases" do
    card = statement_card(close_day: 10, due_day: 26)

    assert_equal "actual_365", card.day_count_convention

    card.day_count_convention = "actual_360"
    assert card.valid?

    card.day_count_convention = "thirty_360"
    assert_not card.valid?
    assert card.errors[:day_count_convention].present?
  end

  test "the statement summary refuses a remaining amount it cannot total" do
    card = statement_card(close_day: 10, due_day: 26)
    charge(card.account, Date.new(2026, 9, 20), 300)
    foreign = card.account.entries.create!(
      name: "Foreign payment",
      date: Date.new(2026, 10, 12),
      amount: -100,
      currency: "EUR",
      entryable: Transaction.new
    )

    summary = card.statement_summary(as_of: Date.new(2026, 10, 16), viewer: users(:family_admin))

    assert_nil summary.remaining
    assert_nil summary.status
    assert_nil summary.charges
    assert_nil summary.credits
    assert_nil summary.accrued
    assert_nil summary.estimated_interest
    assert foreign.persisted?
  end

  private
    def statement_card(close_day:, due_day:, minimum_payment: 100, currency: "USD")
      card = CreditCard.create!(
        statement_close_day: close_day,
        due_day: due_day,
        minimum_payment: minimum_payment,
        apr: 18.99,
        available_credit: 5_000
      )

      account = Account.create!(
        family: accounts(:credit_card).family,
        name: "Statement Cycle Card",
        balance: 0,
        currency: currency,
        classification: "liability",
        status: "active",
        accountable: card
      )

      card.reload
    end

    # 18% so the worked figures read as the usual card examples.
    def interest_card(close_day:, due_day:)
      card = statement_card(close_day: close_day, due_day: due_day)
      card.update!(apr: 18)
      card
    end

    def scheduled_payment_series(card, source:, stale:)
      series = card.account.family.recurring_transactions.create!(
        name: "Card payment #{stale}",
        account: source,
        destination_account: card.account,
        amount: 100,
        currency: "USD",
        status: "active",
        bill_type: "transfer",
        manual: true,
        dedup_scope: "card-payment-#{card.account.id}-#{stale}",
        expected_day_of_month: stale.day,
        last_occurrence_date: stale << 1,
        next_expected_date: stale
      )

      series.reload
    end

    # A balance update states what is owed on that date, as a reconciliation
    # or the opening balance does.
    def balance_update(account, date, balance)
      entry = account.entries.create!(
        name: "Balance update",
        date: date,
        amount: balance,
        currency: account.currency,
        entryable: Valuation.new(kind: "reconciliation")
      )
      materialize_balances(account)
      entry
    end

    # Positive amount is a charge on a liability; negative is a payment, which
    # is how ForwardCalculator reads a card's entries.
    def charge(account, date, amount)
      entry = account.entries.create!(
        name: "Statement test entry",
        date: date,
        amount: amount,
        currency: account.currency,
        entryable: Transaction.new
      )
      materialize_balances(account)
      entry
    end

    # The statement reads the account's balance records, which sync builds from
    # the entries. Tests build them the same way after changing the entries.
    def materialize_balances(account)
      Balance::Materializer.new(account, strategy: :forward).materialize_balances
    end
end
