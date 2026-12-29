require "test_helper"

class Portfolio::DailyReturnsTest < ActiveSupport::TestCase
  include PortfolioReturnsTestHelper
  include ActiveJob::TestHelper

  setup do
    @family = families(:empty) # currency USD
    @account = create_portfolio_account(family: @family)
    @day_one = Date.new(2026, 3, 2)
    @day_two = Date.new(2026, 3, 3)
  end

  # The hand-computed arithmetic:
  #
  #   day 1: 1000 -> 1100, no flow          r = 1100 / 1000       - 1 = 0.10
  #   day 2: 1100 -> 2310, 1000 deposited   r = 2310 / (1100+1000) - 1 = 0.10
  #
  # The deposit belongs in the DENOMINATOR. Put it in the numerator instead
  # (end-of-day convention) and day two reads 2310/1100 - 1 = 1.10 -- a 110%
  # day, produced entirely by the user moving their own money.
  test "start of day flow convention places the flow in the denominator" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_100, market_flow: 100, start_non_cash: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_100, closing: 2_310,
                cash_flow: 1_000, market_flow: 210
    deposit account: @account, date: @day_two, amount: 1_000

    rows = daily_returns.rows
    second = rows.last

    assert_equal 2, rows.size
    assert_equal BigDecimal("1100"), second.value_open
    assert_equal BigDecimal("1000"), second.external_flow
    assert_equal BigDecimal("2100"), second.denominator, "the flow must be inside the denominator"

    returns = daily_returns.returns.map(&:last)
    assert_in_delta 0.10, returns.first.to_f, 0.000001
    assert_in_delta 0.10, returns.last.to_f, 0.000001
  end

  # A Contribution-labelled trade with a cash amount is a buy to the balance
  # calculators: cash down 500, holdings up 500, the account flat. It is no
  # flow, so the day is flat. Counted at -amount it was a 500 outflow, a
  # 500 denominator, and a flat day read as +100%.
  test "a contribution trade that settles in cash is not an external flow" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000

    @account.entries.create!(
      name: "Contribution", date: @day_two, amount: 500, currency: @account.currency,
      entryable: Trade.new(security: security_under_test, qty: 5, price: 100,
                           currency: @account.currency, investment_activity_label: "Contribution")
    )

    second = daily_returns.rows.last

    assert_equal BigDecimal("0"), second.external_flow
    assert_equal BigDecimal("0"), second.unexplained
    assert_in_delta 0.0, daily_returns.returns.last.last.to_f, 0.000001
  end

  # The Transfer-labelled form of the same buy. Its cash amount says the
  # balance paid for the units, so nothing crossed the scope.
  test "a transfer labelled trade that settles in cash is not an external flow" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000

    @account.entries.create!(
      name: "Transfer in", date: @day_two, amount: 500, currency: @account.currency,
      entryable: Trade.new(security: security_under_test, qty: 5, price: 100,
                           currency: @account.currency, investment_activity_label: "Transfer")
    )

    series = daily_returns
    second = series.rows.last

    assert_equal BigDecimal("0"), second.external_flow
    assert_equal BigDecimal("0"), second.unexplained
    assert_in_delta 0.0, series.returns.last.last.to_f, 0.000001
  end

  # 400 leaves one selected account on Monday and reaches the other on
  # Tuesday. Each balance moves on its own leg's date, so each leg is a flow on
  # that day. Read as one internal move it was -20% on Monday and +25% on
  # Tuesday, and a period ending on Monday kept the loss.
  test "transfer legs posted on different days are no return on either day" do
    other = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 600, cash_flow: -400
    lay_balance account: other, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: other, date: @day_two, opening: 1_000, closing: 1_000
    day_three = @day_two + 1.day
    lay_balance account: @account, date: day_three, opening: 600, closing: 600
    lay_balance account: other, date: day_three, opening: 1_000, closing: 1_400, cash_flow: 400

    transfer = Transfer::Creator.new(
      family: @family, source_account_id: @account.id, destination_account_id: other.id,
      date: @day_two, amount: 400
    ).create
    transfer.inflow_transaction.entry.update!(date: day_three)

    series = daily_returns(account_ids: [ @account.id, other.id ], end_date: day_three)
    rows = series.rows.index_by(&:date)

    assert_equal BigDecimal("-400"), rows.fetch(@day_two).external_flow
    assert_equal BigDecimal("400"), rows.fetch(day_three).external_flow
    series.returns.each { |date, r| assert_in_delta 0.0, r.to_f, 0.000001, "#{date} is no return" }
  end

  # The account does not move in its own currency; the rate does.
  # Because returns are quoted in the family's currency, that is a real 10% day
  # for this family, and it must appear as one.
  test "exchange rate movement alone produces a return" do
    eur = create_portfolio_account(family: @family, currency: "EUR")
    lay_balance account: eur, date: @day_one, opening: 1_000, closing: 1_000

    set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.0
    set_rate from: "EUR", to: "USD", date: @day_two, rate: 1.1

    returns = daily_returns(account_ids: [ eur.id ]).returns.map(&:last)

    assert_in_delta 0.10, returns.last.to_f, 0.000001,
                    "a rate move with a flat local balance is still a return to this family"
  end

  # A full withdrawal leaves V_open + F == 0. Dividing by it raises;
  # allowing a negative denominator through is worse, because it silently
  # reverses the sign of the day's return.
  test "a non positive denominator suppresses the day rather than inverting it" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 0, cash_flow: -1_000
    deposit account: @account, date: @day_two, amount: -1_000

    rows = daily_returns.rows
    second = rows.last

    assert_equal BigDecimal("-1000"), second.external_flow
    assert_equal BigDecimal("0"), second.denominator
    assert second.suppressed, "a zero denominator must be suppressed"
    assert_equal [ @day_two ], daily_returns.suppressed_rows.map(&:date)
    assert_equal BigDecimal("0"), daily_returns.returns.last.last
  end

  # The case the zero test above cannot see. A withdrawal larger than the
  # opening value leaves a NEGATIVE start-of-day capital, and dividing by it
  # flips the sign: here the day's 100 close over a -500 denominator reads as a
  # -120% day. A guard that only refused zero would let that through.
  test "an over-withdrawal suppresses the day rather than reversing its sign" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 100,
                cash_flow: -1_500, market_flow: 600
    deposit account: @account, date: @day_two, amount: -1_500

    second = daily_returns.rows.last

    assert_equal BigDecimal("-500"), second.denominator, "the fixture must reach a negative denominator"
    assert second.suppressed, "a negative denominator must be suppressed"
    assert_equal BigDecimal("0"), daily_returns.returns.last.last,
                 "a suppressed day contributes nothing, not a reversed return"
  end

  # `InvestmentStatement#period_return_trend` converts a missing
  # rate at parity (COALESCE(rate, 1)), which turns 1,000 EUR into 1,000 USD
  # without saying so. A missing pair has to be visible.
  test "a currency pair with no rate is flagged rather than converted at parity" do
    eur = create_portfolio_account(family: @family, currency: "EUR")
    lay_balance account: eur, date: @day_one, opening: 1_000, closing: 1_000
    # No ExchangeRate rows exist for EUR -> USD at all.

    returns = daily_returns(account_ids: [ eur.id ])

    assert returns.rate_missing?, "a pair with no rate anywhere must be flagged"
    refute_equal BigDecimal("1000"), returns.rows.first.value_close,
                 "a missing rate must not silently produce the parity-converted figure"
  end

  test "a buy is internal and does not enter the external flow" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    buy_trade account: @account, date: @day_two, qty: 2, price: 100

    assert_equal BigDecimal("0"), daily_returns.rows.last.external_flow,
                 "a buy moves cash into holdings inside the account; it is not a contribution"
  end

  test "a dividend is income rather than an external flow" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_050, cash_flow: 50
    income_trade account: @account, date: @day_two, amount: 50

    row = daily_returns.rows.last

    assert_equal BigDecimal("50"), row.income
    assert_equal BigDecimal("0"), row.external_flow,
                 "classifying income as a flow would cancel it out of the return entirely"
  end

  test "a transaction shaped dividend is income too" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_050, cash_flow: 50
    income_transaction account: @account, date: @day_two, amount: 50

    row = daily_returns.rows.last

    assert_equal BigDecimal("50"), row.income, "the provider shape must not change the classification"
    assert_equal BigDecimal("0"), row.external_flow
  end

  # Excluding an entry hides it from budgets and reports, but
  # Balance::SyncCache still applies it, so the balance moves by it. Left out of
  # the denominator, an excluded 500 deposit read as a 50% day. This reverses
  # the earlier "an excluded entry contributes no flow", which pinned that gap.
  test "an excluded entry still counts as a flow because it moved the balance" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_500, cash_flow: 500
    entry = deposit(account: @account, date: @day_two, amount: 500)
    entry.update!(excluded: true)

    assert_equal BigDecimal("500"), daily_returns.rows.last.external_flow
    assert_in_delta 0.0, daily_returns.returns.last.last.to_f, 0.000001,
                    "the deposit explains the whole move, so the day returned nothing"
  end

  # The one excluded entry the balance does NOT apply: a split parent.
  # Entry#split! marks the parent excluded and its children carry the amount,
  # and Balance::SyncCache skips the parent. Counting excluded entries must not
  # count the parent as well, or the deposit enters the denominator twice.
  test "a split deposit counts once, through its children" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_500, cash_flow: 500
    parent = deposit(account: @account, date: @day_two, amount: 500)
    parent.split!([ { name: "Part one", amount: -300 }, { name: "Part two", amount: -200 } ])

    assert parent.reload.excluded, "split! marks the parent excluded"
    assert_equal BigDecimal("500"), daily_returns.rows.last.external_flow
  end

  test "a split dividend stays income through its children" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_100, cash_flow: 100
    parent = income_transaction(account: @account, date: @day_two, amount: 100)
    parent.split!([ { name: "Part one", amount: -60 }, { name: "Part two", amount: -40 } ])

    # Older splits can have both unlabelled and individually labelled children.
    parent.child_entries.first.entryable.update!(investment_activity_label: nil)
    row = daily_returns.rows.last
    assert_equal BigDecimal("100"), row.income
    assert_equal BigDecimal("0"), row.external_flow
    assert_in_delta 0.10, daily_returns.returns.last.last.to_f, 0.000001
  end

  test "a disabled account stops contributing after its cut off date" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000

    returns = Portfolio::DailyReturns.new(
      account_ids: [ @account.id ],
      currency: @family.currency,
      period: Period.custom(start_date: @day_one, end_date: @day_two),
      active_until_dates: { @account.id => @day_one }
    )

    assert_equal BigDecimal("1000"), returns.rows.first.value_close
    assert_equal BigDecimal("0"), returns.rows.last.value_close,
                 "the account is closed on day two and must contribute nothing"
  end

  # Regression. Asserting value_close alone was not enough: the account leaving
  # the scope drops it from value_close while value_open still carries
  # yesterday's close, so the ratio read -100% and #chain multiplied the whole
  # period's TWR by zero. Closing a broker made every historical return vanish.
  #
  # Any caller that passes active_until_dates reaches this.
  #
  # The value an account carries out of the scope is a composition OUTFLOW,
  # not a zero-return day. Here the only account leaves entirely, so the
  # denominator is 1,000 - 1,000 = 0 and the non-positive denominator rule
  # still suppresses the day -- for the denominator, not for the departure.
  test "the day an account leaves the scope is suppressed rather than read as a total loss" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000

    returns = Portfolio::DailyReturns.new(
      account_ids: [ @account.id ],
      currency: @family.currency,
      period: Period.custom(start_date: @day_one, end_date: @day_two),
      active_until_dates: { @account.id => @day_one }
    )

    closing_day = returns.rows.last
    assert_equal BigDecimal("0"), returns.returns.to_h.fetch(@day_two),
                 "a full exit contributes nothing to the chain"
    assert closing_day.suppressed, "the denominator is zero once the value has left"

    # The balance did not evaporate, it left the scope, and the composition
    # outflow now describes it: nothing is left unexplained.
    assert_equal BigDecimal("0"), closing_day.unexplained,
                 "the value carried out is a composition flow, not an unexplained move"
    assert_equal BigDecimal("-1000"), closing_day.composition_flow
    assert_equal BigDecimal("0"), closing_day.market
  end

  # Staying moves 1,000 -> 1,050 on day three; Leaving carries 400 out
  # after its cut-off on day two. The only investment return in the period is
  # Staying's 50 on 1,000:
  #
  #   day three: value_open 1,400, departure -400, value_close 1,050
  #   r = 1,050 / (1,400 - 400) - 1 = 0.05
  #
  # Suppressing the departure day instead would report 0% and throw
  # the period's only real gain away.
  test "an account leaving carries its value out and the day keeps the rest of the portfolio's return" do
    day_three = @day_two + 1.day
    leaving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_050, market_flow: 50
    lay_balance account: leaving, date: @day_one, opening: 400, closing: 400
    lay_balance account: leaving, date: @day_two, opening: 400, closing: 400

    returns = Portfolio::DailyReturns.new(
      account_ids: [ @account.id, leaving.id ],
      currency: @family.currency,
      period: Period.custom(start_date: @day_one, end_date: day_three),
      active_until_dates: { leaving.id => @day_two }
    )

    assert_in_delta 0.05, returns.returns.to_h.fetch(day_three).to_f, 0.000001,
                    "the staying account's 5% survives the other account leaving"
    departure_day = returns.rows.last
    assert_not departure_day.suppressed, "a departure is a flow, not a reason to drop the day"
    assert_equal BigDecimal("-400"), departure_day.composition_flow
    assert_equal BigDecimal("0"), departure_day.unexplained
  end

  # An account whose first balance row falls inside the period, after
  # its first day, brings that row's opening value into the scope. The flat
  # account holds 1,000; Arriving appears on day two holding 500:
  #
  #   day two: value_open 1,000, arrival +500, value_close 1,500
  #   r = 1,500 / (1,000 + 500) - 1 = 0
  #
  # Reading the arrival as return reported a 50% day for a flat portfolio.
  test "an account arriving mid-period brings its opening value as a composition inflow, not a return" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: arriving, date: @day_two, opening: 500, closing: 500

    returns = daily_returns(account_ids: [ @account.id, arriving.id ])

    assert_in_delta 0.0, returns.returns.to_h.fetch(@day_two).to_f, 0.000001,
                    "money arriving in the scope is not a return"
    arrival_day = returns.rows.last
    assert_equal BigDecimal("500"), arrival_day.composition_flow
    assert_equal BigDecimal("0"), arrival_day.unexplained
  end

  # The same rule on rows the real forward calculator writes: a manual account
  # whose opening anchor falls inside the period. The calculator seeds from the
  # anchor, so the first row opens at 500 with no adjustments.
  test "an arrival written by the forward calculator is measured from its first row's opening balance" do
    manual = create_portfolio_account(family: @family)
    manual.set_opening_anchor_balance(balance: 500, date: @day_two)
    Balance::Materializer.new(manual, strategy: :forward).materialize_balances
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000

    first_row = manual.balances.order(:date).first
    assert_equal @day_two, first_row.date, "the fixture must arrive inside the period, or this proves nothing"
    assert_equal BigDecimal("500"), first_row.start_balance

    returns = daily_returns(account_ids: [ @account.id, manual.id ])

    assert_in_delta 0.0, returns.returns.to_h.fetch(@day_two).to_f, 0.000001
    assert_equal BigDecimal("500"), returns.rows.last.composition_flow
  end

  # The reverse calculator (linked accounts) writes the same shape with an
  # opening anchor: the anchor day's row opens and closes at the anchor total.
  test "an arrival written by the reverse calculator with an opening anchor is measured from its first row's opening balance" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000

    anchored = create_portfolio_account(family: @family)
    anchored.set_opening_anchor_balance(balance: 500, date: @day_two)
    anchored.set_current_balance(500)
    Balance::Materializer.new(anchored, strategy: :reverse).materialize_balances

    first_row = anchored.balances.order(:date).first
    assert_equal @day_two, first_row.date, "the fixture must arrive inside the period, or this proves nothing"
    assert_equal BigDecimal("500"), first_row.start_balance

    returns = daily_returns(account_ids: [ @account.id, anchored.id ])

    assert_in_delta 0.0, returns.returns.to_h.fetch(@day_two).to_f, 0.000001, "an anchored arrival is not a return"
    assert_equal BigDecimal("500"), returns.rows.last.composition_flow
  end

  # Without an anchor, Account::OpeningBalanceManager#opening_date is the day
  # BEFORE the oldest entry, so a 50 deposit on day three gives a first row on
  # day two, opening at 500 derived backwards from the current balance of 550.
  #
  #   day two:   arrival +500, value 1,000 -> 1,500           r = 0
  #   day three: deposit +50,  value 1,500 -> 1,550           r = 1,550 / 1,550 - 1 = 0
  test "an arrival written by the reverse calculator without an opening anchor is measured the same way" do
    day_three = @day_two + 1.day
    [ @day_one, @day_two, day_three ].each { |date| lay_balance account: @account, date: date, opening: 1_000, closing: 1_000 }

    unanchored = create_portfolio_account(family: @family)
    deposit account: unanchored, date: day_three, amount: 50
    unanchored.set_current_balance(550)
    Balance::Materializer.new(unanchored, strategy: :reverse).materialize_balances

    first_row = unanchored.balances.order(:date).first
    assert_equal @day_two, first_row.date, "the fixture must arrive after the period's first day, or this proves nothing"
    assert_equal BigDecimal("500"), first_row.start_balance

    returns = daily_returns(account_ids: [ @account.id, unanchored.id ], end_date: day_three)
    by_date = returns.rows.index_by(&:date)

    assert_in_delta 0.0, returns.returns.to_h.fetch(@day_two).to_f, 0.000001, "an unanchored arrival is not a return"
    assert_in_delta 0.0, returns.returns.to_h.fetch(day_three).to_f, 0.000001, "the next day's deposit is not a return either"
    assert_equal BigDecimal("500"), by_date.fetch(@day_two).composition_flow
    assert_equal BigDecimal("50"), by_date.fetch(day_three).external_flow
  end

  # The arrival is the account's OPENING value, not its closing one: a gain it
  # makes on its first day on a position it already held is a real return.
  #
  #   day two: value_open 1,000, arrival +500, value_close 1,000 + 550 = 1,550
  #   r = 1,550 / (1,000 + 500) - 1 = 0.033333
  test "an account arriving and gaining on its first day keeps that day's gain" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: arriving, date: @day_two, opening: 500, closing: 550, market_flow: 50, start_non_cash: 500

    returns = daily_returns(account_ids: [ @account.id, arriving.id ])

    assert_in_delta 0.033333, returns.returns.to_h.fetch(@day_two).to_f, 0.000001,
                    "the arriving account's first-day gain is a return; its opening value is not"
    assert_equal BigDecimal("500"), returns.rows.last.composition_flow
    assert_equal BigDecimal("0"), returns.rows.last.unexplained
  end

  # An account whose history begins only after its own cut-off never enters the
  # scope: value_close excludes it, so counting its opening value as an arrival
  # would put capital in the denominator that no closing value contains.
  test "an account whose first balance row falls after its cut off never arrives" do
    late = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: late, date: @day_two, opening: 500, closing: 500

    returns = Portfolio::DailyReturns.new(
      account_ids: [ @account.id, late.id ],
      currency: @family.currency,
      period: Period.custom(start_date: @day_one, end_date: @day_two),
      active_until_dates: { late.id => @day_one }
    )

    assert_in_delta 0.0, returns.returns.to_h.fetch(@day_two).to_f, 0.000001
    assert_equal BigDecimal("0"), returns.rows.last.composition_flow
  end

  # An arrival is treated as any start-of-day flow: it is converted at the
  # PREVIOUS day's rate, and that day's rate move on it is a real currency gain.
  #
  #   rates EUR->USD: day one 1.0, day two 1.2
  #   day two: value_open 1,000 USD, arrival 500 EUR x 1.0 = 500 USD
  #            value_close 1,000 + 500 x 1.2 = 1,600 USD
  #   r = 1,600 / (1,000 + 500) - 1 = 0.066667
  #   fx_effect 500 x (1.2 - 1.0) = 100, unexplained 0
  test "a foreign currency arrival converts at the previous day's rate and reconciles" do
    eur = create_portfolio_account(family: @family, currency: "EUR")
    set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.0
    set_rate from: "EUR", to: "USD", date: @day_two, rate: 1.2
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: eur, date: @day_two, opening: 500, closing: 500

    returns = daily_returns(account_ids: [ @account.id, eur.id ])
    arrival_day = returns.rows.last

    assert_in_delta 0.066667, returns.returns.to_h.fetch(@day_two).to_f, 0.000001,
                    "only the rate move on the arrived capital is a return"
    assert_equal BigDecimal("500"), arrival_day.composition_flow
    assert_in_delta 100.0, arrival_day.fx_effect.to_f, 0.000001
    assert_equal BigDecimal("0"), arrival_day.unexplained
  end

  # Not an arrival: an account whose first balance row is the period's first
  # day already contributes its opening value through value_open, so counting
  # it as a composition inflow as well would double it.
  test "an account whose first balance row is the period's first day is not an arrival" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_100, market_flow: 100, start_non_cash: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_100, closing: 1_100

    returns = daily_returns

    assert_equal BigDecimal("1000"), returns.rows.first.value_open
    assert_in_delta 0.10, returns.returns.first.last.to_f, 0.000001
    assert_equal [ BigDecimal("0"), BigDecimal("0") ], returns.rows.map(&:composition_flow)
  end

  # A first row that opens holding nothing (start_non_cash 0) and closes with
  # positions: the calculators book positions first priced that day, with no
  # buy behind them, as net_market_flows. A linked account whose history starts
  # after its holdings were bought writes exactly this. The positions are
  # value arriving, not return.
  #
  #   day two: value_open 1,000, arrival 0.0006 + 1,188.11, the other account +10
  #   r = 2,198.1106 / (1,000 + 1,188.1106) - 1
  test "an arrival's positions first priced on its first row arrive rather than return" do
    day_three = @day_two + 1.day
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_010, market_flow: 10, start_non_cash: 1_000
    lay_balance account: @account, date: day_three, opening: 1_010, closing: 1_010, start_non_cash: 1_010
    lay_balance account: arriving, date: @day_two, opening: BigDecimal("0.0006"), closing: BigDecimal("1188.1106"),
                market_flow: BigDecimal("1188.11")
    lay_balance account: arriving, date: day_three, opening: BigDecimal("1188.1106"), closing: BigDecimal("1199.9917"),
                market_flow: BigDecimal("11.8811"), start_non_cash: BigDecimal("1188.11")

    returns = daily_returns(account_ids: [ @account.id, arriving.id ], end_date: day_three)
    arrival_day, next_day = returns.rows.index_by(&:date).values_at(@day_two, day_three)

    assert_in_delta (BigDecimal("2198.1106") / BigDecimal("2188.1106") - 1).to_f,
                    returns.returns.to_h.fetch(@day_two).to_f, 0.000001
    assert_equal BigDecimal("1188.1106"), arrival_day.composition_flow
    assert_equal BigDecimal("10"), arrival_day.market, "only the account already held moved with the market"
    assert_equal BigDecimal("0"), arrival_day.unexplained

    assert_equal BigDecimal("11.8811"), next_day.market, "a later row's move is a return"
    assert_equal BigDecimal("0"), next_day.composition_flow
    assert_in_delta (BigDecimal("11.8811") / BigDecimal("2198.1106")).to_f,
                    returns.returns.to_h.fetch(day_three).to_f, 0.000001
  end

  # The same row on the period's first day reaches the series through
  # value_open, so that is where its positions go.
  test "positions first priced on the period's first day open the period rather than return" do
    lay_balance account: @account, date: @day_one, opening: BigDecimal("0.0006"), closing: BigDecimal("1188.1106"),
                market_flow: BigDecimal("1188.11")
    lay_balance account: @account, date: @day_two, opening: BigDecimal("1188.1106"), closing: BigDecimal("1188.1106"),
                start_non_cash: BigDecimal("1188.11")

    first = daily_returns.rows.first

    assert_equal BigDecimal("1188.1106"), first.value_open
    assert_equal BigDecimal("0"), first.market
    assert_equal BigDecimal("0"), first.composition_flow
    assert_equal BigDecimal("0"), first.unexplained
    assert_in_delta 0.0, daily_returns.returns.first.last.to_f, 0.000001
  end

  # The twin of "an account arriving and gaining on its first day keeps that
  # day's gain", opening with nothing held: the 50 is a position first priced
  # that day, so it arrives with the rest and the day is flat.
  test "an arrival opening with nothing held brings its first day's market move with it" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: arriving, date: @day_two, opening: 500, closing: 550, market_flow: 50

    returns = daily_returns(account_ids: [ @account.id, arriving.id ])

    assert_in_delta 0.0, returns.returns.to_h.fetch(@day_two).to_f, 0.000001
    assert_equal BigDecimal("550"), returns.rows.last.composition_flow
    assert_equal BigDecimal("0"), returns.rows.last.market
    assert_equal BigDecimal("0"), returns.rows.last.unexplained
  end

  # The twin of "an account whose first balance row is the period's first day
  # is not an arrival", opening with nothing held.
  test "a first row on the period's first day opening with nothing held opens at its close" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_100, market_flow: 100
    lay_balance account: @account, date: @day_two, opening: 1_100, closing: 1_100, start_non_cash: 100

    returns = daily_returns

    assert_equal BigDecimal("1100"), returns.rows.first.value_open
    assert_in_delta 0.0, returns.returns.first.last.to_f, 0.000001
    assert_equal [ BigDecimal("0"), BigDecimal("0") ], returns.rows.map(&:composition_flow)
  end

  # A journal on an arrival's first row is in its net_market_flows and already
  # an external flow, so it is not also an arrival.
  test "a journal on an arrival's first row is a flow once, not an arrival as well" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: arriving, date: @day_two, opening: 0, closing: 500, market_flow: 500
    security_journal account: arriving, date: @day_two, qty: 5, price: 100

    returns = daily_returns(account_ids: [ @account.id, arriving.id ])
    arrival_day = returns.rows.last

    assert_in_delta 0.0, returns.returns.to_h.fetch(@day_two).to_f, 0.000001
    assert_equal BigDecimal("500"), arrival_day.external_flow
    assert_equal BigDecimal("0"), arrival_day.composition_flow
    assert_equal BigDecimal("0"), arrival_day.market
    assert_equal BigDecimal("0"), arrival_day.unexplained
  end

  test "a journal on a first row on the period's first day does not open the period as well" do
    lay_balance account: @account, date: @day_one, opening: 0, closing: 500, market_flow: 500
    lay_balance account: @account, date: @day_two, opening: 500, closing: 500, start_non_cash: 500
    security_journal account: @account, date: @day_one, qty: 5, price: 100

    first = daily_returns.rows.first

    assert_equal BigDecimal("0"), first.value_open
    assert_equal BigDecimal("500"), first.external_flow
    assert_equal BigDecimal("0"), first.market
    assert_in_delta 0.0, daily_returns.returns.first.last.to_f, 0.000001
  end

  # A position moved from one selected account into another's first row is no
  # flow, so neither is it an arrival: the source's drop stays in market
  # against it, and the day is flat.
  test "an internal journal on an arrival's first row does not arrive" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 500, closing: 500, start_non_cash: 500
    lay_balance account: @account, date: @day_two, opening: 500, closing: 0, market_flow: -500, start_non_cash: 500
    lay_balance account: arriving, date: @day_two, opening: 0, closing: 500, market_flow: 500
    security_journal account: @account, date: @day_two, qty: -5, price: 100
    security_journal account: arriving, date: @day_two, qty: 5, price: 100

    returns = daily_returns(account_ids: [ @account.id, arriving.id ])
    arrival_day = returns.rows.last

    assert_equal BigDecimal("0"), arrival_day.external_flow
    assert_equal BigDecimal("0"), arrival_day.composition_flow
    assert_equal BigDecimal("0"), arrival_day.unexplained
    assert_in_delta 0.0, returns.returns.to_h.fetch(@day_two).to_f, 0.000001
  end

  # A buy on an arrival's first row, which opens with 1,000 of cash and
  # nothing held: 10 units at 100 with a commission of 10, closing at 105.
  # The balance books 1,050 - 1,010 = 40 as market. Units bought that day are
  # not positions arriving, so the gain is a return and the commission a fee.
  #
  #   day two: value_open 1,000, arrival 1,000, value_close 1,000 + 1,040
  #   r = 2,040 / 2,000 - 1 = 0.02
  test "a buy on an arrival's first row keeps its gain and its commission" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    arriving.entries.create!(
      name: "Buy", date: @day_two, amount: 1_010, currency: "USD",
      entryable: Trade.new(security: security_under_test, qty: 10, price: 100, fee: 10, currency: "USD",
                           investment_activity_label: "Buy")
    )
    holding_snapshot account: arriving, date: @day_two, qty: 10, price: 105, cost_basis: nil
    lay_balance account: arriving, date: @day_two, opening: 1_000, closing: 1_040, market_flow: 40, bought: 1_010

    returns = daily_returns(account_ids: [ @account.id, arriving.id ])
    arrival_day = returns.rows.last

    assert_equal BigDecimal("1000"), arrival_day.composition_flow
    assert_equal BigDecimal("10"), arrival_day.fees
    assert_equal BigDecimal("50"), arrival_day.market
    assert_equal BigDecimal("0"), arrival_day.unexplained
    assert_in_delta 0.02, returns.returns.to_h.fetch(@day_two).to_f, 0.000001
  end

  # The positions an arrival brings are what the net contributions line adds,
  # so a missing rate for them leaves that line short, as one for its opening
  # cash does.
  test "an arrival's first priced positions with no rate make contributions incomplete" do
    arriving = create_portfolio_account(family: @family, currency: "EUR")
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: arriving, date: @day_two, opening: 0, closing: 500, market_flow: 500

    assert daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last.contribution_rate_missing
  end

  # A buy does not make an arrival's first row a return. It opens holding 500
  # units it did not buy that day, buys 1 at 100 and closes at 110: 501 x 110
  # = 55,110, booked as 55,010 of market. The 500 units held at the open, at
  # the day's price, arrive (55,000); the bought unit's 10 is a return.
  #
  #   day two: value_open 1,000, arrival 100 + 55,000, value_close 1,000 + 55,110
  #   r = 56,110 / 56,100 - 1
  test "positions held at an arrival's first row open arrive beside a buy that day" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    buy_trade account: arriving, date: @day_two, qty: 1, price: 100
    holding_snapshot account: arriving, date: @day_two, qty: 501, price: 110, cost_basis: nil
    lay_balance account: arriving, date: @day_two, opening: 100, closing: 55_110, market_flow: 55_010, bought: 100

    returns = daily_returns(account_ids: [ @account.id, arriving.id ])
    arrival_day = returns.rows.last

    assert_equal BigDecimal("55100"), arrival_day.composition_flow
    assert_equal BigDecimal("10"), arrival_day.market
    assert_equal BigDecimal("0"), arrival_day.unexplained
    assert_in_delta (BigDecimal("56110") / BigDecimal("56100") - 1).to_f,
                    returns.returns.to_h.fetch(@day_two).to_f, 0.000001
  end

  # The sale twin: 10 units held at the open, 4 sold at 100, closing at 100.
  # The balance books 600 held + 400 sold = 1,000 of market. All 10 units were
  # held at the open, so all 1,000 arrives and the day is flat.
  test "positions held at an arrival's first row open arrive beside a sale that day" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    sell_trade account: arriving, date: @day_two, qty: 4, price: 100
    holding_snapshot account: arriving, date: @day_two, qty: 6, price: 100, cost_basis: nil
    lay_balance account: arriving, date: @day_two, opening: 0, closing: 1_000, market_flow: 1_000, sold: 400

    returns = daily_returns(account_ids: [ @account.id, arriving.id ])
    arrival_day = returns.rows.last

    assert_equal BigDecimal("1000"), arrival_day.composition_flow
    assert_equal BigDecimal("0"), arrival_day.market
    assert_equal BigDecimal("0"), arrival_day.unexplained
    assert_in_delta 0.0, returns.returns.to_h.fetch(@day_two).to_f, 0.000001
  end

  # A position moved in from another selected account, priced in a currency
  # with no rate into the account's: its units cannot be valued, so neither can
  # what the row held at its open, and the arrival may carry the moved units.
  test "an internal journal on an arrival's first row with no rate makes contributions incomplete" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 500, closing: 500, start_non_cash: 500
    lay_balance account: @account, date: @day_two, opening: 500, closing: 0, market_flow: -500, start_non_cash: 500
    lay_balance account: arriving, date: @day_two, opening: 0, closing: 500, market_flow: 500
    security_journal account: @account, date: @day_two, qty: -5, price: 100, currency: "EUR"
    security_journal account: arriving, date: @day_two, qty: 5, price: 100, currency: "EUR"

    assert daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last.contribution_rate_missing
  end

  # A sale of a whole opening position leaves no holdings row to price the
  # sold units from, so they are valued at the trade's own price: 10 held at
  # the open, all 10 sold at 100. The balance books the 1,000 of proceeds as
  # market; all of it was held at the open, so it arrives and the day is flat.
  test "a sale of a whole opening position on an arrival's first row is not a gain" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    sell_trade account: arriving, date: @day_two, qty: 10, price: 100
    lay_balance account: arriving, date: @day_two, opening: 0, closing: 1_000, market_flow: 1_000, sold: 1_000

    returns = daily_returns(account_ids: [ @account.id, arriving.id ])
    arrival_day = returns.rows.last

    assert_equal BigDecimal("1000"), arrival_day.composition_flow
    assert_equal BigDecimal("0"), arrival_day.market
    assert_in_delta 0.0, returns.returns.to_h.fetch(@day_two).to_f, 0.000001
  end

  # A bought unit priced in a currency with no rate into the account's: what
  # the row held at its open is unknown, so the day's figures are short too.
  test "a traded unit with no rate on an arrival's first row marks the day's rate missing" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    buy_trade account: arriving, date: @day_two, qty: 1, price: 100
    arriving.holdings.create!(security: security_under_test, date: @day_two, qty: 501, price: 110,
                              amount: 55_110, currency: "EUR")
    lay_balance account: arriving, date: @day_two, opening: 100, closing: 55_110, market_flow: 55_010, bought: 100

    assert daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last.rate_missing
  end

  # A buy with no holdings row that day is in neither the close's holdings
  # nor the traded units, so it leaves the 500 units held at the open whole:
  # 55,000 arrives, and the unpriced unit's 100 is the balance's loss.
  test "a buy with no holdings row on an arrival's first row leaves its opening positions whole" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    unpriced = Security.create!(ticker: "UNP#{SecureRandom.hex(4)}", name: "Unpriced")
    arriving.entries.create!(
      name: "Buy", date: @day_two, amount: 100, currency: "USD",
      entryable: Trade.new(security: unpriced, qty: 1, price: 100, currency: "USD", investment_activity_label: "Buy")
    )
    holding_snapshot account: arriving, date: @day_two, qty: 500, price: 110, cost_basis: nil
    lay_balance account: arriving, date: @day_two, opening: 100, closing: 55_000, market_flow: 54_900, bought: 100

    arrival_day = daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last

    assert_equal BigDecimal("55100"), arrival_day.composition_flow
    assert_equal BigDecimal("-100"), arrival_day.market
  end

  # A buy with no holdings row is not read for the opening, so its missing
  # rate leaves the opening known.
  test "a buy with no holdings row and no rate on an arrival's first row leaves contributions complete" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    buy_trade account: arriving, date: @day_two, qty: 1, price: 100, currency: "EUR"
    lay_balance account: arriving, date: @day_two, opening: 100, closing: 100

    refute daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last.contribution_rate_missing
  end

  # The sold units of a position with no holdings row are valued in the
  # trade's own currency; with no rate from it, the opening is unknown.
  test "a sale with no holdings row and no rate on an arrival's first row makes contributions incomplete" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    sell_trade account: arriving, date: @day_two, qty: 10, price: 100, currency: "EUR"
    lay_balance account: arriving, date: @day_two, opening: 0, closing: 1_000, market_flow: 1_000, sold: 1_000

    assert daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last.contribution_rate_missing
  end

  # A position bought and sold on the first row with no holdings row left:
  # nothing was held at the open, so nothing arrives but the cash, and the
  # round trip's 100 is a return, not the 1,100 its sale alone would open.
  test "a round trip with no holdings row on an arrival's first row opens nothing" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    buy_trade account: arriving, date: @day_two, qty: 10, price: 100
    sell_trade account: arriving, date: @day_two, qty: 10, price: 110
    lay_balance account: arriving, date: @day_two, opening: 1_000, closing: 1_100, market_flow: 100, bought: 1_000, sold: 1_100

    arrival_day = daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last

    assert_equal BigDecimal("1000"), arrival_day.composition_flow
    assert_equal BigDecimal("100"), arrival_day.market
  end

  # 10 held at the open, 5 bought at 100, all 15 sold at 110: the day's net
  # sale is the 10 held, which arrive at the sale price (1,100), and the bought
  # units' 50 is a return; the 15 units sold would open 1,650.
  test "a partial round trip with no holdings row on an arrival's first row opens the net units sold" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    buy_trade account: arriving, date: @day_two, qty: 5, price: 100
    sell_trade account: arriving, date: @day_two, qty: 15, price: 110
    lay_balance account: arriving, date: @day_two, opening: 500, closing: 1_650, market_flow: 1_150, bought: 500, sold: 1_650

    arrival_day = daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last

    assert_equal BigDecimal("1600"), arrival_day.composition_flow
    assert_equal BigDecimal("50"), arrival_day.market
  end

  # More bought than sold of a security with no holdings row: nothing was
  # sold on net, so nothing opens.
  test "a sale beside a larger buy with no holdings row on an arrival's first row opens nothing" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    buy_trade account: arriving, date: @day_two, qty: 10, price: 100
    sell_trade account: arriving, date: @day_two, qty: 5, price: 110
    lay_balance account: arriving, date: @day_two, opening: 1_000, closing: 550, market_flow: -450, bought: 1_000, sold: 550

    arrival_day = daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last

    assert_equal BigDecimal("1000"), arrival_day.composition_flow
    assert_equal BigDecimal("-450"), arrival_day.market
  end

  # The sale nets only against its own security: 10 held at the open and sold,
  # beside a buy of another security with no holdings row. The 10 arrive.
  test "a sale with no holdings row on an arrival's first row nets against its own security only" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    sell_trade account: arriving, date: @day_two, qty: 10, price: 100
    unpriced = Security.create!(ticker: "UNP#{SecureRandom.hex(4)}", name: "Unpriced")
    arriving.entries.create!(
      name: "Buy", date: @day_two, amount: 1_000, currency: "USD",
      entryable: Trade.new(security: unpriced, qty: 10, price: 100, currency: "USD", investment_activity_label: "Buy")
    )
    lay_balance account: arriving, date: @day_two, opening: 1_000, closing: 1_000, bought: 1_000, sold: 1_000

    arrival_day = daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last

    assert_equal BigDecimal("2000"), arrival_day.composition_flow
    assert_equal BigDecimal("-1000"), arrival_day.market
  end

  # A round trip that nets to nothing opens no units, so a missing rate for its
  # sale leaves the opening known.
  test "a round trip with no holdings row and no rate on an arrival's first row leaves contributions complete" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    buy_trade account: arriving, date: @day_two, qty: 10, price: 100, currency: "EUR"
    sell_trade account: arriving, date: @day_two, qty: 10, price: 110, currency: "EUR"
    lay_balance account: arriving, date: @day_two, opening: 1_000, closing: 1_000

    refute daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last.contribution_rate_missing
  end

  # The positions a first row opened holding are valued from its holdings, so
  # a sync that valued them at 1:1 leaves the contribution they make unknown.
  test "an arrival's opening valued at parity makes contributions incomplete" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: arriving, date: @day_two, opening: 0, closing: 500, market_flow: 500,
                holdings_valued_at_parity: true

    assert daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last.contribution_rate_missing
  end

  test "an arrival's opening valued at its rate leaves contributions complete" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: arriving, date: @day_two, opening: 0, closing: 500, market_flow: 500

    refute daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last.contribution_rate_missing
  end

  # Parity on another account's row is that account's rate, not the opening's.
  test "parity on an account that is not opening leaves an opening's contributions complete" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000, holdings_valued_at_parity: true
    lay_balance account: arriving, date: @day_two, opening: 0, closing: 500, market_flow: 500

    row = daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last

    assert row.rate_missing
    refute row.contribution_rate_missing
  end

  # A journal priced at zero moves nothing at any rate, so a missing rate for
  # its units leaves what the row opened holding known.
  test "a zero-priced journal on an arrival's first row with no rate leaves the opening complete" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: arriving, date: @day_two, opening: 0, closing: 500, market_flow: 500
    security_journal account: arriving, date: @day_two, qty: 5, price: 0, currency: "EUR"

    refute daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last.contribution_rate_missing
  end

  # 10 held at an arrival's open: 5 sold at 110 and 5 journalled to a
  # selected account at price 0, with no holdings row left that day. The
  # journalled units count in the day's net sale but add no value, so what
  # opened is short of them, and nothing else marks it: the journal is
  # internal, so its own flow is no contribution.
  test "an internal zero-priced journal out with no holdings row on an arrival's first row makes contributions incomplete" do
    arriving = create_portfolio_account(family: @family)
    journal_into_held_account(qty: 5)
    sell_trade account: arriving, date: @day_two, qty: 5, price: 110
    security_journal account: arriving, date: @day_two, qty: -5
    lay_balance account: arriving, date: @day_two, opening: 0, closing: 550, market_flow: 550, sold: 550

    assert daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last.contribution_journal_unpriced
  end

  # The row Holding::ForwardCalculator writes when the journal's zero is the
  # day's only price: the emptied position at qty 0, priced at 0. The sale and
  # the journal are both valued at it.
  test "an internal zero-priced journal out with a holdings row at price 0 on an arrival's first row makes contributions incomplete" do
    arriving = create_portfolio_account(family: @family)
    journal_into_held_account(qty: 5)
    sell_trade account: arriving, date: @day_two, qty: 5, price: 110
    security_journal account: arriving, date: @day_two, qty: -5, price: 0
    lay_balance account: arriving, date: @day_two, opening: 0, closing: 550, market_flow: 550, sold: 550

    assert daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last.contribution_journal_unpriced
  end

  test "an internal zero-priced journal out of a whole position at price 0 on an arrival's first row makes contributions incomplete" do
    arriving = create_portfolio_account(family: @family)
    journal_into_held_account(qty: 10)
    security_journal account: arriving, date: @day_two, qty: -10, price: 0
    lay_balance account: arriving, date: @day_two, opening: 0, closing: 0

    assert daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last.contribution_journal_unpriced
  end

  test "an internal journal out priced by its holdings row on an arrival's first row leaves contributions complete" do
    arriving = create_portfolio_account(family: @family)
    journal_into_held_account(qty: 5)
    sell_trade account: arriving, date: @day_two, qty: 5, price: 110
    security_journal account: arriving, date: @day_two, qty: -5, price: 110
    lay_balance account: arriving, date: @day_two, opening: 0, closing: 550, market_flow: 550, sold: 550

    refute daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last.contribution_journal_unpriced
  end

  test "an internal journal out priced on the trade on an arrival's first row leaves contributions complete" do
    arriving = create_portfolio_account(family: @family)
    journal_into_held_account(qty: 5)
    sell_trade account: arriving, date: @day_two, qty: 5, price: 110
    arriving.entries.create!(
      name: "Journal", date: @day_two, amount: 0, currency: "USD",
      entryable: Trade.new(security: security_under_test, qty: -5, price: 110, currency: "USD",
                           investment_activity_label: "Transfer")
    )
    lay_balance account: arriving, date: @day_two, opening: 0, closing: 550, market_flow: 550, sold: 550

    refute daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last.contribution_journal_unpriced
  end

  # The row's zero values the journal, not the trade's price.
  test "an internal journal out priced on the trade with a holdings row at price 0 on an arrival's first row makes contributions incomplete" do
    arriving = create_portfolio_account(family: @family)
    journal_into_held_account(qty: 5)
    sell_trade account: arriving, date: @day_two, qty: 5, price: 110
    arriving.entries.create!(
      name: "Journal", date: @day_two, amount: 0, currency: "USD",
      entryable: Trade.new(security: security_under_test, qty: -5, price: 110, currency: "USD",
                           investment_activity_label: "Transfer")
    )
    arriving.holdings.create!(security: security_under_test, date: @day_two, qty: 0, price: 0, amount: 0, currency: "USD")
    lay_balance account: arriving, date: @day_two, opening: 0, closing: 550, market_flow: 550, sold: 550

    assert daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last.contribution_journal_unpriced
  end

  # More bought than journalled out: nothing left on net, so nothing opened.
  test "an internal zero-priced journal out beside a larger buy on an arrival's first row leaves contributions complete" do
    arriving = create_portfolio_account(family: @family)
    journal_into_held_account(qty: 5)
    buy_trade account: arriving, date: @day_two, qty: 10, price: 100
    security_journal account: arriving, date: @day_two, qty: -5
    lay_balance account: arriving, date: @day_two, opening: 1_000, closing: 0, market_flow: -1_000, bought: 1_000

    refute daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last.contribution_journal_unpriced
  end

  test "an internal zero-priced journal in on an arrival's first row leaves contributions complete" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000, start_non_cash: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 450, market_flow: -550, start_non_cash: 1_000
    security_journal account: @account, date: @day_two, qty: -5, price: 110
    security_journal account: arriving, date: @day_two, qty: 5, price: 0
    lay_balance account: arriving, date: @day_two, opening: 0, closing: 0

    refute daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last.contribution_journal_unpriced
  end

  # A sale at price 0 is no journal: it keeps its own price.
  test "a zero-priced sale with no holdings row on an arrival's first row leaves contributions complete" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    sell_trade account: arriving, date: @day_two, qty: 5, price: 0
    lay_balance account: arriving, date: @day_two, opening: 0, closing: 0

    refute daily_returns(account_ids: [ @account.id, arriving.id ]).rows.last.contribution_journal_unpriced
  end

  # A journal from outside, unpriced on its own day, carried to the first row
  # it is priced on, which is the arrival's first row: it is an external flow
  # there (carried_journals_by_date), so it is not also an arrival.
  test "a journal carried to an arrival's first row is a flow once, not an arrival as well" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    security_journal account: arriving, date: @day_one, qty: 5
    holding_snapshot account: arriving, date: @day_two, qty: 5, price: 100, cost_basis: nil
    lay_balance account: arriving, date: @day_two, opening: 0, closing: 500, market_flow: 500

    returns = daily_returns(account_ids: [ @account.id, arriving.id ])
    arrival_day = returns.rows.last

    assert_equal BigDecimal("500"), arrival_day.external_flow
    assert_equal BigDecimal("0"), arrival_day.composition_flow
    assert_equal BigDecimal("0"), arrival_day.market
    assert_equal BigDecimal("0"), arrival_day.unexplained
    assert_in_delta 0.0, returns.returns.to_h.fetch(@day_two).to_f, 0.000001
  end

  # On the period's first day the positions open the period (value_open),
  # which is where the net contributions line starts, so a missing rate for
  # them leaves that line short there too.
  test "positions held at a first row's open on the period's first day with no rate make contributions incomplete" do
    eur = create_portfolio_account(family: @family, currency: "EUR")
    lay_balance account: eur, date: @day_one, opening: 0, closing: 500, market_flow: 500
    lay_balance account: eur, date: @day_two, opening: 500, closing: 500, start_non_cash: 500

    assert daily_returns(account_ids: [ eur.id ]).rows.first.contribution_rate_missing
  end

  # Regression for the other half of the same rule. The composition signal was
  # a COUNT of in-window accounts, which falls when ANY account passes its
  # cut-off -- including one that never held anything. A broker connected, never
  # funded and later disabled therefore suppressed a real day for every other
  # account in the portfolio, and #chain multiplied that day in as a zero.
  #
  # Nothing left the scope, so nothing is suppressed: the signal is now the
  # VALUE that departed, measured by departures_by_date, not a headcount.
  test "an empty account reaching its cut off leaves a performing account's day intact" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_100, market_flow: 100

    never_funded = create_portfolio_account(family: @family)

    returns = Portfolio::DailyReturns.new(
      account_ids: [ @account.id, never_funded.id ],
      currency: @family.currency,
      period: Period.custom(start_date: @day_one, end_date: @day_two),
      active_until_dates: { never_funded.id => @day_one }
    )

    closing_day = returns.rows.last

    assert_not closing_day.suppressed,
               "an account that held nothing took nothing with it when it closed"
    assert_in_delta 0.10, returns.returns.to_h.fetch(@day_two).to_f, 0.000001,
                    "the performing account's day survives the other one's cut-off"
  end

  # Regression: an empty foreign-currency account contributes nothing to any
  # figure, so it must not blank the portfolio. The flag was previously raised
  # for any in-scope account whose currency lacked a rate, whether or not it
  # held a balance, so adding an unsynced account suppressed every ratio for
  # every other account too.
  test "an unsynced foreign account holding no balance does not flag a missing rate" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_100, market_flow: 100
    empty_gbp = create_portfolio_account(family: @family, currency: "GBP")

    returns = daily_returns(account_ids: [ @account.id, empty_gbp.id ])

    refute returns.rate_missing?, "an account with no balances cannot be missing a conversion"
    assert_in_delta 0.10, returns.returns.last.last.to_f, 0.000001
  end

  # The same rule one step on: an account that HAS balance rows, every one of
  # them zero, holds nothing either. A zero opening anchor written for an
  # account the user has added but not funded is exactly this, and a zero
  # converts to zero at any rate, so there is no conversion to be missing.
  test "a foreign account whose balance rows are all zero does not flag a missing rate" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_100, market_flow: 100
    zero_gbp = create_portfolio_account(family: @family, currency: "GBP")
    lay_balance account: zero_gbp, date: @day_one, opening: 0, closing: 0
    lay_balance account: zero_gbp, date: @day_two, opening: 0, closing: 0

    returns = daily_returns(account_ids: [ @account.id, zero_gbp.id ])

    refute returns.rate_missing?, "a balance of zero needs no rate to be converted"
    assert_in_delta 0.10, returns.returns.last.last.to_f, 0.000001
  end

  # The control, and the half of the check the closing balance cannot see:
  # an account that OPENED the period holding 50 and withdrew all of it ends
  # every day at zero, yet value_open reads its 50 on the first day and needs
  # the rate to convert it. So the check is about the amounts, not the rows.
  test "a foreign account that opened the period holding a balance still flags a missing rate" do
    gbp = create_portfolio_account(family: @family, currency: "GBP")
    lay_balance account: gbp, date: @day_one, opening: 50, closing: 0, cash_flow: -50
    lay_balance account: gbp, date: @day_two, opening: 0, closing: 0

    assert daily_returns(account_ids: [ gbp.id ]).rate_missing?,
           "an opening balance of 50 GBP has to be converted"
  end

  # The carried-forward half of the same check. A row from before the period
  # opens the period at its END balance, so its historical start_balance is
  # never converted. An account that withdrew everything before the period
  # holds nothing in it and needs no rate.
  test "a carried forward row that closed to zero does not flag a missing rate" do
    gbp = create_portfolio_account(family: @family, currency: "GBP")
    lay_balance account: gbp, date: @day_one - 1.day, opening: 50, closing: 0, cash_flow: -50

    returns = daily_returns(account_ids: [ gbp.id ])

    refute returns.rate_missing?, "a closing balance of zero needs no rate"
    assert_equal BigDecimal("0"), returns.rows.first.value_open
  end

  # A day can open and close at zero while its components cancel: a market
  # move against a withdrawal, or an adjustment against a deposit. None of
  # them converts without a rate, so they drop out of the drivers, and the day
  # still has to say it was short of one.
  test "a zero balance day with offsetting components flags a missing rate" do
    gbp = create_portfolio_account(family: @family, currency: "GBP")
    lay_balance account: gbp, date: @day_one, opening: 0, closing: 0
    lay_balance account: gbp, date: @day_two, opening: 0, closing: 0, market_flow: 100, cash_flow: -100

    assert daily_returns(account_ids: [ gbp.id ]).rate_missing?,
           "a market move of 100 GBP has to be converted, whatever the balance closed at"

    adjusted = create_portfolio_account(family: @family, currency: "GBP")
    lay_balance account: adjusted, date: @day_one, opening: 0, closing: 0
    lay_balance account: adjusted, date: @day_two, opening: 0, closing: 0, cash_flow: 100, revaluation: -100

    assert daily_returns(account_ids: [ adjusted.id ]).rate_missing?,
           "so does an adjustment, with no market move beside it"
  end

  # Balance::SyncCache drops an entry it cannot convert, but the holdings
  # calculator still applies a trade's units, so an unconvertible buy leaves
  # the units in the balance with no cash paid for them, and the day reads as
  # a market gain of the whole purchase. An internal entry is no flow, yet its
  # missing rate breaks the day all the same. A pending one was never applied,
  # so it is not short of anything.
  test "an internal trade the balance could not convert flags a missing rate" do
    lay_balance account: @account, date: @day_one, opening: 10_000, closing: 10_000
    lay_balance account: @account, date: @day_two, opening: 10_000, closing: 10_000
    @account.entries.create!(
      name: "Pending", date: @day_two, amount: 40, currency: "EUR",
      entryable: Transaction.new(kind: "standard", extra: { "simplefin" => { "pending" => true } })
    )

    buy_trade account: @account, date: @day_one, qty: 10, price: 50

    refute daily_returns.rate_missing?, "a convertible buy, and a pending entry in the same currency, are not flagged"

    buy_trade account: @account, date: @day_two, qty: 100, price: 50, currency: "EUR"

    assert daily_returns.rate_missing?
  end

  # A sync that valued a holding at 1:1 for want of a rate marks the balance.
  # The account and the family are both USD, so the account-level check has
  # nothing to convert. The value stays wrong until a sync recomputes it, so
  # a rate stored since does not clear the day.
  test "a balance built from a holding valued at 1:1 flags its own day only" do
    day_three = @day_two + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000, holdings_valued_at_parity: true
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_000

    rows = daily_returns(end_date: day_three).rows

    assert_equal [ false, true, false ], rows.map(&:rate_missing)

    set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.1
    assert_equal [ false, true, false ], daily_returns(end_date: day_three).rows.map(&:rate_missing),
                 "the stored value is still the 1:1 one"
  end

  # The period's first day opens at the previous day's close, from a row
  # before the period; later days open at the previous row's close, which
  # flagged its own day already.
  test "a first day opening from a balance valued at 1:1 is flagged" do
    lay_balance account: @account, date: @day_one - 1.day, opening: 1_000, closing: 1_000, holdings_valued_at_parity: true
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000

    assert_equal [ true, false ], daily_returns.rows.map(&:rate_missing)

    assert_equal [ false ], daily_returns(start_date: @day_two).rows.map(&:rate_missing),
                 "a day opening from an ordinary row is not"
  end

  test "a balance valued at 1:1 carried forward over a gap flags every day it carries" do
    lay_balance account: @account, date: @day_one - 1.day, opening: 1_000, closing: 1_000, holdings_valued_at_parity: true

    assert_equal [ true, true ], daily_returns.rows.map(&:rate_missing)
  end

  # The value an account carries out of the scope is its cut-off row's close.
  # Here that row is from before the period, so no row in the period carries
  # the mark: the departure has to.
  test "a departure valued from a balance at 1:1 is flagged" do
    staying = create_portfolio_account(family: @family)
    leaving = create_portfolio_account(family: @family)
    [ @day_one - 1.day, @day_one, @day_two ].each { |date| lay_balance account: staying, date: date, opening: 1_000, closing: 1_000 }
    lay_balance account: leaving, date: @day_one - 1.day, opening: 500, closing: 500, holdings_valued_at_parity: true

    returns = Portfolio::DailyReturns.new(
      account_ids: [ staying.id, leaving.id ], currency: @family.currency,
      period: Period.custom(start_date: @day_one + 1.day, end_date: @day_two + 1.day),
      active_until_dates: { leaving.id => @day_two }
    )
    lay_balance account: staying, date: @day_two + 1.day, opening: 1_000, closing: 1_000

    assert_equal [ true, true ], returns.rows.map(&:rate_missing), "in scope on the first day, departing on the second"

    lay_balance account: leaving, date: @day_two, opening: 500, closing: 500
    fresh = Portfolio::DailyReturns.new(
      account_ids: [ staying.id, leaving.id ], currency: @family.currency,
      period: Period.custom(start_date: @day_one + 1.day, end_date: @day_two + 1.day),
      active_until_dates: { leaving.id => @day_two }
    )
    assert_equal [ true, false ], fresh.rows.map(&:rate_missing), "a cut-off row of its own departs clean"
  end

  # Balance::SyncCache applies nothing dated after today, so a scheduled
  # deposit has not moved the balance the series carries forward. Counted as a
  # flow it joined the denominator alone, and a flat day read as a loss.
  test "a scheduled entry after today is not a flow" do
    travel_to @day_one do
      lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_100, cash_flow: 100
      deposit account: @account, date: @day_one, amount: 100
      deposit account: @account, date: @day_two, amount: 100

      series = daily_returns
      first, second = series.rows

      assert_equal BigDecimal("100"), first.external_flow, "an entry dated today is applied, so it is a flow"
      assert_equal @day_two, second.date
      assert_equal BigDecimal("1100"), second.value_close, "precondition: the balance carries forward unchanged"
      assert_equal BigDecimal("0"), second.external_flow
      assert_in_delta 0.0, series.returns.last.last.to_f, 0.000001
    end
  end

  # Regression: components used to be read from the carried-forward balance row,
  # so a day with no row of its own re-reported the previous day's market flow.
  # Over a gap that multiplied the market driver by the gap's length.
  test "a carried forward balance does not repeat its market flow on later days" do
    day_three = @day_two + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_100, market_flow: 100, start_non_cash: 1_000
    # No rows for day two or day three: the balance is carried forward.

    rows = daily_returns(end_date: day_three).rows

    assert_equal BigDecimal("100"), rows.first.market
    assert_equal BigDecimal("0"), rows.second.market, "the gap must not re-earn day one's gain"
    assert_equal BigDecimal("0"), rows.third.market
  end

  # A missing rate on a flow. The account is in the family's currency and its balances
  # convert, but the deposit was recorded in euros and no EUR rate exists.
  # Converting it at parity would put 500 into the denominator as 500 dollars.
  test "a foreign currency flow with no rate is flagged rather than converted at parity" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_500, cash_flow: 500
    deposit account: @account, date: @day_two, amount: 500, currency: "EUR"

    returns = daily_returns

    assert returns.rate_missing?, "an unconvertible flow must be flagged"
    refute_equal BigDecimal("500"), returns.rows.last.external_flow,
                 "the flow must not be converted at parity"
  end

  # A foreign entry moves the balance by what Balance::SyncCache converted it
  # to: the ACCOUNT's currency, on the entry's own date. The flow has to be that
  # same amount, or the gap shows up as a return. Here a 500 EUR deposit lands
  # in a USD account as 600 (the day's 1.2), and that 600 is the flow. Taken
  # straight to the family currency at the previous day's 1.1 it read 550,
  # and the other 50 became a phantom gain.
  test "a foreign currency flow converts into the account's currency on its own date" do
    set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.1
    set_rate from: "EUR", to: "USD", date: @day_two, rate: 1.2
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_600, cash_flow: 600
    deposit account: @account, date: @day_two, amount: 500, currency: "EUR"

    second = daily_returns.rows.last

    assert_equal BigDecimal("600"), second.external_flow
    assert_equal BigDecimal("0"), second.unexplained
    assert_in_delta 0.0, daily_returns.returns.last.last.to_f, 0.000001
  end

  # The second leg: once in the account's currency, the flow joins the opening
  # capital, which is valued at the previous day's rate, so it converts to the
  # family currency at that rate. A GBP account takes a 500 EUR deposit as 400
  # GBP (EUR->GBP 0.8 that day), and 400 GBP at the previous day's 1.25 is 500.
  # Day two's own rate is 1.5, so a same-day conversion would read 600.
  test "a converted flow then reaches the family currency at the previous day's rate" do
    gbp = create_portfolio_account(family: @family, currency: "GBP")
    set_rate from: "EUR", to: "GBP", date: @day_two, rate: 0.8
    set_rate from: "GBP", to: "USD", date: @day_one, rate: 1.25
    set_rate from: "GBP", to: "USD", date: @day_two, rate: 1.5
    lay_balance account: gbp, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: gbp, date: @day_two, opening: 1_000, closing: 1_400, cash_flow: 400
    deposit account: gbp, date: @day_two, amount: 500, currency: "EUR"

    second = daily_returns(account_ids: [ gbp.id ]).rows.last

    assert_equal BigDecimal("500"), second.external_flow
    assert_equal BigDecimal("0"), second.unexplained
  end

  # Balance::SyncCache converts an entry through ExchangeRate.find_or_fetch_rate:
  # the entry's own date, else the nearest stored rate up to five days back,
  # else the provider. Anything older, or only a later rate, and the entry is
  # dropped from the balance. The flow has to be found the same way, or a
  # deposit the balance never applied joins the denominator and the day reads
  # as a loss of the whole deposit. Here the only EUR rate is six days old and
  # there is no provider in test, so the balance did not move.
  test "a foreign flow whose only rate is more than five days old is flagged, as the balance dropped it" do
    set_rate from: "EUR", to: "USD", date: @day_two - 6.days, rate: 1.1
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    deposit account: @account, date: @day_two, amount: 500, currency: "EUR"

    returns = daily_returns

    assert returns.rate_missing?, "the balance could not convert the deposit, so neither can the flow"
    assert_equal BigDecimal("0"), returns.rows.last.external_flow
  end

  # The other side of the window: five days back is still a rate to SyncCache,
  # so the deposit moved the balance and is the flow.
  test "a foreign flow converts at a rate up to five days old, as the balance did" do
    set_rate from: "EUR", to: "USD", date: @day_two - 5.days, rate: 1.1
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_550, cash_flow: 550
    deposit account: @account, date: @day_two, amount: 500, currency: "EUR"

    returns = daily_returns

    refute returns.rate_missing?
    assert_equal BigDecimal("550"), returns.rows.last.external_flow
    assert_equal BigDecimal("0"), returns.rows.last.unexplained
  end

  # SyncCache never carries a rate back, so a deposit dated before the pair's
  # first stored rate was dropped from the balance too.
  test "a foreign flow with only a later rate is flagged, as the balance cannot carry a rate back" do
    set_rate from: "EUR", to: "USD", date: @day_two + 1.day, rate: 1.1
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    deposit account: @account, date: @day_two, amount: 500, currency: "EUR"

    returns = daily_returns

    assert returns.rate_missing?
    assert_equal BigDecimal("0"), returns.rows.last.external_flow
  end

  # The rate arriving after the balance dropped the deposit: the flow finds it
  # at once, so the balance has to be rebuilt with the deposit or the day reads
  # as a loss of the whole flow. ExchangeRate::BalanceRefresh does that.
  test "a rate stored after the balance dropped a foreign deposit leaves the day flat" do
    @account.set_opening_anchor_balance(balance: 1_000, date: @day_one)
    deposit account: @account, date: @day_two, amount: 100, currency: "EUR"
    perform_enqueued_jobs # the anchor's own sync, before the rate exists
    assert_equal BigDecimal("1000"), @account.balances.find_by!(date: @day_two).end_balance,
                 "precondition: the balance dropped the deposit it had no rate for"

    set_rate from: "EUR", to: "USD", date: @day_two, rate: 1.1
    perform_enqueued_jobs do
      ExchangeRate::BalanceRefresh.schedule([ { from: "EUR", to: "USD", date: @day_two, stored_at: Time.current } ])
    end

    second = daily_returns.rows.last

    assert_equal BigDecimal("110"), second.external_flow
    assert_equal second.change, second.external_flow, "the balance moved by the flow and nothing else"
    assert_in_delta 0.0, daily_returns.returns.to_h.fetch(@day_two).to_f, 0.000001
  end

  # An entry can carry its own rate (extra["exchange_rate"]), which
  # Balance::SyncCache prefers to the table's. The flow must use it too.
  test "a flow carrying its own exchange rate converts at that rate" do
    set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.1
    set_rate from: "EUR", to: "USD", date: @day_two, rate: 1.2
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_625, cash_flow: 625
    entry = deposit(account: @account, date: @day_two, amount: 500, currency: "EUR")
    entry.entryable.update!(exchange_rate: 1.25)

    second = daily_returns.rows.last

    assert_equal BigDecimal("625"), second.external_flow
    assert_equal BigDecimal("0"), second.unexplained
  end

  # With a rate of its own, the entry converted in the balance even though the
  # table has no pair for it, so there is nothing missing to flag.
  test "a flow carrying its own rate with no stored pair does not flag a missing rate" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_625, cash_flow: 625
    entry = deposit(account: @account, date: @day_two, amount: 500, currency: "EUR")
    entry.entryable.update!(exchange_rate: 1.25)

    returns = daily_returns

    refute returns.rate_missing?, "the entry's own rate is a rate"
    assert_equal BigDecimal("625"), returns.rows.last.external_flow
  end

  # A zero amount converts to zero at any rate, so it cannot be short of one.
  test "a zero amount flow in a currency with no rate does not flag a missing rate" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_100, market_flow: 100
    deposit account: @account, date: @day_two, amount: 0, currency: "EUR"

    returns = daily_returns

    refute returns.rate_missing?, "nothing needed converting"
    assert_in_delta 0.10, returns.returns.last.last.to_f, 0.000001
  end

  # An account whose history predates the family's first stored rate converts
  # at the earliest rate after it, rather than being flagged or taken at 1.
  test "a balance before the first stored rate converts at the earliest rate after it" do
    eur = create_portfolio_account(family: @family, currency: "EUR")
    set_rate from: "EUR", to: "USD", date: @day_two + 5.days, rate: 1.2
    lay_balance account: eur, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: eur, date: @day_two, opening: 1_000, closing: 1_000

    returns = daily_returns(account_ids: [ eur.id ])

    refute returns.rate_missing?, "a rate on file is a rate, however far ahead"
    assert_equal BigDecimal("1200"), returns.rows.last.value_close
  end

  # The balances stop at the cut-off date; the flows must stop with them, or a
  # deposit lands in the denominator of a day the account is no longer in.
  test "a flow after an account's cut off date is not counted" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    deposit account: @account, date: @day_two, amount: 500

    returns = Portfolio::DailyReturns.new(
      account_ids: [ @account.id ],
      currency: @family.currency,
      period: Period.custom(start_date: @day_one, end_date: @day_two),
      active_until_dates: { @account.id => @day_one }
    )

    assert_equal BigDecimal("0"), returns.rows.last.external_flow
  end

  # Transfer validates each leg as unique, but the only unique index is on the
  # pair, so a writer that skips validations (insert_all) or two matchers
  # racing can link one outflow to two transfers. The flow must still count
  # once: summed per transfer row, the 400 left twice and the day read -40%
  # on a portfolio that only moved money out.
  test "an outflow linked to two transfers counts once" do
    other = create_portfolio_account(family: @family)
    stray = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 600, cash_flow: -400
    transfer = Transfer::Creator.new(
      family: @family, source_account_id: @account.id, destination_account_id: other.id,
      date: @day_two, amount: 400
    ).create

    single = daily_returns.rows.last.external_flow

    stray_inflow = deposit(account: stray, date: @day_two, amount: 400)
    Transfer.insert_all([ {
      inflow_transaction_id: stray_inflow.entryable_id,
      outflow_transaction_id: transfer.outflow_transaction_id,
      amount: 400, status: "confirmed",
      created_at: transfer.created_at + 1.minute, updated_at: transfer.created_at + 1.minute
    } ])

    assert_equal 2, Transfer.where(outflow_transaction_id: transfer.outflow_transaction_id).count
    assert_equal BigDecimal("-400"), single
    assert_equal single, daily_returns.rows.last.external_flow, "a second transfer row must not count the outflow again"
    assert_in_delta 0.0, daily_returns.returns.last.last.to_f, 0.000001
  end

  # The flow scope is the accounts the series values, and only those. Money
  # sent to an account outside the series has left the series: it is an
  # external outflow, so it leaves the denominator as it leaves the close and
  # the day returns what the portfolio earned, which is nothing. Classified as
  # internal, the outflow stays in the denominator and the day reads -40%.
  test "a transfer to an account outside the series is a flow out, not a loss" do
    other = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 600, cash_flow: -400
    Transfer::Creator.new(
      family: @family, source_account_id: @account.id, destination_account_id: other.id,
      date: @day_two, amount: 400
    ).create

    second = daily_returns.rows.last

    assert_equal BigDecimal("-400"), second.external_flow
    assert_in_delta 0.0, daily_returns.returns.last.last.to_f, 0.000001,
                    "moving money out of the series is not a loss"
  end

  # An account past its cut-off is outside the scope from the next day on, for
  # the flows as for the balances. Classified against the static ids, a
  # transfer from a live account to it was internal, the cut-off account's leg
  # was dropped by the flow window, and the live account's 400 drop read as a
  # 40% loss.
  test "a transfer to an account past its cut off is a flow out of the series" do
    day_three = @day_two + 1.day
    closed = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 600, cash_flow: -400
    Transfer::Creator.new(
      family: @family, source_account_id: @account.id, destination_account_id: closed.id,
      date: day_three, amount: 400
    ).create

    returns = Portfolio::DailyReturns.new(
      account_ids: [ @account.id, closed.id ], currency: @family.currency,
      period: Period.custom(start_date: @day_one, end_date: day_three),
      active_until_dates: { closed.id => @day_two }
    )

    assert_equal BigDecimal("-400"), returns.rows.last.external_flow
    assert_in_delta 0.0, returns.returns.last.last.to_f, 0.000001
  end

  # The boundary's other side: on the cut-off date itself both accounts are in
  # the scope, so the same transfer is internal and moves nothing.
  test "a transfer to an account on its cut off date is still internal" do
    closed = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 600, cash_flow: -400
    lay_balance account: closed, date: @day_one, opening: 0, closing: 0
    lay_balance account: closed, date: @day_two, opening: 0, closing: 400, cash_flow: 400
    Transfer::Creator.new(
      family: @family, source_account_id: @account.id, destination_account_id: closed.id,
      date: @day_two, amount: 400
    ).create

    returns = Portfolio::DailyReturns.new(
      account_ids: [ @account.id, closed.id ], currency: @family.currency,
      period: Period.custom(start_date: @day_one, end_date: @day_two),
      active_until_dates: { closed.id => @day_two }
    )

    assert_equal BigDecimal("0"), returns.rows.last.external_flow
    assert_in_delta 0.0, returns.returns.last.last.to_f, 0.000001
  end

  # There is no second, wider "inside" to pass, and no guard of the class's
  # own: Ruby refuses the unknown keyword, which is the point. The message is
  # pinned so that any other ArgumentError -- a new required keyword, say --
  # fails this rather than passing it without checking the scope at all.
  test "the flow scope cannot be widened beyond the accounts in the series" do
    error = assert_raises(ArgumentError) do
      Portfolio::DailyReturns.new(
        account_ids: [ @account.id ], currency: @family.currency,
        period: Period.custom(start_date: @day_one, end_date: @day_two),
        scope_account_ids: [ @account.id, create_portfolio_account(family: @family).id ]
      )
    end
    assert_match(/unknown keyword: :scope_account_ids/, error.message)
  end

  # The levels are multiplied by flows_factor and the flows are not, so on a
  # liability the flows would carry the wrong sign against its balance and
  # nothing would flag it. Refused outright until a caller needs liabilities.
  test "a liability account in the series is refused" do
    loan = @family.accounts.create!(name: "Mortgage", balance: 5_000, currency: "USD", accountable: Loan.new)
    lay_balance account: loan, date: @day_one, opening: 5_000, closing: 5_000
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000

    assert_equal "liability", loan.reload.classification, "precondition: the Loan is a liability"

    [ [ loan.id ], [ @account.id, loan.id ] ].each do |account_ids|
      error = assert_raises(ArgumentError) { daily_returns(account_ids: account_ids).rows }
      assert_match(/liabilit/, error.message)
    end
  end

  # income_by_security reads the entries with a query of its own rather than
  # through #rows, so the refusal has to hold there as well.
  test "income by security refuses a liability account too" do
    loan = @family.accounts.create!(name: "Mortgage", balance: 5_000, currency: "USD", accountable: Loan.new)

    error = assert_raises(ArgumentError) { daily_returns(account_ids: [ @account.id, loan.id ]).income_by_security }
    assert_match(/liabilit/, error.message)
    assert_equal({}, daily_returns.income_by_security, "an asset-only series still answers")
  end

  test "investment and crypto accounts are accepted" do
    crypto = @family.accounts.create!(name: "Wallet", balance: 500, currency: "USD", accountable: Crypto.new)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: crypto, date: @day_one, opening: 500, closing: 500

    assert_equal 1, daily_returns(account_ids: [ @account.id, crypto.id ], end_date: @day_one).rows.size
  end

  # A bound value is quoted text. Spelling a fragment marker in one must not
  # put the fragment's SQL inside that literal, where its own quotes end it.
  test "a bound value that spells a fragment marker stays a literal" do
    marker = "/* fragment flow_class_sql */"
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    ExchangeRate.create!(from_currency: "USD", to_currency: marker, date: @day_one, rate: 2)

    rows = daily_returns(currency: marker, end_date: @day_one).rows

    assert_equal BigDecimal("2000"), rows.last.value_close, "the rate lookup must see the value as written"
  end

  # A piece of the template with no bind must not reach sanitize_sql_array's
  # `%` formatting, which would raise on this one.
  test "a piece of the query with no bind passes through unformatted" do
    sql = daily_returns.send(:bind_and_splice, "SELECT '100%' AS share")

    assert_equal "SELECT '100%' AS share", sql
  end

  # The classifier's CASE arrives already sanitized and full of quoted labels.
  # Handed back through sanitize_sql_array with the rest of the query, any
  # `:word` inside one of those literals is read as a bind variable, and the
  # query raises before it runs. No label contains one today; this makes one
  # that does, and the rows must come back unchanged.
  test "a colon word inside the classifier's sql is not read as a bind" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 2_000, cash_flow: 1_000
    deposit account: @account, date: @day_two, amount: 1_000

    expected = daily_returns.rows
    original = daily_returns.send(:flow_classifier).sql_case
    Portfolio::FlowClassifier.any_instance.stubs(:sql_case)
      .returns("CASE WHEN false THEN ':probe' ELSE (#{original}) END")

    probed = daily_returns.rows

    assert_equal BigDecimal("1000"), probed.last.external_flow, "the classifier still decides the flow"
    assert_equal expected, probed
  end

  # The fixture builder guards these tests' own arithmetic, so it has to check
  # it at the precision the rows are stored at. These components add up as
  # given, but `balances` keeps four decimal places: stored, each 0.00005
  # becomes 0.0001 and the row's end_balance is 0.0002 against a balance of
  # 0.0001, a day that no longer reconciles.
  test "the balance builder refuses an amount finer than balances store" do
    error = assert_raises(ArgumentError) do
      lay_balance account: @account, date: @day_one, opening: "0.00005", closing: "0.0001", cash_flow: "0.00005"
    end

    assert_match "finer than the 4 decimal places", error.message
    assert_empty @account.balances.reload, "nothing is written for a refused day"

    lay_balance account: @account, date: @day_one, opening: "0.0001", closing: "0.0002", cash_flow: "0.0001"
    assert_equal BigDecimal("0.0002"), @account.balances.reload.sole.end_balance,
                 "four decimal places is the stored scale and is accepted"
  end

  # The positions and trade amounts persist to the same four-decimal columns
  # (start_non_cash_balance, non_cash_inflows, non_cash_outflows), so the
  # builder checks them at that scale too.
  test "the balance builder refuses a position or trade amount finer than balances store" do
    { start_non_cash: "0.00005", bought: "0.00005", sold: "0.00005" }.each do |name, value|
      error = assert_raises(ArgumentError, "#{name} #{value}") do
        lay_balance account: @account, date: @day_one, opening: 1, closing: 1, name => value
      end

      assert_match "#{name} 0.00005 is finer than the 4 decimal places", error.message
    end

    assert_empty @account.balances.reload, "nothing is written for a refused day"
  end

  test "returns are empty without accounts" do
    returns = Portfolio::DailyReturns.new(
      account_ids: [],
      currency: @family.currency,
      period: Period.custom(start_date: @day_one, end_date: @day_two)
    )

    assert_empty returns.rows
    assert_empty returns.returns
    refute returns.any?
  end

  # A security transferred in from a broker OUTSIDE the scope raises the
  # closing value without any money crossing the boundary the flow sum could
  # see: the journal carries amount 0 (Questrade writes price: 0, amount: 0)
  # and external_flow was amount-weighted, so the arriving position landed in
  # the numerator with an unchanged denominator and read as a 50% day.
  #
  # It is valued from the position -- qty x the holding's price for that
  # date -- so the flow joins the denominator and the day returns what the
  # portfolio actually earned, which is nothing.
  test "a security journalled in from outside the scope is a flow rather than a return" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_500, market_flow: 500
    security_journal account: @account, date: @day_two, qty: 5, price: 100

    second = daily_returns.rows.last

    assert_equal BigDecimal("500"), second.external_flow,
                 "the arriving position is an external flow at its value on the day"
    assert_equal BigDecimal("1500"), second.denominator,
                 "so it joins the start-of-day capital"

    returns = daily_returns.returns.map(&:last)
    assert_in_delta 0.0, returns.last.to_f, 0.000001,
                    "receiving a position you already owned elsewhere earns nothing"

    # The assertion whose deletion lets the identity break: the value is
    # an external flow now, so it must have stopped being a market move. If both
    # carried it, this would be -500.
    assert_equal BigDecimal("0"), second.unexplained,
                 "the journal is a flow OR a market move, never both"
  end

  # Five shares leave one account by journal while the other account buys
  # five of the same with its own cash, labelled Transfer. The purchase is not
  # where the journalled shares went, so the portfolio lost 500 to a
  # withdrawal and nothing to the market. Read as one internal move, the
  # 2,500 -> 2,000 drop was a 20% loss.
  test "a cash purchase mirroring a journal out does not hide the withdrawal" do
    buyer = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_500, closing: 1_500
    lay_balance account: @account, date: @day_two, opening: 1_500, closing: 1_000, market_flow: -500
    lay_balance account: buyer, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: buyer, date: @day_two, opening: 1_000, closing: 1_000
    security_journal account: @account, date: @day_two, qty: -5, price: 100
    buyer.entries.create!(
      name: "Transfer in", date: @day_two, amount: 500, currency: buyer.currency,
      entryable: Trade.new(security: security_under_test, qty: 5, price: 100,
                           currency: buyer.currency, investment_activity_label: "Transfer")
    )

    series = daily_returns(account_ids: [ @account.id, buyer.id ])
    second = series.rows.last

    assert_equal BigDecimal("-500"), second.external_flow, "the journalled shares left the portfolio"
    assert_equal BigDecimal("0"), second.unexplained
    assert_in_delta 0.0, series.returns.last.last.to_f, 0.000001
  end

  # One leg out and two legs in on the same day, the same security and
  # quantity. Only one of the arrivals can be the departure; with no telling
  # which, every leg is a flow, so the second five shares are capital that
  # arrived rather than a 100% market gain.
  test "one journal out does not cancel two journals in" do
    second_account = create_portfolio_account(family: @family)
    third_account = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 500, closing: 500
    lay_balance account: @account, date: @day_two, opening: 500, closing: 0, market_flow: -500
    [ second_account, third_account ].each do |account|
      lay_balance account: account, date: @day_one, opening: 0, closing: 0
      lay_balance account: account, date: @day_two, opening: 0, closing: 500, market_flow: 500
    end
    security_journal account: @account, date: @day_two, qty: -5, price: 100
    security_journal account: second_account, date: @day_two, qty: 5, price: 100
    security_journal account: third_account, date: @day_two, qty: 5, price: 100

    series = daily_returns(account_ids: [ @account.id, second_account.id, third_account.id ])
    second = series.rows.last

    assert_equal BigDecimal("500"), second.external_flow, "the out and one in net to zero; the other five shares arrived"
    assert_equal BigDecimal("0"), second.unexplained
    assert_in_delta 0.0, series.returns.last.last.to_f, 0.000001
  end

  # The journal predicate is a fragment with a quoted label in it, like the
  # classifier's CASE, so it is spliced in after the binds rather than scanned
  # with them. A `:word` inside it would otherwise be read as a bind and raise.
  test "a colon word inside the journal predicate is not read as a bind" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_500, market_flow: 500
    security_journal account: @account, date: @day_two, qty: 5, price: 100

    expected = daily_returns.rows
    original = daily_returns.send(:journal_predicate)
    Portfolio::DailyReturns.any_instance.stubs(:journal_predicate)
      .returns("(#{original}) AND ':probe' = ':probe'")

    probed = daily_returns.rows

    assert_equal BigDecimal("500"), probed.last.external_flow, "the journal is still valued from the position"
    assert_equal expected, probed
  end

  # The mirror case, and it fails differently: a journal OUT understates,
  # because the departing value leaves the close while nothing leaves the
  # denominator.
  test "a security journalled out of the scope is a negative flow" do
    lay_balance account: @account, date: @day_one, opening: 1_500, closing: 1_500
    lay_balance account: @account, date: @day_two, opening: 1_500, closing: 1_000, market_flow: -500
    security_journal account: @account, date: @day_two, qty: -5, price: 100

    second = daily_returns.rows.last

    assert_equal BigDecimal("-500"), second.external_flow
    assert_equal BigDecimal("1000"), second.denominator

    assert_in_delta 0.0, daily_returns.returns.map(&:last).last.to_f, 0.000001,
                    "giving a position away loses nothing"
    assert_equal BigDecimal("0"), second.unexplained
  end

  # The unpriced half of the case above. With no price for the security,
  # Holding::PortfolioCache keeps the journal trade's zero price and the
  # forward calculator writes the emptied position as a qty-0, price-0 row, so
  # the balance still drops by what it carried the position at the day before
  # (5 x 100). That value left through net_market_flows, and it is the flow:
  # valued from the previous day's holding row, it comes out of `market` and
  # the day is a zero return. Suppressed with no flow instead, the 500 stayed
  # in `market` as a loss that reconciled, and a money-weighted return read
  # the giveaway as one.
  test "an unpriced journal out of a whole position is valued at the price the balance carried it at" do
    holding_snapshot account: @account, date: @day_one, qty: 5, price: 100, cost_basis: 100
    lay_balance account: @account, date: @day_one, opening: 1_500, closing: 1_500
    lay_balance account: @account, date: @day_two, opening: 1_500, closing: 1_000, market_flow: -500
    security_journal account: @account, date: @day_two, qty: -5, price: 0

    returns = daily_returns
    second = returns.rows.last

    assert_equal BigDecimal("-500"), second.external_flow
    assert_equal BigDecimal("0"), second.market
    assert_equal BigDecimal("0"), second.unexplained
    assert_not second.suppressed, "the departing value is known, so the day is complete"
    assert_in_delta 0.0, returns.returns.last.last.to_f, 0.000001
  end

  # A split going ex on the journal's date applies before the journal, so the
  # quantity is in post-split shares while the earlier row's price is not.
  # Unscaled, 10 shares at the pre-split 100 left as 1,000 when the balance
  # dropped by 500, and the 500 difference read as a +100% day.
  test "an unpriced journal out on a split's ex date is valued at the split adjusted price" do
    holding_snapshot account: @account, date: @day_one, qty: 5, price: 100, cost_basis: 100
    lay_balance account: @account, date: @day_one, opening: 1_500, closing: 1_500
    lay_balance account: @account, date: @day_two, opening: 1_500, closing: 1_000, market_flow: -500
    Security::Split.create!(security: security_under_test, ex_date: @day_two, numerator: 2, denominator: 1, source: "manual")
    security_journal account: @account, date: @day_two, qty: -10, price: 0

    returns = daily_returns
    second = returns.rows.last

    assert_equal BigDecimal("-500"), second.external_flow
    assert_equal BigDecimal("0"), second.market
    assert_in_delta 0.0, returns.returns.last.last.to_f, 0.000001
  end

  # Part of a position journalled out on an unpriced day: the units that left
  # are valued the same way, but the units that stayed sit at the journal's
  # zero price until a price arrives, so the day is still suppressed.
  test "an unpriced journal out of part of a position is valued but still suppresses the day" do
    holding_snapshot account: @account, date: @day_one, qty: 5, price: 100, cost_basis: 100
    lay_balance account: @account, date: @day_one, opening: 1_500, closing: 1_500
    lay_balance account: @account, date: @day_two, opening: 1_500, closing: 1_000, market_flow: -500
    security_journal account: @account, date: @day_two, qty: -3, price: 0, holding_qty: 2

    second = daily_returns.rows.last

    assert_equal BigDecimal("-300"), second.external_flow
    assert_equal BigDecimal("-200"), second.market, "the units still held were marked to the zero price"
    assert second.suppressed
  end

  # The same partial outflow, for net contributions: the 300 that left is
  # valued, so what was taken out is known even though the units that stayed
  # are unpriced. Only the suppression is about them.
  test "an unpriced journal out of part of a position leaves contributions complete" do
    holding_snapshot account: @account, date: @day_one, qty: 5, price: 100, cost_basis: 100
    lay_balance account: @account, date: @day_one, opening: 1_500, closing: 1_500
    lay_balance account: @account, date: @day_two, opening: 1_500, closing: 1_000, market_flow: -500
    security_journal account: @account, date: @day_two, qty: -3, price: 0, holding_qty: 2

    second = daily_returns.rows.last

    assert second.suppressed, "the units that stayed still suppress the day"
    assert_equal BigDecimal("-300"), second.external_flow
    assert_not second.contribution_journal_unpriced, "the withdrawal's value is known"
  end

  # No earlier row to read a value from: nothing says what left, so the day
  # stays suppressed as before.
  test "an unpriced journal out with no earlier holding row still suppresses the day" do
    lay_balance account: @account, date: @day_one, opening: 1_500, closing: 1_500
    lay_balance account: @account, date: @day_two, opening: 1_500, closing: 1_000, market_flow: -500
    security_journal account: @account, date: @day_two, qty: -5, price: 0

    second = daily_returns.rows.last

    assert_equal BigDecimal("0"), second.external_flow
    assert second.suppressed
  end

  # A journal is a Transfer-labelled trade with `price: 0, amount: 0`, and a
  # predicate that only read the label would be wrong. A Transfer trade that
  # carries a real cash amount is ordinary -- the onchain processor, the web
  # edit form, the API update and any Buy relabelled Transfer all write
  # `amount = qty x price` -- and for one of those the balance calculator has
  # already booked a cash-settled purchase, so the close does not move and there
  # is no market flow to take the value out of.
  #
  # Valued from the position anyway, the day read: external_flow 500, market
  # -500, denominator 1500, unexplained 0 and a -33% return -- a phantom loss
  # that reconciles, which is worse than one the drivers table would flag.
  # Keyed on the amount as well, the trade is left to the classifier, which
  # reads its cash amount as a purchase (internal), and the day stays flat.
  test "a Transfer labelled trade that carries a cash amount is not valued as a journal" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000

    @account.entries.create!(
      name: "Transfer in", date: @day_two, amount: 500, currency: @account.currency,
      entryable: Trade.new(security: security_under_test, qty: 5, price: 100,
                           currency: @account.currency, investment_activity_label: "Transfer")
    )
    @account.holdings.create!(
      security: security_under_test, date: @day_two, qty: 5, price: 100,
      amount: BigDecimal(500), currency: @account.currency
    )

    series = daily_returns
    second = series.rows.last

    assert_equal BigDecimal("0"), second.external_flow, "a purchase is no flow, and not the position's worth"
    assert_equal BigDecimal("0"), second.market,
                 "and nothing is subtracted from market for a purchase the close already absorbed"
    assert_equal BigDecimal("0"), second.unexplained
    assert_in_delta 0.0, series.returns.last.last.to_f, 0.000001, "neither the -33% phantom nor any other return"
  end

  # The same purchase on a day with no price is still a purchase. Read as a
  # journal by its label alone, it would suppress the day as unpriced.
  test "a Transfer labelled trade that carries a cash amount does not suppress an unpriced day" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000

    @account.entries.create!(
      name: "Transfer in", date: @day_two, amount: 500, currency: @account.currency,
      entryable: Trade.new(security: security_under_test, qty: 5, price: 100,
                           currency: @account.currency, investment_activity_label: "Transfer")
    )

    assert_not daily_returns.rows.last.suppressed
  end

  # The flow is qty x price, NOT the holding row's `amount`. `amount` is the
  # whole position for that security in the account, so when a journal tops up
  # something the scope already held, valuing the flow from it counts the units
  # that were there all along as though they had just arrived.
  #
  # Here the account already holds 10 units and 5 are journalled in. The holding
  # row reads 15 x 100 = 1,500; the flow is 500.
  test "a journal that tops up an existing position is valued on what arrived" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_500, market_flow: 500
    security_journal account: @account, date: @day_two, qty: 5, price: 100, holding_qty: 15

    second = daily_returns.rows.last

    assert_equal BigDecimal("500"), second.external_flow,
                 "five units arrived, not fifteen"
    assert_equal BigDecimal("1500"), second.denominator
    assert_equal BigDecimal("0"), second.unexplained
  end

  # The reason suppression keys on the PRICE rather than on the row.
  #
  # When Holding::PortfolioCache finds no other price for a journal date -- an
  # instance with no feed, a security never priced -- it prices the day at the
  # journal trade's zero, so the journal still writes a holding row, valued at
  # qty x 0. A fallback keyed on "no row exists" would never fire, and the
  # phantom gain would simply move to the day the price appears.
  test "a journal with no usable price suppresses the day rather than valuing it at nothing" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_500, market_flow: 500
    security_journal account: @account, date: @day_two, qty: 5, price: 0

    second = daily_returns.rows.last

    assert second.suppressed, "a journal valued at zero is not a journal worth zero"
    assert_not second.computable?

    # A suppressed day is still listed; it contributes zero rather than the 50%
    # the unvalued journal would otherwise have produced.
    suppressed_return = daily_returns.returns.find { |date, _| date == @day_two }&.last
    assert_equal BigDecimal("0"), suppressed_return,
                 "a suppressed day contributes nothing, not the phantom gain"
  end

  # Suppressed for a journal is told apart from suppressed for a denominator,
  # because only the first leaves a flow out of the sums.
  test "a day suppressed for an unvalued journal says so, and one suppressed for its denominator does not" do
    lay_balance account: @account, date: @day_one, opening: 0, closing: 0
    lay_balance account: @account, date: @day_two, opening: 0, closing: 500, market_flow: 500
    security_journal account: @account, date: @day_two, qty: 5, price: 0

    first, second = daily_returns.rows

    assert first.suppressed
    assert_not first.unvalued_journal, "an empty opening is a denominator, not a journal"
    assert second.suppressed
    assert second.unvalued_journal
  end

  test "a journal with no holding row at all suppresses the day" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_500, market_flow: 500
    security_journal account: @account, date: @day_two, qty: 5

    row = daily_returns.rows.last
    assert row.suppressed
    # Suppressed because the position could not be valued -- NOT because a
    # currency had no rate. Reporting both would give the reader two
    # contradictory explanations and no figures.
    assert_not row.rate_missing,
               "an unpriced journal is a valuation gap, not a missing exchange rate"
  end

  # `trades.qty` is nullable in the schema; only Trade's presence validation
  # keeps it filled, and an import or a console edit can bypass that. With no
  # quantity the journal has no value, exactly as with no price: valued at
  # nothing, the arriving position would read as a gain again. It suppresses
  # the day, the same rule as an unpriced journal.
  test "a journal with no quantity suppresses the day rather than valuing it at nothing" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_500, market_flow: 500
    journal = security_journal(account: @account, date: @day_two, qty: 5, price: 100)

    assert_not daily_returns.rows.last.suppressed, "priced and quantified, the day is computable"

    journal.trade.update_columns(qty: nil)

    assert daily_returns.rows.last.suppressed,
           "a journal with no quantity is a journal that could not be valued"
  end

  # A quantity of 0 is not a missing quantity: it moves no units, writes no
  # holding row and has nothing to value, so the day is computable and
  # nothing is reported missing. The carried pass already skips it.
  test "a zero-quantity journal does not suppress the day" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    security_journal(account: @account, date: @day_two, qty: 0)

    second = daily_returns.rows.last

    assert_not second.suppressed
    assert_not second.unvalued_journal
    assert_equal BigDecimal("0"), second.external_flow
  end

  # Nor does it need a rate: it moves no units, so its holding's currency
  # converts nothing, whether or not that currency has a pair, even when that
  # holding carries a price.
  test "a zero-quantity journal on a holding with no rate does not flag a missing rate" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    security_journal(account: @account, date: @day_two, qty: 0, currency: "EUR", price: 10)

    refute daily_returns.rate_missing?
  end

  # A journal is valued from its holding's price only when that price is
  # positive. At a zero price it is carried, and settled at the first priced
  # row's currency, so the zero-priced row's currency needs no rate.
  test "a journal at a zero price on a holding with no rate does not flag a missing rate" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    security_journal(account: @account, date: @day_two, qty: 5, currency: "EUR", price: 0)

    refute daily_returns.rate_missing?
  end

  # A whole position journalled out of a holding the balance carried at a
  # zero price left at nothing, in any currency, so its rate is not missing
  # and the day is complete. Priced above zero, the same journal needs the
  # rate it lacks.
  test "an unpriced journal out of a zero priced holding needs no rate" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_100, market_flow: 100
    prior = @account.holdings.create!(security: security_under_test, date: @day_one, qty: 5, price: 0,
                                      amount: 0, currency: "EUR")
    security_journal account: @account, date: @day_two, qty: -5, currency: "EUR", price: 0

    returns = daily_returns
    refute returns.rate_missing?
    assert_not returns.rows.last.suppressed
    assert_in_delta 0.10, returns.returns.last.last.to_f, 0.000001

    prior.update!(price: 10, amount: 50)
    returns = daily_returns

    assert returns.rate_missing?, "a position carried at a price converts from EUR, which has no rate"
    assert returns.rows.last.suppressed
  end

  # Carried, the same journal is still one that could not be valued. Its
  # zero-priced row left the position at nothing, so the first priced day's
  # jump is the zero price undoing itself; dropped from the carry, that jump
  # read as a gain.
  test "a journal with no quantity suppresses its first priced day" do
    day_three = @day_two + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_050, market_flow: 50
    journal = security_journal(account: @account, date: @day_two, qty: 5, price: 0)
    @account.holdings.create!(security: security_under_test, date: day_three, qty: 5, price: 10,
                              amount: 50, currency: @account.currency)

    assert_not daily_returns(end_date: day_three).rows.last.suppressed,
               "with its quantity, the arrival is carried and the day is complete"

    journal.trade.update_columns(qty: nil)
    third = daily_returns(end_date: day_three).rows.last

    assert third.suppressed, "with none, the repriced units are unaccounted for"
    assert third.unvalued_journal
    assert_equal BigDecimal("0"), third.external_flow, "a journal with no quantity carries no flow"

    # The same journal with no zero-priced row to measure the repriced units
    # by: the first priced row opens from an earlier priced one instead, and
    # the journal's units are still unknown.
    @account.holdings.where(date: @day_two).delete_all
    @account.holdings.create!(security: security_under_test, date: @day_one, qty: 5, price: 10,
                              amount: 50, currency: @account.currency)

    assert daily_returns(end_date: day_three).rows.last.suppressed,
           "an unknown quantity is unaccounted for whatever the first priced row opens from"
  end

  # One journal that cannot be valued suppresses the whole day, even beside
  # others that can. The return is the scope's, not a security's: the unvalued
  # position's value is in the close and missing from the denominator, so no
  # figure computed for that day is the portfolio's return.
  test "one unpriced journal suppresses a day that also carries a priced one" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 2_000, market_flow: 1_000
    security_journal account: @account, date: @day_two, qty: 5, price: 100

    other = Security.create!(ticker: "OTH#{SecureRandom.hex(4)}", name: "Other Security")
    @account.entries.create!(
      name: "Journal", date: @day_two, amount: 0, currency: @account.currency,
      entryable: Trade.new(security: other, qty: 5, price: 0, currency: @account.currency,
                           investment_activity_label: "Transfer")
    )

    other_holding = @account.holdings.create!(security: other, date: @day_two, qty: 5, price: 100,
                                              amount: 500, currency: @account.currency)

    assert_not daily_returns.rows.last.suppressed, "both journals priced, the day is computable"

    other_holding.update_columns(price: 0, amount: 0)

    assert daily_returns.rows.last.suppressed,
           "one journal valued at zero suppresses the day, whatever the others are worth"
  end

  # Suppressing the journal day is only half of it. Holding.gapfill carries the
  # unpriced journal's zero price forward, so the position sits in the balance
  # at nothing until a price arrives, and on that first priced day it jumps
  # from 0 to qty x price with no entry dated there. Read as market, the
  # arrival was a 5% gain the portfolio never made. The journal is carried to
  # that day and booked there as the flow it is.
  test "an inbound journal on an unpriced day does not show the position as return on the first priced day" do
    day_three = @day_two + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_050, market_flow: 50
    security_journal account: @account, date: @day_two, qty: 5, price: 0
    @account.holdings.create!(security: security_under_test, date: day_three, qty: 5, price: 10,
                              amount: 50, currency: @account.currency)

    returns = daily_returns(end_date: day_three)
    third = returns.rows.last

    assert returns.rows.second.suppressed, "the journal day itself still could not be valued"
    assert_not third.suppressed, "every unit repriced from zero arrived from outside, so the day is complete"
    assert_equal BigDecimal("50"), third.external_flow, "the arrival is booked on the day it was first priced"
    assert_equal BigDecimal("0"), third.market, "and taken out of the market move it was read as"
    assert_equal BigDecimal("0"), third.unexplained
    assert_in_delta 0.0, returns.returns.last.last.to_f, 0.000001
  end

  # What decides the carry is the first priced day, not the journal's own
  # date. A journal dated the day before the period, first priced inside it,
  # put the position's whole value into that day's market, and `unexplained`
  # stayed 0, so nothing flagged it. The first priced day can be the period's
  # first day too, where value_open reads that row's own start_balance.
  # A position journalled in and out again before it was ever priced never
  # reached the balance at a value, so nothing arrives on the first priced day:
  # the row there holds none of it. Carried anyway, Monday read as a 500
  # contribution that lost 500.
  test "an inbound journal that leaves again before it is priced is not carried" do
    day_three = @day_two + 1.day
    day_four = day_three + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_four, opening: 1_000, closing: 1_000
    security_journal account: @account, date: @day_two, qty: 5, price: 0
    security_journal account: @account, date: day_three, qty: -5, price: 0
    @account.holdings.create!(security: security_under_test, date: day_four, qty: 0, price: 100,
                              amount: 0, currency: @account.currency)

    returns = daily_returns(end_date: day_four)
    fourth = returns.rows.last

    assert_equal BigDecimal("0"), fourth.external_flow
    assert_equal BigDecimal("0"), fourth.market
    assert_not returns.rows.third.suppressed, "the journal out left a position the balance carried at nothing"
  end

  # Part of it left: what is still held on the first priced day is what
  # arrives there.
  test "an inbound journal carried to its first priced day is capped at what is still held" do
    day_three = @day_two + 1.day
    day_four = day_three + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_four, opening: 1_000, closing: 1_200, market_flow: 200
    security_journal account: @account, date: @day_two, qty: 5, price: 0
    security_journal account: @account, date: day_three, qty: -3, price: 0, holding_qty: 2
    @account.holdings.create!(security: security_under_test, date: day_four, qty: 2, price: 100,
                              amount: 200, currency: @account.currency)

    fourth = daily_returns(end_date: day_four).rows.last

    assert_equal BigDecimal("200"), fourth.external_flow
    assert_equal BigDecimal("0"), fourth.market
  end

  # Two journals waiting for the same first priced row share what it holds.
  # Capped one at a time, each could claim the whole row: 5 + 5 arrived, 7
  # left before any price, and the 3 still held were carried as 6.
  test "inbound journals carried to the same first priced day share its cap" do
    day_three = @day_two + 1.day
    day_four = day_three + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_four, opening: 1_000, closing: 1_300, market_flow: 300
    security_journal account: @account, date: @day_two, qty: 5, price: 0
    security_journal account: @account, date: day_three, qty: 5
    security_journal account: @account, date: day_three, qty: -7, price: 0, holding_qty: 3
    @account.holdings.create!(security: security_under_test, date: day_four, qty: 3, price: 100,
                              amount: 300, currency: @account.currency)

    fourth = daily_returns(end_date: day_four).rows.last

    assert_equal BigDecimal("300"), fourth.external_flow
    assert_equal BigDecimal("0"), fourth.market
  end

  # A split between the journal and its first priced day changes the count
  # the journal's units became. The holding calculators apply a split at the
  # open of its ex-date, so the first priced row already counts post-split
  # shares at a post-split price, and the journal's quantity is scaled to
  # match before it is capped and valued. Unscaled, 5 units that became 10
  # were carried as 5 at the halved price.
  test "an inbound journal carried across a split is scaled to the first priced row's shares" do
    day_three = @day_two + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_100, market_flow: 100
    security_journal account: @account, date: @day_two, qty: 5, price: 0
    Security::Split.create!(security: security_under_test, ex_date: day_three, numerator: 2, denominator: 1, source: "manual")
    @account.holdings.create!(security: security_under_test, date: day_three, qty: 10, price: 10,
                              amount: 100, currency: @account.currency)

    third = daily_returns(end_date: day_three).rows.last

    assert_equal BigDecimal("100"), third.external_flow
    assert_equal BigDecimal("0"), third.market
  end

  # Several splits between the journal and its first priced day compound, and
  # the product is taken through logs (split_product_sql). 2:1, 3:1 and 3:2
  # multiply to 9 exactly, so 5 units carried become 45 at the post-split
  # price, not 44.999... or 45.000...1.
  test "an inbound journal carried across several splits is scaled by their exact product" do
    days = (0..4).map { |offset| @day_one + offset.days }
    days.each { |date| lay_balance account: @account, date: date, opening: 1_000, closing: date == days.last ? 1_450 : 1_000, market_flow: date == days.last ? 450 : 0 }
    security_journal account: @account, date: days[1], qty: 5, price: 0
    [ [ days[2], 2, 1 ], [ days[3], 3, 1 ], [ days[4], 3, 2 ] ].each do |ex_date, numerator, denominator|
      Security::Split.create!(security: security_under_test, ex_date: ex_date, numerator: numerator, denominator: denominator, source: "manual")
    end
    @account.holdings.create!(security: security_under_test, date: days[4], qty: 45, price: 10,
                              amount: 450, currency: @account.currency)

    last = daily_returns(end_date: days[4]).rows.last

    assert_equal BigDecimal("450"), last.external_flow
    assert_equal BigDecimal("0"), last.market
  end

  # A split going ex on the journal's own date applied before the journal, so
  # its quantity is already in post-split shares and is not scaled again.
  test "a split on the journal's own date does not scale the carried journal" do
    day_three = @day_two + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_100, market_flow: 100
    security_journal account: @account, date: @day_two, qty: 5, price: 0, holding_qty: 10
    Security::Split.create!(security: security_under_test, ex_date: @day_two, numerator: 2, denominator: 1, source: "manual")
    @account.holdings.create!(security: security_under_test, date: day_three, qty: 10, price: 10,
                              amount: 100, currency: @account.currency)

    third = daily_returns(end_date: day_three).rows.last

    assert_equal BigDecimal("50"), third.external_flow, "only the 5 journalled units are the flow"
  end

  # An unpriced journal writes the WHOLE position at price 0 for the day, and
  # gapfill carries that forward, so units already held drop to nothing on
  # the (suppressed) journal day and jump back on the first priced day. Only
  # the journalled units are a flow there; the rest of the jump is the
  # zero-price artefact undoing itself, which read as a gain. The day is
  # suppressed, as the journal day is, for the units that were not a flow.
  test "a journal topping up a position on an unpriced day suppresses the first priced day" do
    day_three = @day_two + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_100, closing: 1_100
    lay_balance account: @account, date: @day_two, opening: 1_100, closing: 1_000, market_flow: -100
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_150, market_flow: 150
    @account.holdings.create!(security: security_under_test, date: @day_one, qty: 10, price: 10,
                              amount: 100, currency: @account.currency)
    security_journal account: @account, date: @day_two, qty: 5, price: 0, holding_qty: 15
    @account.holdings.create!(security: security_under_test, date: day_three, qty: 15, price: 10,
                              amount: 150, currency: @account.currency)

    returns = daily_returns(end_date: day_three)
    third = returns.rows.last

    assert third.suppressed, "the 10 units already held came back from zero, which is not a return"
    assert third.unvalued_journal
    assert_equal BigDecimal("50"), third.external_flow, "the 5 journalled units are still the flow"
    assert_equal BigDecimal("0"), returns.returns.last.last
  end

  # Part of a position journalled out on an unpriced day leaves the rest at
  # price 0 until a price arrives. Nothing is carried for a journal out, so
  # that jump read as a gain of the whole remainder.
  test "a partial journal out on an unpriced day suppresses the first priced day" do
    day_three = @day_two + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_100, closing: 1_100
    lay_balance account: @account, date: @day_two, opening: 1_100, closing: 1_000, market_flow: -100
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_060, market_flow: 60
    @account.holdings.create!(security: security_under_test, date: @day_one, qty: 10, price: 10,
                              amount: 100, currency: @account.currency)
    security_journal account: @account, date: @day_two, qty: -4, price: 0, holding_qty: 6
    @account.holdings.create!(security: security_under_test, date: day_three, qty: 6, price: 10,
                              amount: 60, currency: @account.currency)

    returns = daily_returns(end_date: day_three)
    third = returns.rows.last

    assert third.suppressed
    assert_equal BigDecimal("0"), third.external_flow
  end

  # What is repriced from zero is what the zero-priced row held going into
  # the day, not what the first priced row holds: a position emptied by an
  # unpriced journal out and bought again on a priced day has nothing at zero.
  test "a position emptied by an unpriced journal out and bought again later is not suppressed" do
    day_three = @day_two + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_100, closing: 1_100
    lay_balance account: @account, date: @day_two, opening: 1_100, closing: 1_000, market_flow: -100
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_010, market_flow: 10
    @account.holdings.create!(security: security_under_test, date: @day_one, qty: 10, price: 10,
                              amount: 100, currency: @account.currency)
    security_journal account: @account, date: @day_two, qty: -10, price: 0
    @account.holdings.create!(security: security_under_test, date: day_three, qty: 10, price: 11,
                              amount: 110, currency: @account.currency)

    third = daily_returns(end_date: day_three).rows.last

    assert_not third.suppressed
    assert_equal BigDecimal("0"), third.external_flow
  end

  # Units bought on the first priced day were bought at its price, so they
  # are not repriced from zero and cannot be carried: 5 arrived, 3 left
  # before any price, and the 5 bought that day lifted the row to 7, but only
  # the 2 left at zero arrive there.
  test "units bought on the first priced day are not carried" do
    day_three = @day_two + 1.day
    day_four = day_three + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_four, opening: 1_000, closing: 1_020, market_flow: 20
    security_journal account: @account, date: @day_two, qty: 5, price: 0
    security_journal account: @account, date: day_three, qty: -3, price: 0, holding_qty: 2
    @account.holdings.create!(security: security_under_test, date: day_four, qty: 7, price: 10,
                              amount: 70, currency: @account.currency)

    fourth = daily_returns(end_date: day_four).rows.last

    assert_equal BigDecimal("20"), fourth.external_flow
    assert_equal BigDecimal("0"), fourth.market
    assert_not fourth.suppressed, "the 2 units at zero were all journalled in from outside"
  end

  # A journal whose day left no zero-priced row (no holding row was written
  # for it) has nothing to read the repriced units from, so the carry falls
  # back to what the first priced row holds, as before, and only the units
  # journalled in are the flow.
  test "a journal that left no holding row is still carried to its first priced day" do
    day_three = @day_two + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_050, market_flow: 50
    security_journal account: @account, date: @day_two, qty: 5
    @account.holdings.create!(security: security_under_test, date: day_three, qty: 5, price: 10,
                              amount: 50, currency: @account.currency)

    third = daily_returns(end_date: day_three).rows.last

    assert_equal BigDecimal("50"), third.external_flow
    assert_not third.suppressed
  end

  # With no earlier row at all, every unit the first priced row holds appeared
  # from nothing. Units moved in from another selected account are no flow, so
  # nothing takes them out of `market`, and the day has to be suppressed or
  # the arrival reads as a gain.
  test "an internal journal with no earlier holding row suppresses its first priced day" do
    day_three = @day_two + 1.day
    source = create_portfolio_account(family: @family)
    holding_snapshot account: source, date: @day_one, qty: 5, price: 10, cost_basis: 10
    lay_balance account: source, date: @day_one, opening: 50, closing: 50
    lay_balance account: source, date: @day_two, opening: 50, closing: 0, market_flow: -50
    lay_balance account: source, date: day_three, opening: 0, closing: 0
    security_journal account: source, date: @day_two, qty: -5, price: 10

    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_050, market_flow: 50
    security_journal account: @account, date: @day_two, qty: 5
    @account.holdings.create!(security: security_under_test, date: day_three, qty: 5, price: 10,
                              amount: 50, currency: @account.currency)

    third = daily_returns(account_ids: [ @account.id, source.id ], end_date: day_three).rows.last

    assert_equal BigDecimal("0"), third.external_flow, "an internal move is no flow"
    assert third.suppressed, "the arriving units are in market, so the day cannot be a return"
  end

  # A zero-priced row can be stored in a currency other than the first priced
  # row's. Reading only that currency, the carry found the earlier priced row,
  # took nothing as repriced from zero, and the units held at nothing came back
  # as a market gain. A zero-priced row in another currency leaves the carry
  # incomplete instead.
  test "a zero priced row in another currency suppresses the first priced day" do
    day_three = @day_two + 1.day
    holding_snapshot account: @account, date: @day_one, qty: 5, price: 10, cost_basis: 10
    lay_balance account: @account, date: @day_one, opening: 1_050, closing: 1_050
    lay_balance account: @account, date: @day_two, opening: 1_050, closing: 1_000, market_flow: -50
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_100, market_flow: 100
    security_journal account: @account, date: @day_two, qty: 5, currency: "EUR", price: 0, holding_qty: 10
    # The priced row gapfill can leave beside it on the same date.
    @account.holdings.create!(security: security_under_test, date: @day_two, qty: 5, price: 10,
                              amount: 50, currency: @account.currency)
    @account.holdings.create!(security: security_under_test, date: day_three, qty: 10, price: 10,
                              amount: 100, currency: @account.currency)

    third = daily_returns(end_date: day_three).rows.last

    assert third.suppressed, "the 5 units held at nothing on day two are not a return"
  end

  # The other side: when the zero-priced row in another currency holds only
  # what the journal brought in, every repriced unit is a flow and the day is
  # valued, not suppressed.
  test "a journal whose zero priced row is in another currency is carried in full" do
    day_three = @day_two + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_050, market_flow: 50
    security_journal account: @account, date: @day_two, qty: 5, currency: "EUR", price: 0
    @account.holdings.create!(security: security_under_test, date: day_three, qty: 5, price: 10,
                              amount: 50, currency: @account.currency)

    third = daily_returns(end_date: day_three).rows.last

    assert_not third.suppressed
    assert_equal BigDecimal("50"), third.external_flow
  end

  # Units journalled in from outside and journalled out again before any price
  # are gone; units arriving later from another selected account are not them.
  # Counting the first journal's gross quantity carried the internal arrival
  # as a 500 contribution and left the day unsuppressed.
  test "external units that left before pricing do not cover a later internal arrival" do
    day_three = @day_two + 1.day
    day_four = day_three + 1.day
    day_five = day_four + 1.day
    source = create_portfolio_account(family: @family)
    holding_snapshot account: source, date: day_three, qty: 5, price: 100, cost_basis: 100
    lay_balance account: source, date: @day_one, opening: 500, closing: 500
    lay_balance account: source, date: @day_two, opening: 500, closing: 500
    lay_balance account: source, date: day_three, opening: 500, closing: 500
    lay_balance account: source, date: day_four, opening: 500, closing: 0, market_flow: -500
    lay_balance account: source, date: day_five, opening: 0, closing: 0
    security_journal account: source, date: day_four, qty: -5, price: 0

    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_four, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_five, opening: 1_000, closing: 1_500, market_flow: 500
    security_journal account: @account, date: @day_two, qty: 5, price: 0
    security_journal account: @account, date: day_three, qty: -5, price: 0
    security_journal account: @account, date: day_four, qty: 5, price: 0
    @account.holdings.create!(security: security_under_test, date: day_five, qty: 5, price: 100,
                              amount: 500, currency: @account.currency)

    fifth = daily_returns(account_ids: [ @account.id, source.id ], end_date: day_five).rows.last

    assert_equal BigDecimal("0"), fifth.external_flow, "the units that arrived from outside had already left"
    assert fifth.suppressed, "the internal units repriced from zero are not a return"
  end

  # An out before the first external arrival cannot be those units leaving,
  # so it is not netted: the position was emptied, then refilled from
  # outside, and the refill is the flow on the first priced day.
  test "a journal out before the external arrival is not netted against it" do
    day_three = @day_two + 1.day
    day_four = day_three + 1.day
    holding_snapshot account: @account, date: @day_one, qty: 5, price: 100, cost_basis: 100
    lay_balance account: @account, date: @day_one, opening: 1_500, closing: 1_500
    lay_balance account: @account, date: @day_two, opening: 1_500, closing: 1_000, market_flow: -500
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_four, opening: 1_000, closing: 1_500, market_flow: 500
    security_journal account: @account, date: @day_two, qty: -5, price: 0
    security_journal account: @account, date: day_three, qty: 5, price: 0
    @account.holdings.create!(security: security_under_test, date: day_four, qty: 5, price: 100,
                              amount: 500, currency: @account.currency)

    fourth = daily_returns(end_date: day_four).rows.last

    assert_equal BigDecimal("500"), fourth.external_flow
    assert_not fourth.suppressed
  end

  # The out may have taken units held before the arrival rather than the
  # arrival itself, and with the last earlier row priced there is no
  # zero-priced row to measure what is missing. Netted to nothing and left
  # unsuppressed, the arrival's units read as market movement.
  test "a netted carry with no zero priced row to measure it by suppresses the day" do
    day_three = @day_two + 1.day
    day_four = day_three + 1.day
    holding_snapshot account: @account, date: @day_one, qty: 10, price: 100, cost_basis: 100
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_four, opening: 1_000, closing: 1_000
    security_journal account: @account, date: @day_two, qty: 5
    security_journal account: @account, date: day_three, qty: -5
    @account.holdings.create!(security: security_under_test, date: day_four, qty: 10, price: 100,
                              amount: 1_000, currency: @account.currency)

    fourth = daily_returns(end_date: day_four).rows.last

    assert_equal BigDecimal("0"), fourth.external_flow
    assert fourth.suppressed, "which units left cannot be told, so the day is not a return"
  end

  test "an unpriced journal dated before the period is carried to its first priced day in the period" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_050, market_flow: 50
    security_journal account: @account, date: @day_one - 1.day, qty: 5, price: 0
    @account.holdings.create!(security: security_under_test, date: @day_two, qty: 5, price: 10,
                              amount: 50, currency: @account.currency)

    returns = daily_returns
    second = returns.rows.last

    assert_equal BigDecimal("50"), second.external_flow, "the arrival is booked on its first priced day"
    assert_equal BigDecimal("0"), second.market, "and taken out of the market move it was read as"
    assert_equal BigDecimal("0"), second.unexplained
    assert_in_delta 0.0, returns.returns.last.last.to_f, 0.000001
  end

  test "an unpriced journal dated before the period is carried to the period's first day when priced there" do
    # The calculators start an account's history on or before its first entry.
    lay_balance account: @account, date: @day_one - 1.day, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_050, market_flow: 50
    lay_balance account: @account, date: @day_two, opening: 1_050, closing: 1_050
    security_journal account: @account, date: @day_one - 1.day, qty: 5, price: 0
    @account.holdings.create!(security: security_under_test, date: @day_one, qty: 5, price: 10,
                              amount: 50, currency: @account.currency)

    returns = daily_returns
    first = returns.rows.first

    assert_equal BigDecimal("50"), first.external_flow, "the arrival is booked on the period's first day"
    assert_equal BigDecimal("0"), first.market
    assert_equal BigDecimal("0"), first.unexplained
    assert_in_delta 0.0, returns.returns.first.last.to_f, 0.000001
  end

  # The other side of that boundary: a journal first priced before the period
  # arrived before it, so the period's own price moves are returns.
  test "an unpriced journal first priced before the period is not carried into it" do
    lay_balance account: @account, date: @day_one, opening: 1_050, closing: 1_050
    lay_balance account: @account, date: @day_two, opening: 1_050, closing: 1_055, market_flow: 5
    security_journal account: @account, date: @day_one - 2.days, qty: 5, price: 0
    [ [ @day_one - 1.day, 10 ], [ @day_one, 10 ], [ @day_two, 11 ] ].each do |date, price|
      @account.holdings.create!(security: security_under_test, date: date, qty: 5, price: price,
                                amount: 5 * price, currency: @account.currency)
    end

    rows = daily_returns.rows

    assert_equal [ BigDecimal("0"), BigDecimal("0") ], rows.map(&:external_flow)
    assert_equal BigDecimal("5"), rows.last.market, "the period's price move is a return"
  end

  # The control: a journal priced on its own day is booked there, and the
  # next day's price move is a real return. Carrying it as well would book the
  # position a second time and erase that day's gain.
  test "a journal priced on its own day is not carried to a later one" do
    day_three = @day_two + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_050, market_flow: 50
    lay_balance account: @account, date: day_three, opening: 1_050, closing: 1_055, market_flow: 5
    security_journal account: @account, date: @day_two, qty: 5, price: 10
    @account.holdings.create!(security: security_under_test, date: day_three, qty: 5, price: 11,
                              amount: 55, currency: @account.currency)

    third = daily_returns(end_date: day_three).rows.last

    assert_equal BigDecimal("0"), third.external_flow
    assert_equal BigDecimal("5"), third.market, "the next day's price move is a return"
  end

  # The internal case. A position moved between two selected accounts on a day
  # with no price leaves the source at its value and lands in the destination
  # at zero, so the day read as a 2.5% loss; and on the destination's first
  # priced day it came back as a gain. Neither is the portfolio's return.
  test "a security moved between two selected accounts on an unpriced day is suppressed rather than read as a loss" do
    other = create_portfolio_account(family: @family)
    day_three = @day_two + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 950, market_flow: -50
    lay_balance account: @account, date: day_three, opening: 950, closing: 950
    lay_balance account: other, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: other, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: other, date: day_three, opening: 1_000, closing: 1_050, market_flow: 50
    security_journal account: @account, date: @day_two, qty: -5, price: 10
    security_journal account: other, date: @day_two, qty: 5, price: 0
    other.holdings.create!(security: security_under_test, date: day_three, qty: 5, price: 10,
                           amount: 50, currency: other.currency)

    returns = daily_returns(account_ids: [ @account.id, other.id ], end_date: day_three)

    assert returns.rows.second.suppressed, "an internal move that could not be valued is not a loss"
    assert_in_delta 0.0, returns.returns.last.last.to_f, 0.000001,
                    "nor is the destination's first priced day a gain"

    # The units came from inside the scope, so they are not an external flow;
    # their repricing from zero is suppressed like any other carried at zero.
    third = returns.rows.last
    assert_equal BigDecimal("0"), third.external_flow
    assert third.suppressed
    assert third.unvalued_journal
  end

  # `holdings` is unique on (account_id, security_id, date, CURRENCY), so one
  # security can carry several rows for one day and Balance::SyncCache sums them
  # all. A journal join without the currency matched every row and valued the
  # journal once per row -- two rows, twice the flow.
  #
  # The row matching the entry's own currency is the one used, since that is the
  # unit the quantity is priced in.
  test "a journal is valued once when the security has rows in several currencies" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_500, market_flow: 500
    security_journal account: @account, date: @day_two, qty: 5, price: 100

    # A second row for the same security and day, in another currency, which the
    # schema allows and a provider reporting in the security's own currency
    # produces.
    @account.holdings.create!(
      security: security_under_test, date: @day_two, qty: 5, price: 80,
      amount: BigDecimal(400), currency: "EUR"
    )
    set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.25

    second = daily_returns.rows.last

    assert_equal BigDecimal("500"), second.external_flow,
                 "five units arrived once, however many currencies the position is recorded in"
    assert_equal BigDecimal("1500"), second.denominator
    assert_equal BigDecimal("0"), second.unexplained
  end

  # A position quoted in another currency converts from the HOLDING's
  # currency into the account's at the holding's own date, as
  # Balance::SyncCache values it: 5 x 100 x 1.2 moved the balance by 600, not
  # by the previous day's 550.
  test "a journal priced in a foreign currency converts at the holding's own date" do
    set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.1
    set_rate from: "EUR", to: "USD", date: @day_two, rate: 1.2
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_600, market_flow: 600
    security_journal account: @account, date: @day_two, qty: 5, price: 100, currency: "EUR"

    second = daily_returns.rows.last

    assert_equal BigDecimal("600"), second.external_flow
    assert_equal BigDecimal("0"), second.market
  end

  # The entry is in the account's currency, so the entry-level rate check sees
  # nothing wrong. The position is quoted in a currency with no rate, so the
  # journal cannot be valued, and the day has to say which fact it lacks.
  test "a journal priced in a currency with no rate is flagged as a missing rate" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_500, market_flow: 500
    security_journal account: @account, date: @day_two, qty: 5
    @account.holdings.create!(
      security: security_under_test, date: @day_two, qty: 5, price: 100, amount: 500, currency: "EUR"
    )

    returns = daily_returns

    assert returns.rate_missing?, "a journal that could not be converted must be flagged"
    assert returns.rows.last.suppressed
  end

  # The same rule on the day a carried journal lands. Its first priced row is
  # quoted in a currency with no rate, so the carry converts to nothing and
  # the arrival stays in `market` as a gain. On its own day such a journal
  # suppresses the day; carried, it must too, not only flag the rate.
  test "a carried journal priced in a currency with no rate suppresses its first priced day" do
    day_three = @day_two + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_050, market_flow: 50
    security_journal account: @account, date: @day_two, qty: 5, price: 0, currency: "EUR"
    @account.holdings.create!(security: security_under_test, date: day_three, qty: 5, price: 10,
                              amount: 50, currency: "EUR")

    returns = daily_returns(end_date: day_three)
    third = returns.rows.last

    assert third.rate_missing, "the carry could not be converted"
    assert third.suppressed, "an arrival valued at nothing is not a return"
    assert third.unvalued_journal
    assert_equal BigDecimal("0"), returns.returns.last.last
  end

  # The other direction. A journal is valued from its holding, so the rate it
  # needs is the HOLDING's. Its entry carries a zero amount in a currency that
  # may have no rate at all, and that rate converts nothing: zero times any
  # rate is zero. Here the position is priced in USD, the family's currency,
  # so the journal is fully valued and nothing is missing.
  test "a journal valued from a holding in a rated currency does not flag the entry currency's missing rate" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_500, market_flow: 500
    security_journal account: @account, date: @day_two, qty: 5, currency: "EUR"
    @account.holdings.create!(
      security: security_under_test, date: @day_two, qty: 5, price: 100, amount: 500, currency: "USD"
    )
    # No EUR -> USD rate exists at all.

    returns = daily_returns
    second = returns.rows.last

    assert_equal BigDecimal("500"), second.external_flow, "the journal is valued from its USD holding"
    assert_not second.suppressed
    assert_not returns.rate_missing?,
               "the entry's own currency converts a zero amount, so its missing rate withholds nothing"
  end

  # Only a Transfer is a journal. A Contribution labelled trade that records no
  # cash contributed nothing, and must not be revalued from the position.
  test "a contribution labelled trade with no cash amount is not valued as a journal" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    @account.entries.create!(
      name: "Contribution", date: @day_two, amount: 0, currency: @account.currency,
      entryable: Trade.new(security: security_under_test, qty: 5, price: 0,
                           currency: @account.currency, investment_activity_label: "Contribution")
    )
    @account.holdings.create!(
      security: security_under_test, date: @day_two, qty: 5, price: 100, amount: 500, currency: @account.currency
    )

    assert_equal BigDecimal("0"), daily_returns.rows.last.external_flow
  end

  # The flow classifier makes a Contribution or Withdrawal labelled Trade
  # external too, and those carry a real cash amount. Valuing every external
  # Trade from its position would have turned one with qty 0 into a flow of nothing.
  test "a contribution written as a trade still flows at its cash amount" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_500, cash_flow: 500

    @account.entries.create!(
      name: "Contribution", date: @day_two, amount: -500, currency: @account.currency,
      entryable: Trade.new(security: security_under_test, qty: 0, price: 0,
                           currency: @account.currency, investment_activity_label: "Contribution")
    )

    second = daily_returns.rows.last

    assert_equal BigDecimal("500"), second.external_flow,
                 "a cash contribution flows at its amount, whatever entryable carries it"
    assert_equal BigDecimal("0"), second.unexplained
  end

  # The journal suppression is about a JOURNAL that could not be valued, and a
  # journal is a Transfer-labelled trade. Keyed on `entryable_type = 'Trade'` alone it
  # also caught the Contribution and Withdrawal labelled trades, whose
  # flow comes from `-entries.amount` and never touches a holdings price. Such a
  # trade on a day with no holdings row for its security -- qty 0 writes none,
  # and a cash contribution recorded as a trade is exactly that -- suppressed a
  # day whose figures were complete, and the real return it carried was dropped
  # from the chain instead of contributing to it.
  test "a contribution written as a trade is not suppressed by a price it never needed" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_650,
                cash_flow: 500, market_flow: 150

    @account.entries.create!(
      name: "Contribution", date: @day_two, amount: -500, currency: @account.currency,
      entryable: Trade.new(security: security_under_test, qty: 0, price: 0,
                           currency: @account.currency, investment_activity_label: "Contribution")
    )

    second = daily_returns.rows.last

    assert_equal BigDecimal("500"), second.external_flow
    assert_equal BigDecimal("1500"), second.denominator
    assert_not second.suppressed,
               "nothing here is valued from a position, so no price is missing"

    second_return = daily_returns.returns.find { |date, _| date == @day_two }&.last
    assert_in_delta 0.10, second_return.to_f, 0.000001,
                    "the day returned 10% and must contribute it"
  end

  # The negative control. A journal between two accounts the scope CONTAINS is
  # internal and moves nothing across the boundary, so it must not be
  # valued as a flow however well the valuation works.
  test "a journal between two in-scope accounts is not an external flow" do
    other = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 500, market_flow: -500
    lay_balance account: other, date: @day_one, opening: 0, closing: 0
    lay_balance account: other, date: @day_two, opening: 0, closing: 500, market_flow: 500
    security_journal account: @account, date: @day_two, qty: -5, price: 100
    security_journal account: other, date: @day_two, qty: 5, price: 100

    scope = daily_returns(account_ids: [ @account.id, other.id ])

    assert_equal BigDecimal("0"), scope.rows.last.external_flow,
                 "a position moved between accounts the scope holds crosses no boundary"
  end

  # Regression. When the period starts after the last balance row, that row is
  # carried forward by the `lb` lateral. It was read for BOTH boundaries --
  # value_close from its end_balance, value_open from its start_balance -- so
  # the first day of the period re-reported a change that had already happened
  # before the period began, and left the difference in #unexplained.
  #
  # Here day one moved 1,000 -> 1,100 and the period starts the day after. The
  # portfolio does nothing in the period, so every day must return zero; reading
  # start_balance gave the first day day-one's +10% a second time.
  test "a balance row carried in from before the period opens at its closing level" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_100, market_flow: 100
    day_three = @day_two + 1.day

    rows = Portfolio::DailyReturns.new(
      account_ids: [ @account.id ],
      currency: @family.currency,
      period: Period.custom(start_date: @day_two, end_date: day_three)
    ).rows

    first = rows.first
    assert_equal BigDecimal("1100"), first.value_open,
                 "the carried row's closing level is the opening value, not its start_balance"
    assert_equal BigDecimal("1100"), first.value_close
    assert_equal BigDecimal("0"), first.unexplained,
                 "nothing happened in the period, so nothing is unexplained"
  end

  # The contribution flags say whether a deposit or withdrawal the series
  # counts could not be valued. A position moved between two selected accounts
  # is no contribution, so leaving it unvalued does not make contributions
  # incomplete, on its own day or on the first priced day it settles on. The
  # day is still suppressed for it.
  test "an internal journal on an unpriced day does not make contributions incomplete" do
    other = create_portfolio_account(family: @family)
    day_three = @day_two + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 950, market_flow: -50
    lay_balance account: @account, date: day_three, opening: 950, closing: 950
    lay_balance account: other, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: other, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: other, date: day_three, opening: 1_000, closing: 1_050, market_flow: 50
    security_journal account: @account, date: @day_two, qty: -5, price: 10
    security_journal account: other, date: @day_two, qty: 5, price: 0
    other.holdings.create!(security: security_under_test, date: day_three, qty: 5, price: 10,
                           amount: 50, currency: other.currency)

    rows = daily_returns(account_ids: [ @account.id, other.id ], end_date: day_three).rows

    [ rows.second, rows.last ].each do |row|
      assert row.unvalued_journal, "#{row.date}: the day is still suppressed for the move"
      assert_not row.contribution_journal_unpriced, "#{row.date}: an internal move contributes nothing"
    end
  end

  test "an external journal on an unpriced day makes contributions incomplete" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_500, market_flow: 500
    security_journal account: @account, date: @day_two, qty: 5, price: 0

    second = daily_returns.rows.last

    assert second.unvalued_journal
    assert second.contribution_journal_unpriced, "a position arriving from outside is a contribution left unvalued"
  end

  # A foreign dividend or fee with no rate is short of income or fees, not of
  # contributions; a foreign deposit with no rate is short of contributions.
  test "a foreign dividend or fee with no rate does not make contributions incomplete, a deposit does" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    income_trade account: @account, date: @day_two, amount: 50, currency: "EUR"
    fee_entry account: @account, date: @day_two, amount: 5, currency: "EUR"

    assert daily_returns.rows.last.rate_missing, "the dividend and the fee are still short of a rate"
    assert_not daily_returns.rows.last.contribution_rate_missing

    deposit account: @account, date: @day_two, amount: 500, currency: "EUR"

    assert daily_returns.rows.last.contribution_rate_missing
  end

  # An account joining or leaving the scope moves the net contributions line
  # by its value (composition_flow). With no rate that value converts to
  # nothing, so the line is short of it on that day.
  test "an arrival with no rate makes contributions incomplete" do
    eur = create_portfolio_account(family: @family, currency: "EUR")
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: eur, date: @day_two, opening: 500, closing: 500

    arrival_day = daily_returns(account_ids: [ @account.id, eur.id ]).rows.last

    assert arrival_day.rate_missing
    assert arrival_day.contribution_rate_missing, "the arriving value the line counts converted to nothing"
  end

  test "a departure with no rate makes contributions incomplete" do
    eur = create_portfolio_account(family: @family, currency: "EUR")
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: eur, date: @day_one, opening: 500, closing: 500

    departure_day = Portfolio::DailyReturns.new(
      account_ids: [ @account.id, eur.id ],
      currency: @family.currency,
      period: Period.custom(start_date: @day_one, end_date: @day_two),
      active_until_dates: { eur.id => @day_one }
    ).rows.last

    assert departure_day.contribution_rate_missing, "the departing value the line counts converted to nothing"
  end

  # A departure reports two things apart: its cut-off row was valued at 1:1
  # (the day's figures are unreliable) and its own currency had no rate (the
  # composition_flow the contributions line adds converted to nothing).
  test "a departure at 1:1 with no rate flags the day and the contributions line apart" do
    eur = create_portfolio_account(family: @family, currency: "EUR")
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    cut_off = lay_balance account: eur, date: @day_one, opening: 500, closing: 500, holdings_valued_at_parity: true

    departure_day = lambda do
      Portfolio::DailyReturns.new(
        account_ids: [ @account.id, eur.id ],
        currency: @family.currency,
        period: Period.custom(start_date: @day_one, end_date: @day_two),
        active_until_dates: { eur.id => @day_one }
      ).rows.last
    end

    flagged = departure_day.call
    assert flagged.rate_missing, "the value carried out was built at 1:1"
    assert flagged.contribution_rate_missing, "the value carried out converted to nothing"

    cut_off.update_columns(holdings_valued_at_parity: false)
    unflagged = departure_day.call
    assert_not unflagged.rate_missing, "with no 1:1 mark nothing else flags the departure day"
    assert unflagged.contribution_rate_missing, "the missing rate still leaves the line short"
  end

  # An empty account brings nothing in or out, so with no rate there is no
  # value left unconverted and the line is complete.
  test "an empty arrival with no rate leaves contributions complete" do
    eur = create_portfolio_account(family: @family, currency: "EUR")
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: eur, date: @day_two, opening: 0, closing: 0

    arrival_day = daily_returns(account_ids: [ @account.id, eur.id ]).rows.last

    assert_not arrival_day.contribution_rate_missing, "an arriving balance of zero needs no rate"
  end

  test "an empty departure with no rate leaves contributions complete" do
    eur = create_portfolio_account(family: @family, currency: "EUR")
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: eur, date: @day_one, opening: 0, closing: 0

    departure_day = Portfolio::DailyReturns.new(
      account_ids: [ @account.id, eur.id ],
      currency: @family.currency,
      period: Period.custom(start_date: @day_one, end_date: @day_two),
      active_until_dates: { eur.id => @day_one }
    ).rows.last

    assert_not departure_day.contribution_rate_missing, "a departing balance of zero needs no rate"
  end

  # Nothing values what left: no price on the day and no earlier row.
  test "an unpriced journal out with no earlier holding row makes contributions incomplete" do
    lay_balance account: @account, date: @day_one, opening: 1_500, closing: 1_500
    lay_balance account: @account, date: @day_two, opening: 1_500, closing: 1_000, market_flow: -500
    security_journal account: @account, date: @day_two, qty: -5, price: 0

    second = daily_returns.rows.last

    assert second.contribution_journal_unpriced, "the withdrawal has no value to count"
  end

  # The earlier row prices what left in EUR, which has no rate, so the
  # withdrawal still converts to nothing.
  test "an unpriced partial journal out with no rate for its earlier price makes contributions incomplete" do
    lay_balance account: @account, date: @day_one, opening: 1_500, closing: 1_500
    lay_balance account: @account, date: @day_two, opening: 1_500, closing: 1_000, market_flow: -500
    @account.holdings.create!(security: security_under_test, date: @day_one, qty: 5, price: 100,
                              amount: 500, currency: "EUR")
    security_journal account: @account, date: @day_two, qty: -3, currency: "EUR", price: 0, holding_qty: 2

    second = daily_returns.rows.last

    assert second.contribution_journal_unpriced, "the withdrawal's EUR value converts to nothing"
  end

  # A journal with no quantity is external (no counterpart can match it), so
  # carried to a first priced day in the period it leaves that day's external
  # flow short by units nobody knows. Dated before the period, its own day
  # cannot say so.
  test "a carried journal with no quantity makes contributions incomplete on its first priced day" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_050, market_flow: 50
    journal = security_journal(account: @account, date: @day_one - 1.day, qty: 5, price: 0)
    @account.holdings.create!(security: security_under_test, date: @day_two, qty: 5, price: 10,
                              amount: 50, currency: @account.currency)
    journal.trade.update_columns(qty: nil)

    assert daily_returns.rows.last.contribution_journal_unpriced
  end

  # A journal out after an external arrival is netted against it, and with no
  # zero-priced row to measure by, the carry may hold too little of the
  # arrival: the external flow is short.
  test "a netted carry with no zero priced row makes contributions incomplete" do
    holding_snapshot account: @account, date: @day_one - 3.days, qty: 10, price: 100, cost_basis: 100
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    security_journal account: @account, date: @day_one - 2.days, qty: 5
    security_journal account: @account, date: @day_one - 1.day, qty: -5
    @account.holdings.create!(security: security_under_test, date: @day_two, qty: 10, price: 100,
                              amount: 1_000, currency: @account.currency)

    second = daily_returns.rows.last

    assert second.suppressed
    assert second.contribution_journal_unpriced
  end

  # The same shortfall measured by a zero-priced row: the out nets the
  # arrival to nothing, yet the row still holds the 5 units that came in, so
  # the carry is short of them and so is net contributions.
  test "a netted carry the zero priced row shows to be short makes contributions incomplete" do
    day_three = @day_two + 1.day
    holding_snapshot account: @account, date: @day_one, qty: 5, price: 100, cost_basis: 100
    lay_balance account: @account, date: @day_one, opening: 500, closing: 500
    lay_balance account: @account, date: @day_two, opening: 500, closing: 0, market_flow: -500
    lay_balance account: @account, date: day_three, opening: 0, closing: 500, market_flow: 500
    security_journal account: @account, date: @day_two, qty: 5
    security_journal account: @account, date: @day_two, qty: -5, price: 0, holding_qty: 5
    @account.holdings.create!(security: security_under_test, date: day_three, qty: 5, price: 100,
                              amount: 500, currency: @account.currency)

    third = daily_returns(end_date: day_three).rows.last

    assert third.suppressed, "the netted carry is short of the repriced units"
    assert third.contribution_journal_unpriced, "the 5 units that arrived are missing from contributions"
  end

  # A journal in from outside, carried to its first priced day, is the flow
  # that day counts; with no rate there it is a contribution left unvalued.
  test "a carried external journal with no rate makes contributions incomplete" do
    day_three = @day_two + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_050, market_flow: 50
    security_journal account: @account, date: @day_two, qty: 5, price: 0, currency: "EUR"
    @account.holdings.create!(security: security_under_test, date: day_three, qty: 5, price: 10,
                              amount: 50, currency: "EUR")

    third = daily_returns(end_date: day_three).rows.last

    assert third.contribution_rate_missing
  end

  # Balance::SyncCache converts a holding into the ACCOUNT's currency at the
  # holding's own date; the series then takes the account's currency to the
  # family's at the previous day's rate. A journal has to take the same two
  # steps, or it moves the denominator by a different amount than the
  # position moved the balance. Here 5 EUR-quoted units at 100 reach a GBP
  # account as 400 (EUR->GBP 0.8 that day), and 400 GBP at the previous day's
  # 1.25 is 500 USD. EUR->USD straight across at the previous day's 1.1 read
  # 550, and the other 50 sat in `market` as a loss.
  test "a journalled foreign position converts through the account's currency" do
    gbp = create_portfolio_account(family: @family, currency: "GBP")
    set_rate from: "EUR", to: "GBP", date: @day_two, rate: 0.8
    set_rate from: "GBP", to: "USD", date: @day_one, rate: 1.25
    set_rate from: "GBP", to: "USD", date: @day_two, rate: 1.5
    set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.1
    lay_balance account: gbp, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: gbp, date: @day_two, opening: 1_000, closing: 1_400, market_flow: 400
    security_journal account: gbp, date: @day_two, qty: 5, price: 100, currency: "EUR"

    second = daily_returns(account_ids: [ gbp.id ]).rows.last

    assert_equal BigDecimal("500"), second.external_flow
    assert_equal BigDecimal("0"), second.market
    assert_not second.rate_missing
  end

  # The balance carried the departing units at the previous row's price,
  # converted at THAT row's date (EUR->GBP 0.9 on day zero), and the account
  # currency then converts at the day before the journal like every other
  # flow (GBP->USD 1.25 on day one), so the flow is 5 x 100 x 0.9 x 1.25 =
  # 562.5. The journal day's own 0.8 would read 500, the prior row's
  # GBP->USD 1.6 would read 720, and EUR->USD straight across 550.
  test "an unpriced journal out of a foreign position converts the previous row through the account's currency" do
    gbp = create_portfolio_account(family: @family, currency: "GBP")
    day_zero = @day_one - 1.day
    set_rate from: "EUR", to: "GBP", date: day_zero, rate: 0.9
    set_rate from: "EUR", to: "GBP", date: @day_two, rate: 0.8
    set_rate from: "GBP", to: "USD", date: day_zero, rate: 1.6
    set_rate from: "GBP", to: "USD", date: @day_one, rate: 1.25
    set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.1
    gbp.holdings.create!(security: security_under_test, date: day_zero, qty: 5, price: 100, amount: 500, currency: "EUR")
    lay_balance account: gbp, date: @day_one, opening: 1_450, closing: 1_450
    lay_balance account: gbp, date: @day_two, opening: 1_450, closing: 1_000, market_flow: -450
    security_journal account: gbp, date: @day_two, qty: -5, price: 0, currency: "EUR"

    second = daily_returns(account_ids: [ gbp.id ]).rows.last

    assert_equal BigDecimal("-562.5"), second.external_flow
    assert_equal BigDecimal("0"), second.market
    assert_not second.suppressed
  end

  # A carry is valued from its first priced row, so the same two steps run
  # from that row's date: 5 x 100 x 0.8 (EUR->GBP on day three) x 1.25
  # (GBP->USD on day two) = 500, where EUR->USD on day two read 550 and the
  # day before the journal itself (GBP->USD 1.4 on day one) 560.
  test "a carried foreign journal converts through the account's currency" do
    gbp = create_portfolio_account(family: @family, currency: "GBP")
    day_three = @day_two + 1.day
    set_rate from: "EUR", to: "GBP", date: day_three, rate: 0.8
    set_rate from: "GBP", to: "USD", date: @day_one, rate: 1.4
    set_rate from: "GBP", to: "USD", date: @day_two, rate: 1.25
    set_rate from: "GBP", to: "USD", date: day_three, rate: 1.5
    set_rate from: "EUR", to: "USD", date: @day_two, rate: 1.1
    lay_balance account: gbp, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: gbp, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: gbp, date: day_three, opening: 1_000, closing: 1_400, market_flow: 400
    security_journal account: gbp, date: @day_two, qty: 5, price: 0, currency: "EUR"
    gbp.holdings.create!(security: security_under_test, date: day_three, qty: 5, price: 100, amount: 500, currency: "EUR")

    third = daily_returns(account_ids: [ gbp.id ], end_date: day_three).rows.last

    assert_equal BigDecimal("500"), third.external_flow
    assert_equal BigDecimal("0"), third.market
    assert_not third.suppressed
  end

  # A rate to the family's currency does not stand in for the one into the
  # account's: with no EUR->GBP there is no first step, whatever EUR->USD says.
  test "a journalled foreign position with no rate into the account's currency is flagged" do
    gbp = create_portfolio_account(family: @family, currency: "GBP")
    set_rate from: "GBP", to: "USD", date: @day_one, rate: 1.25
    set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.1
    lay_balance account: gbp, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: gbp, date: @day_two, opening: 1_000, closing: 1_400, market_flow: 400
    security_journal account: gbp, date: @day_two, qty: 5, price: 100, currency: "EUR"

    second = daily_returns(account_ids: [ gbp.id ]).rows.last

    assert second.rate_missing
    assert second.contribution_rate_missing
    assert second.suppressed
  end

  # A position moved between two selected accounts is no contribution, but
  # with no rate into the accounts' currency the move cannot be valued at all,
  # so the day is short of a rate like any other: rate_missing makes
  # Performance withhold the time-weighted figures too, not only the
  # money-weighted ones. Once the rate exists, nothing is flagged.
  test "an internal journal with no rate into its account's currency flags a missing rate, not contributions" do
    source = create_portfolio_account(family: @family, currency: "GBP")
    destination = create_portfolio_account(family: @family, currency: "GBP")
    set_rate from: "GBP", to: "USD", date: @day_one, rate: 1.25
    set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.1
    [ source, destination ].each { |account| lay_balance account: account, date: @day_one, opening: 1_000, closing: 1_000 }
    lay_balance account: source, date: @day_two, opening: 1_000, closing: 560, market_flow: -440
    lay_balance account: destination, date: @day_two, opening: 1_000, closing: 1_440, market_flow: 440
    security_journal account: source, date: @day_two, qty: -5, price: 100, currency: "EUR"
    security_journal account: destination, date: @day_two, qty: 5, price: 100, currency: "EUR"
    ids = [ source.id, destination.id ]

    second = daily_returns(account_ids: ids).rows.last

    assert second.rate_missing, "the move has no rate into the accounts' currency"
    assert_not second.contribution_rate_missing, "an internal move contributes nothing"

    set_rate from: "EUR", to: "GBP", date: @day_two, rate: 0.88

    assert_not daily_returns(account_ids: ids).rows.last.rate_missing, "a convertible internal move is not flagged"
  end

  # The journals' part of external_flow, on days that also carry cash flows,
  # a buy of the same security, income and a fee.
  test "net security transfers sums the journals and leaves every other entry out" do
    day_three = @day_two + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    security_journal account: @account, date: @day_two, qty: 5, price: 100
    deposit account: @account, date: @day_two, amount: 300
    buy_trade account: @account, date: @day_two, qty: 2, price: 100
    income_trade account: @account, date: @day_two, amount: 7
    fee_entry account: @account, date: @day_two, amount: 3
    security_journal account: @account, date: day_three, qty: -2, price: 110
    deposit account: @account, date: day_three, amount: -50

    returns = daily_returns(end_date: day_three)

    assert_equal BigDecimal("280"), returns.net_security_transfers, "500 in, 220 out"
    assert_equal BigDecimal("250"), returns.rows.sum(&:external_flow) - returns.net_security_transfers,
                 "the rest of the external flow is the cash: 300 in, 50 out"
  end

  test "net security transfers counts a journal carried to its first priced day in the period" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    security_journal account: @account, date: @day_one - 1.day, qty: 5, price: 0
    @account.holdings.create!(security: security_under_test, date: @day_two, qty: 5, price: 10,
                              amount: 50, currency: @account.currency)

    assert_equal BigDecimal("50"), daily_returns.net_security_transfers
    assert_equal BigDecimal("0"), daily_returns(end_date: @day_one).net_security_transfers, "not priced yet"
  end

  test "net security transfers leaves out a journal between two accounts of the scope" do
    other = create_portfolio_account(family: @family)
    security_journal account: @account, date: @day_two, qty: -5, price: 100
    security_journal account: other, date: @day_two, qty: 5, price: 100

    assert_equal BigDecimal("0"), daily_returns(account_ids: [ @account.id, other.id ]).net_security_transfers
    assert_equal BigDecimal("500"), daily_returns(account_ids: [ other.id ]).net_security_transfers
  end

  # Balance::BaseCalculator books a journal the holdings show as a non-cash
  # flow, so its value is not in the row's market. The rows below come from the
  # calculator itself.
  test "a transfer the balance booked as a flow is taken out of market once" do
    open_with_cash @account, 1_000
    security_journal account: @account, date: @day_two, qty: 10, price: 100
    calculate_balances @account
    assert_equal BigDecimal("1000"), @account.balances.find_by!(date: @day_two).non_cash_inflows, "the balance booked it"

    second = daily_returns.rows.last

    assert_equal BigDecimal("1000"), second.external_flow
    assert_equal BigDecimal("0"), second.market
    assert_equal BigDecimal("0"), second.unexplained
  end

  test "a transfer out the balance booked as a flow is taken out of market once" do
    open_with_cash @account, 2_000
    held_from_the_open @account, qty: 10, price: 100
    security_journal account: @account, date: @day_two, qty: -10, price: 100
    calculate_balances @account
    assert_equal BigDecimal("1000"), @account.balances.find_by!(date: @day_two).non_cash_outflows, "the balance booked it"

    second = daily_returns.rows.last

    assert_equal BigDecimal("-1000"), second.external_flow
    assert_equal BigDecimal("0"), second.market
    assert_equal BigDecimal("0"), second.unexplained
  end

  # The other security goes from 10 units at 50 to 12 at 55, with 4 bought at
  # 50 and 2 sold at 55: 660 - 500 - 200 + 110 is the market's.
  test "a transfer beside a buy and a sale of another security nets only the transfer" do
    other = Security.create!(ticker: "OTHER", name: "Other")
    open_with_cash @account, 1_500
    held_from_the_open @account, qty: 10, price: 50, security: other
    holding_snapshot account: @account, date: @day_two, qty: 12, price: 55, cost_basis: 50, security: other
    buy_trade(account: @account, date: @day_two, qty: 4, price: 50).entryable.update!(security: other)
    sell_trade account: @account, date: @day_two, qty: 2, price: 55, security: other
    security_journal account: @account, date: @day_two, qty: 10, price: 100
    calculate_balances @account

    second = daily_returns.rows.last

    assert_equal BigDecimal("1000"), second.external_flow
    assert_equal BigDecimal("70"), second.market
    assert_equal BigDecimal("0"), second.unexplained
  end

  # The balance converts the day's flows at its own rate, the previous day's
  # like every start-of-day figure.
  test "a transfer booked in a foreign account is taken out at the rate it is a flow at" do
    euro_account = create_portfolio_account(family: @family, currency: "EUR")
    set_rate(from: "EUR", to: "USD", date: @day_one, rate: 1.1)
    set_rate(from: "EUR", to: "USD", date: @day_two, rate: 1.2)
    open_with_cash euro_account, 1_000
    security_journal account: euro_account, date: @day_two, qty: 10, price: 100
    calculate_balances euro_account

    second = daily_returns(account_ids: [ euro_account.id ]).rows.last

    assert_equal BigDecimal("1100"), second.external_flow
    assert_equal BigDecimal("0"), second.market
    assert_equal BigDecimal("0"), second.unexplained
  end

  test "a move between two selected accounts is no flow and no market move" do
    receiver = create_portfolio_account(family: @family)
    move_between @account, receiver, out_price: 100, in_price: 100

    second = daily_returns(account_ids: [ @account.id, receiver.id ]).rows.last

    assert_equal BigDecimal("0"), second.external_flow
    assert_equal BigDecimal("0"), second.market
    assert_equal BigDecimal("0"), second.unexplained
  end

  test "a move between two selected accounts priced apart keeps the difference in market" do
    receiver = create_portfolio_account(family: @family)
    move_between @account, receiver, out_price: 100, in_price: 105

    second = daily_returns(account_ids: [ @account.id, receiver.id ]).rows.last

    assert_equal BigDecimal("0"), second.external_flow
    assert_equal BigDecimal("50"), second.market
    assert_equal BigDecimal("0"), second.unexplained
  end

  test "a Sweep In day reconciles" do
    open_with_cash @account, 1_000
    sweep account: @account, qty: 10, price: 100, label: "Sweep In"
    calculate_balances @account

    second = daily_returns.rows.last

    assert_equal BigDecimal("1000"), second.external_flow
    assert_equal BigDecimal("0"), second.market
    assert_equal BigDecimal("0"), second.unexplained
  end

  test "a sweep between two selected accounts is no external flow" do
    receiver = create_portfolio_account(family: @family)
    move_between @account, receiver, out_price: 100, in_price: 100, labels: [ "Sweep Out", "Sweep In" ]

    second = daily_returns(account_ids: [ @account.id, receiver.id ]).rows.last

    assert_equal BigDecimal("0"), second.external_flow
    assert_equal BigDecimal("0"), second.market
    assert_equal BigDecimal("0"), second.unexplained
  end

  # Kraken books a conversion inside the account as a sweep of each coin. It is
  # no journal, so a coin with no price that day does not hold the day back.
  test "a dust conversion day is unchanged, unpriced coin included" do
    other = Security.create!(ticker: "OTHER", name: "Other")
    open_with_cash @account, 2_000
    held_from_the_open @account, qty: 10, price: 100
    sweep account: @account, qty: -10, price: 100, label: "Sweep Out", source: "kraken"
    sweep account: @account, qty: 20, price: 0, label: "Sweep In", source: "kraken", security: other
    calculate_balances @account

    second = daily_returns.rows.last

    assert_equal BigDecimal("0"), second.external_flow
    assert_equal BigDecimal("-1000"), second.market
    assert_equal BigDecimal("0"), second.unexplained
    assert_not second.suppressed
  end

  test "a coin bought with fiat through a Kraken conversion is no external flow" do
    open_with_cash @account, 1_000
    @account.entries.create!(name: "Conversion", date: @day_two, amount: 1_000, currency: "USD", source: "kraken",
                             entryable: Transaction.new(investment_activity_label: "Sweep Out"))
    sweep account: @account, qty: 10, price: 100, label: "Sweep In", source: "kraken"
    calculate_balances @account

    second = daily_returns.rows.last

    assert_equal BigDecimal("0"), second.external_flow
    assert_equal BigDecimal("1000"), second.market
  end

  # The balance leaves a transfer Kraken had no price for in market.
  test "a Kraken transfer with no price for its day stays taken out of market" do
    open_with_cash @account, 1_000
    journal = security_journal account: @account, date: @day_two, qty: 10, price: 100
    journal.entryable.update!(extra: { "kraken" => { "price_missing" => true } })
    calculate_balances @account
    assert_equal BigDecimal("0"), @account.balances.find_by!(date: @day_two).non_cash_inflows, "the balance booked no flow"

    second = daily_returns.rows.last

    assert_equal BigDecimal("1000"), second.external_flow
    assert_equal BigDecimal("0"), second.market
    assert_equal BigDecimal("0"), second.unexplained
  end

  # IbkrAccount::HistoricalBalancesSync writes both non-cash flows as 0 and
  # keeps the day's trades out of them.
  test "a journal beside a buy on a row IBKR's equity summary wrote" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 2_000, market_flow: 1_000
    security_journal account: @account, date: @day_two, qty: 10, price: 100
    buy_trade(account: @account, date: @day_two, qty: 5, price: 100)
      .entryable.update!(security: Security.create!(ticker: "OTHER", name: "Other"))

    second = daily_returns.rows.last

    assert_equal BigDecimal("1000"), second.external_flow
    assert_equal BigDecimal("0"), second.market
    assert_equal BigDecimal("0"), second.unexplained
  end

  test "an unpriced transfer carried to its first priced day is a flow there" do
    day_three = @day_two + 1.day
    open_with_cash @account, 1_000
    security_journal account: @account, date: @day_two, qty: 10, price: 0
    holding_snapshot account: @account, date: day_three, qty: 10, price: 100, cost_basis: nil
    calculate_balances @account

    third = daily_returns(end_date: day_three).rows.last

    assert_equal BigDecimal("1000"), third.external_flow
    assert_equal BigDecimal("0"), third.market
    assert_equal BigDecimal("0"), third.unexplained
  end

  # BalanceComponentMigrator wrote the whole change in holdings as the flow on
  # rows older than the components, so they need not match the day's trades.
  test "a day with no journal keeps its market figure" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000, bought: 550, start_non_cash: 100
    buy_trade account: @account, date: @day_two, qty: 5, price: 100

    assert_equal BigDecimal("0"), daily_returns.rows.last.market
  end

  private
    # The other leg of an internal journal out of an arriving account on day
    # two: `qty` units land in @account, priced at 110 there.
    def journal_into_held_account(qty:)
      lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000, start_non_cash: 1_000
      lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000 + qty * 110,
                  market_flow: qty * 110, start_non_cash: 1_000
      security_journal account: @account, date: @day_two, qty: qty, price: 110
    end

    def open_with_cash(account, amount)
      account.entries.create!(name: "Opening balance", date: @day_one, amount: amount, currency: account.currency,
                              entryable: Valuation.new(kind: "opening_anchor"))
    end

    # Held the day before the opening balance too, so day one does not read the
    # position as gained that day.
    def held_from_the_open(account, qty:, price:, security: nil)
      [ @day_one - 1.day, @day_one ].each do |date|
        holding_snapshot account: account, date: date, qty: qty, price: price, cost_basis: price, security: security
      end
    end

    # The rows a sync writes from the entries and holdings laid so far.
    def calculate_balances(*accounts)
      accounts.each do |account|
        rows = Balance::ForwardCalculator.new(account.reload).calculate
        account.balances.insert_all!(rows.map { |row| row.to_h.except(:account) })
      end
    end

    # A journal on day two under one of the labels a position moves without
    # cash by.
    def sweep(account:, qty:, price:, label:, source: nil, security: security_under_test)
      entry = security_journal(account: account, date: @day_two, qty: qty)
      entry.update!(source: source)
      entry.entryable.update!(security: security, investment_activity_label: label)
      holding_snapshot account: account, date: @day_two, qty: [ qty, 0 ].max, price: price, cost_basis: nil, security: security
    end

    # Ten units leave `from`, which held them on day one, for `to` on day two.
    def move_between(from, to, out_price:, in_price:, labels: %w[Transfer Transfer])
      open_with_cash from, 2_000
      open_with_cash to, 1_000
      held_from_the_open from, qty: 10, price: out_price
      sweep account: from, qty: -10, price: out_price, label: labels.first
      sweep account: to, qty: 10, price: in_price, label: labels.last
      calculate_balances from, to
    end

    def daily_returns(account_ids: [ @account.id ], start_date: @day_one, end_date: @day_two, currency: @family.currency)
      Portfolio::DailyReturns.new(
        account_ids: account_ids,
        currency: currency,
        period: Period.custom(start_date: start_date, end_date: end_date)
      )
    end
end
