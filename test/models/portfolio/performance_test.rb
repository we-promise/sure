require "test_helper"

class Portfolio::PerformanceTest < ActiveSupport::TestCase
  include PortfolioReturnsTestHelper
  include SqlQueryCapture

  setup do
    @family = families(:empty) # USD
    @account = create_portfolio_account(family: @family)
    @day_one = Date.new(2026, 3, 2)
    @day_two = Date.new(2026, 3, 3)
  end

  # The textbook case, worked by hand:
  #
  #   sub-period 1: 1,000 grows to 1,100                  -> 1.10
  #   1,000 is then deposited, so 1,100 becomes 2,100
  #   sub-period 2: 2,100 grows to 2,310                  -> 1.10
  #   chained: 1.10 x 1.10 - 1                            = 21.0%
  #
  # The deposit must not appear as performance. A method that let it through
  # would report 131% for a portfolio that returned 21%.
  test "twr matches the hand computed textbook case" do
    build_textbook_case

    assert_in_delta 0.21, performance.twr.to_f, 0.000001
  end

  # A linked account whose history starts after its holdings were bought: its
  # first row opens at 0.0006 of cash and closes with 1,188.11 of positions
  # first priced that day. They arrived, so the period is flat.
  test "twr does not count an arriving account's first priced positions as a gain" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: arriving, date: @day_two, opening: BigDecimal("0.0006"), closing: BigDecimal("1188.1106"),
                market_flow: BigDecimal("1188.11")

    result = performance(account_ids: [ @account.id, arriving.id ])

    assert_not_nil result.twr, "a withheld twr is nil, and nil.to_f would read as the flat 0.0"
    assert_in_delta 0.0, result.twr, 0.000001
  end

  # Two days of history annualised is a number with no meaning:
  # a 21% fortnight compounds to something absurd, and printing it would be
  # presenting an artefact of the arithmetic as a fact about the portfolio.
  #
  # The rule covers BOTH annualised figures, so both are asserted here. The
  # period figures are asserted present in the same breath: a short period
  # withholds the annualisation, never the return.
  test "annualized twr and mwr are nil for periods under a year" do
    build_textbook_case
    deposit account: @account, date: @day_one, amount: 1_000

    result = performance

    assert_not_nil result.twr
    assert_nil result.annualized_twr
    assert_not_nil result.mwr, "the period figure is reported, only its annualisation is withheld"
    assert_nil result.annualized_mwr
  end

  # Daily returns of +10%, -10%, 0 have a sample standard deviation
  # of 0.1 exactly (mean 0, variance (0.01 + 0.01 + 0) / 2). Annualising a
  # CALENDAR-daily series uses sqrt(365), not the trading-day sqrt(252): the
  # balance rows include weekends, so a third of the series is structural zeros
  # and the trading-day convention would overstate the result by about 19%.
  test "volatility annualises calendar daily returns by sqrt 365" do
    day_three = @day_two + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_100, market_flow: 100, start_non_cash: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_100, closing: 990, market_flow: -110
    lay_balance account: @account, date: day_three, opening: 990, closing: 990

    result = performance(end_date: day_three)

    expected = 0.1 * Math.sqrt(365)
    assert_in_delta expected, result.volatility.to_f, 0.0001
    refute_in_delta 0.1 * Math.sqrt(252), result.volatility.to_f, 0.01,
                    "the trading-day convention does not fit a calendar-daily series"
  end

  # Twenty daily returns from closes 1,000 -> 1,010 -> 1,005 -> ... -> 1,085,
  # against a 4% annual risk-free rate, worked by hand (rf_d = 1.04^(1/365) - 1,
  # about 0.000107 a day):
  #
  #   Sharpe  = mean(r - rf_d) / sample sd(r - rf_d) * sqrt(20)         = 1.5890
  #   Sortino = mean(r - rf_d) / sqrt(sum(min(0, r - rf_d)^2) / 19) * sqrt(20)
  #                                                                     = 4.0549
  #
  # Under a year the figures are stated over the period (sqrt of the 20
  # observations), not annualised. The series is short on purpose: the two
  # conventions a long one cannot tell apart differ here at 2 dp --
  # population sd gives a Sharpe of 1.6303, and a downside deviation over the
  # downside days alone gives a Sortino of 2.9418.
  test "sharpe and sortino over a short period follow the pinned conventions" do
    lay_risk_series

    result = performance(end_date: risk_series_end, risk_free_rate: BigDecimal("0.04"))

    assert_equal 20, result.daily_returns.returns.size, "precondition: twenty observations"
    assert_in_delta 1.5890, result.sharpe.to_f, 0.0001
    refute_in_delta 1.6303, result.sharpe.to_f, 0.005, "population sd, / n"
    refute_in_delta 1.6313, result.sharpe.to_f, 0.005, "the risk-free rate left out"
    assert_in_delta 4.0549, result.sortino.to_f, 0.0001
    refute_in_delta 2.9418, result.sortino.to_f, 0.005, "downside deviation over the downside days only"
    refute_in_delta 4.1603, result.sortino.to_f, 0.005, "downside deviation over n, not n - 1"
  end

  # The same returns padded with flat days, each still holding the 1,085, so
  # each still a zero return. 364 days is under a year, so the
  # ratio is stated over the period, sqrt(364); 400 days is annualised with
  # sqrt(365), not sqrt(400). Each side's figure is the other side's scaling's
  # wrong answer.
  test "sharpe and sortino annualise from a year and are stated over the period below it" do
    travel_to @day_one + 500
    lay_risk_series

    under = performance(end_date: @day_one + 363, risk_free_rate: BigDecimal("0.04"))
    assert_equal 364, under.daily_returns.returns.size
    assert_in_delta 0.83016, under.sharpe.to_f, 0.0003
    refute_in_delta 0.83130, under.sharpe.to_f, 0.0003, "annualised under a year"
    assert_in_delta 2.24251, under.sortino.to_f, 0.0003

    over = performance(end_date: @day_one + 399, risk_free_rate: BigDecimal("0.04"))
    assert_in_delta 0.72292, over.sharpe.to_f, 0.0003
    refute_in_delta 0.75679, over.sharpe.to_f, 0.0003, "scaled by the observation count past a year"
    assert_in_delta 1.95235, over.sortino.to_f, 0.0003
  end

  # Days before anything was held have no capital for the risk-free rate to be
  # charged on, so they are left out of both ratios and the period chosen
  # does not change them. Twenty held days up 1.0%, ahead of a 4% annual rate:
  # counted as zero returns, the 345 idle days would turn 0.4378 into -1.6281.
  test "sharpe and sortino are the same over the held days and over a year holding them" do
    lay_risk_series(closes: SMALL_GAIN_CLOSES)

    held = performance(end_date: risk_series_end, risk_free_rate: BigDecimal("0.04"))
    year = performance(start_date: risk_series_end - 364, end_date: risk_series_end, risk_free_rate: BigDecimal("0.04"))

    assert_equal 365, year.daily_returns.returns.size
    [ held, year ].each do |result|
      assert_in_delta 0.4378, result.sharpe.to_f, 0.0001
      assert_in_delta 0.7512, result.sortino.to_f, 0.0001
    end

    assert_equal held.twr, year.twr
    assert_equal held.max_drawdown, year.max_drawdown
  end

  # Everything is withdrawn after ten of the twenty days and paid back in
  # five days later. The days between hold nothing, so the ratios are those of
  # the unbroken series.
  test "an idle gap inside the period is left out of sharpe and sortino" do
    trade_tracked!(@account)
    before, after = RISK_SERIES_CLOSES.each_cons(2).to_a.each_slice(10).to_a
    lay_closes before, from: @day_one, start_non_cash: 1_000
    withdrawal_day = @day_one + 10
    lay_balance account: @account, date: withdrawal_day, opening: 1_050, closing: 0, cash_flow: -1_050
    deposit account: @account, date: withdrawal_day, amount: -1_050
    return_day = withdrawal_day + 5
    lay_balance account: @account, date: return_day, opening: 0, closing: 1_042, cash_flow: 1_050, market_flow: -8
    deposit account: @account, date: return_day, amount: 1_050
    lay_closes after.drop(1), from: return_day + 1

    result = performance(end_date: return_day + 9, risk_free_rate: BigDecimal("0.04"))

    assert_equal 25, result.daily_returns.returns.size
    assert_equal (withdrawal_day...return_day).to_a, result.suppressed_dates
    assert_in_delta 1.5890, result.sharpe.to_f, 0.0001
    assert_in_delta 4.0549, result.sortino.to_f, 0.0001
  end

  # Annualising is decided by the days held, not by the period: both periods
  # here are over a year, with a hundred idle days before the first holding.
  # 364 held days scale by sqrt(364); 365 by sqrt(365).
  test "sharpe and sortino annualise from 365 held days, however long the period" do
    travel_to @day_one + 500
    lay_risk_series

    under = performance(start_date: @day_one - 100, end_date: @day_one + 363, risk_free_rate: BigDecimal("0.04"))
    assert_equal 464, under.daily_returns.returns.size
    assert_in_delta 0.83016, under.sharpe.to_f, 0.0003
    refute_in_delta 0.83130, under.sharpe.to_f, 0.0003, "annualised on the period's length"
    assert_in_delta 2.24251, under.sortino.to_f, 0.0003

    from = performance(start_date: @day_one - 100, end_date: @day_one + 364, risk_free_rate: BigDecimal("0.04"))
    assert_in_delta 0.82812, from.sharpe.to_f, 0.0003
    assert_in_delta 2.23698, from.sortino.to_f, 0.0003
  end

  # A second brokerage synced today has one balance day: its flows are not
  # yet known (flows_known? is false), but nothing in it is a value change
  # posing as return -- DailyReturns prices its arrival as a composition
  # flow. Only a valuation-tracked account withholds the ratios, and
  # time_weighted_supported? likewise declines to blank the portfolio for an
  # account like this.
  test "an account synced today does not withhold sharpe and sortino" do
    lay_risk_series
    today = create_portfolio_account(family: @family)
    lay_balance account: today, date: risk_series_end, opening: 500, closing: 550, market_flow: 50, start_non_cash: 500

    result = performance(account_ids: [ @account.id, today.id ], end_date: risk_series_end, risk_free_rate: BigDecimal("0.04"))

    assert_not result.flows_known?, "precondition: one balance day leaves its flows unknown"
    assert_not result.valuation_tracked_in_scope?
    assert_not_nil result.sharpe
    assert_not_nil result.sortino
  end

  # A period can end after today. The days still to come hold the last value at
  # no return, and as held days they would dilute both ratios.
  test "days after today are left out of sharpe and sortino, and the figures move on with the date" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    lay_risk_series
    travel_to risk_series_end.noon do
      ahead = performance(end_date: risk_series_end + 40, risk_free_rate: BigDecimal("0.04"))
      assert_equal 60, ahead.daily_returns.returns.size
      assert_in_delta 1.5890, ahead.sharpe.to_f, 0.0001
      assert_in_delta 4.0549, ahead.sortino.to_f, 0.0001
    end

    travel_to (risk_series_end + 5).noon do
      later = performance(end_date: risk_series_end + 40, risk_free_rate: BigDecimal("0.04"))
      ended = performance(end_date: risk_series_end + 5, risk_free_rate: BigDecimal("0.04"))
      refute_in_delta 1.5890, later.sharpe.to_f, 0.001
      assert_equal ended.sharpe, later.sharpe, "five more held days, not the entry cached on the twentieth"
    end
  end

  # Rows of zeros have no trade to explain them, so ReturnScope calls the
  # account valued by hand. It has no deposits that could read as return.
  test "an account that stayed empty does not withhold sharpe and sortino" do
    lay_risk_series
    empty = create_portfolio_account(family: @family)
    [ @day_one, @day_two ].each { |date| lay_balance account: empty, date: date, opening: 0, closing: 0 }

    result = performance(account_ids: [ @account.id, empty.id ], end_date: risk_series_end, risk_free_rate: BigDecimal("0.04"))
    assert result.send(:return_scopes).fetch(empty.id).valuation_tracked?, "the premise"
    assert_not result.valuation_tracked_in_scope?
    assert_in_delta 1.5890, result.sharpe.to_f, 0.0001

    # A single day of value inside the period is enough to count, unless it is
    # past the account's cut-off.
    lay_balance account: empty, date: @day_two + 3, opening: 0, closing: 10, revaluation: 10
    with_value = ->(cutoffs) { performance(account_ids: [ @account.id, empty.id ], end_date: risk_series_end, risk_free_rate: BigDecimal("0.04"), active_until_dates: cutoffs) }
    assert with_value.call({}).valuation_tracked_in_scope?
    assert_not with_value.call({ empty.id => @day_two + 1 }).valuation_tracked_in_scope?
  end

  # One balance day in the period is too few for a scope of its own, but the
  # day's move is on a value already held: 1,000 to 1,500 is either a gain or a
  # deposit nobody recorded. On its first day ever, 1,500 is an arrival.
  test "a long-held account valued once in the period withholds sharpe and sortino, a new one does not" do
    lay_risk_series
    old = create_portfolio_account(family: @family)
    lay_balance account: old, date: @day_two, opening: 1_000, closing: 1_500, revaluation: 500
    measured = -> { performance(account_ids: [ @account.id, old.id ], end_date: risk_series_end, risk_free_rate: BigDecimal("0.04")) }
    assert_not measured.call.valuation_tracked_in_scope?, "its first day ever"
    assert_not_nil measured.call.sharpe

    lay_balance account: old, date: @day_one - 60, opening: 1_000, closing: 1_000
    assert measured.call.send(:return_scopes).fetch(old.id).insufficient?, "the premise"
    assert measured.call.valuation_tracked_in_scope?
    assert_nil measured.call.sharpe
    assert_nil measured.call.sortino

    trade_tracked!(old)
    assert_not measured.call.valuation_tracked_in_scope?, "its flows are on record"
  end

  # Rows from before the account's currency changed are not in the series.
  test "balances left in an old currency do not withhold sharpe and sortino" do
    lay_risk_series
    empty = create_portfolio_account(family: @family)
    [ @day_one, @day_two ].each { |date| lay_balance account: empty, date: date, opening: 0, closing: 0 }
    empty.balances.create!(date: @day_two, currency: "EUR", balance: 900, start_non_cash_balance: 900)

    result = performance(account_ids: [ @account.id, empty.id ], end_date: risk_series_end, risk_free_rate: BigDecimal("0.04"))

    assert_not result.valuation_tracked_in_scope?
    assert_in_delta 1.5890, result.sharpe.to_f, 0.0001
  end

  # A valuation-tracked account's deposits move its value and chain as
  # return, so the daily returns are a change in value, not a return on
  # risk. Volatility of that series is still reported; a return-per-risk
  # ratio over it is not.
  test "sharpe and sortino are withheld when any account's flows are unknown" do
    lay_risk_series
    known = performance(end_date: risk_series_end, risk_free_rate: BigDecimal("0.04"))
    assert known.flows_known?
    assert_not_nil known.sharpe
    assert_not_nil known.sortino

    valued = build_valuation_tracked_account
    unknown = performance(account_ids: [ @account.id, valued.id ], end_date: risk_series_end, risk_free_rate: BigDecimal("0.04"))

    assert_not unknown.flows_known?
    assert unknown.valuation_tracked_in_scope?
    assert_not_nil unknown.volatility, "the series itself is still reported"
    assert_nil unknown.sharpe
    assert_nil unknown.sortino
  end

  # Suppressed because its return could not be measured, not because nothing
  # was held: 1,085 was invested on the day an unpriced journal landed, so it
  # stays a zero return, and with a positive rate a day below it. 21
  # observations; left out, the ratios would be 1.5890 and 4.0549.
  test "a held day suppressed for an unpriced journal counts as a zero return in sharpe and sortino" do
    lay_risk_series
    journal_day = risk_series_end + 1
    lay_balance account: @account, date: journal_day, opening: 1_085, closing: 1_585, market_flow: 500
    security_journal account: @account, date: journal_day, qty: 5

    result = performance(end_date: journal_day, risk_free_rate: BigDecimal("0.04"))

    assert result.daily_returns.rows.last.unvalued_journal, "precondition: suppressed for its journal"
    assert_equal [ journal_day ], result.suppressed_dates
    assert_in_delta 1.5836, result.sharpe.to_f, 0.0001
    refute_in_delta 1.5890, result.sharpe.to_f, 0.003, "the day left out"
    assert_in_delta 4.0546, result.sortino.to_f, 0.0001
  end

  # The other suppressed day: day one held nothing, then 1,000 arrived and
  # the twenty returns above follow. Counted as a zero return it would give
  # 1.5836 and 4.0546.
  test "a suppressed day with nothing held is left out of sharpe and sortino" do
    lay_balance account: @account, date: @day_one, opening: 0, closing: 0
    lay_risk_series(from: @day_one + 1, cash_flow_on_first: 1_000)
    deposit account: @account, date: @day_one + 1, amount: 1_000

    result = performance(end_date: risk_series_end + 1, risk_free_rate: BigDecimal("0.04"))

    assert result.daily_returns.rows.first.suppressed, "precondition: day one is suppressed"
    assert_equal 21, result.daily_returns.returns.size
    assert_in_delta 1.5890, result.sharpe.to_f, 0.0001
    refute_in_delta 1.5836, result.sharpe.to_f, 0.003, "the day counted as a zero return"
    assert_in_delta 4.0549, result.sortino.to_f, 0.0001
  end

  # An overdrawn account has no capital of its own at work either, so there is
  # nothing to charge the rate on: a negative denominator is left out as zero is.
  test "days that open overdrawn are left out of sharpe and sortino" do
    lay_risk_series
    overdrawn_day = risk_series_end + 1
    lay_balance account: @account, date: overdrawn_day, opening: 1_085, closing: -115, cash_flow: -1_200
    deposit account: @account, date: overdrawn_day, amount: -1_200

    result = performance(end_date: overdrawn_day + 1, risk_free_rate: BigDecimal("0.04"))

    assert_equal [ -115, -115 ], result.daily_returns.rows.last(2).map { |row| row.denominator.to_i }
    assert_in_delta 1.5890, result.sharpe.to_f, 0.0001
    assert_in_delta 4.0549, result.sortino.to_f, 0.0001
  end

  test "sharpe and sortino are nil without a risk free rate" do
    lay_risk_series

    result = performance(end_date: risk_series_end)

    assert_not_nil result.volatility, "precondition: the series supports the other figures"
    assert_nil result.sharpe
    assert_nil result.sortino
  end

  # A zero rate is a rate, not an unset one.
  test "a zero risk free rate is used, not treated as unset" do
    lay_risk_series

    result = performance(end_date: risk_series_end, risk_free_rate: BigDecimal("0"))

    assert_in_delta 1.6313, result.sharpe.to_f, 0.0001
  end

  # The dollar account alone has both ratios, so only the missing rate can
  # withhold them.
  test "sharpe and sortino are withheld when an exchange rate is missing" do
    lay_risk_series
    eur = create_portfolio_account(family: @family, currency: "EUR")
    trade_tracked!(eur)
    lay_balance account: eur, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: eur, date: @day_two, opening: 1_000, closing: 1_100, market_flow: 100

    result = performance(account_ids: [ @account.id, eur.id ], end_date: risk_series_end, risk_free_rate: BigDecimal("0.04"))

    assert result.rate_missing?
    assert_not result.valuation_tracked_in_scope?
    assert_nil result.sharpe
    assert_nil result.sortino
  end

  # One observation has no sample deviation, as volatility has none. A
  # falling day, so a single shortfall cannot slip through as a figure.
  test "sharpe and sortino are nil below the volatility minimum" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 900, market_flow: -100, start_non_cash: 1_000

    result = performance(end_date: @day_one, risk_free_rate: BigDecimal("0.04"))

    assert_equal 1, result.daily_returns.returns.size
    assert_nil result.volatility
    assert_nil result.sharpe
    assert_nil result.sortino
  end

  # The minimum counts held days, not the series' days: none, then one, then the
  # two they need.
  test "sharpe and sortino need two held days" do
    trade_tracked!(@account)
    day_three = @day_two + 1
    lay_balance account: @account, date: @day_one, opening: 0, closing: 0
    lay_balance account: @account, date: @day_two, opening: 0, closing: 900, cash_flow: 1_000, market_flow: -100
    deposit account: @account, date: @day_two, amount: 1_000
    lay_balance account: @account, date: day_three, opening: 900, closing: 990, market_flow: 90

    empty = create_portfolio_account(family: @family)
    trade_tracked!(empty)
    [ @day_one, @day_two ].each { |date| lay_balance account: empty, date: date, opening: 0, closing: 0 }

    none = performance(account_ids: [ empty.id ], risk_free_rate: BigDecimal("0.04"))
    assert_equal 2, none.daily_returns.returns.size
    assert_nil none.sharpe
    assert_nil none.sortino

    one = performance(risk_free_rate: BigDecimal("0.04"))
    assert_equal 2, one.daily_returns.returns.size
    assert_nil one.sharpe
    assert_nil one.sortino

    two = performance(end_date: day_three, risk_free_rate: BigDecimal("0.04"))
    assert_not_nil two.sharpe
    assert_not_nil two.sortino
  end

  # Nil, never 0 or Infinity, when there is no variation to measure. Every
  # return equal gives no Sharpe, and no Sortino either: a flat portfolio
  # under a positive rate would otherwise print a large negative Sortino
  # beside a missing Sharpe. Sortino is also nil when no return falls short
  # of the rate.
  test "zero deviation gives nil sharpe and sortino" do
    day_three = @day_two + 1
    trade_tracked!(@account)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000, start_non_cash: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_000

    flat = performance(end_date: day_three, risk_free_rate: BigDecimal("0.04"))
    assert_not_nil flat.volatility
    assert flat.flows_known?, "precondition: nil for its deviation, not for unknown flows"
    assert_nil flat.sharpe
    assert_nil flat.sortino, "every day short of the rate by the same amount is no variation"

    flat_at_zero = performance(end_date: day_three, risk_free_rate: BigDecimal("0"))
    assert_nil flat_at_zero.sharpe
    assert_nil flat_at_zero.sortino

    # Three days of +10% each: equal, but not zero, so a variance computed
    # from them leaves a rounding residue (about 3e-34) and a ratio near 1e16.
    steady = create_portfolio_account(family: @family)
    trade_tracked!(steady)
    lay_balance account: steady, date: @day_one, opening: 1_000, closing: 1_100, market_flow: 100, start_non_cash: 1_000
    lay_balance account: steady, date: @day_two, opening: 1_100, closing: 1_210, market_flow: 110
    lay_balance account: steady, date: day_three, opening: 1_210, closing: 1_331, market_flow: 121
    steady_result = performance(account_ids: [ steady.id ], end_date: day_three, risk_free_rate: BigDecimal("0.04"))
    assert steady_result.flows_known?
    assert_nil steady_result.sharpe
    assert_nil steady_result.sortino

    other = create_portfolio_account(family: @family)
    trade_tracked!(other)
    lay_balance account: other, date: @day_one, opening: 1_000, closing: 1_000, start_non_cash: 1_000
    lay_balance account: other, date: @day_two, opening: 1_000, closing: 1_100, market_flow: 100
    rising = performance(account_ids: [ other.id ], risk_free_rate: BigDecimal("0"))
    assert_not_nil rising.sharpe, "precondition: the returns differ"
    assert_nil rising.sortino, "no return falls below a zero rate"
  end

  # The rate is a constructor argument and changes both figures, so it is in
  # the key: a warm entry must not answer for a different rate.
  test "a changed risk free rate is not served from the warm entry" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    lay_risk_series

    first = performance(end_date: risk_series_end, risk_free_rate: BigDecimal("0.04"))
    assert_in_delta 1.5890, first.sharpe.to_f, 0.0001

    second = performance(end_date: risk_series_end, risk_free_rate: BigDecimal("0.02"))
    assert_in_delta 1.6100, second.sharpe.to_f, 0.0001, "the 2% figure, not the cached 4% one"
    assert_in_delta 4.1452, second.sortino.to_f, 0.0001
    refute_equal first.cache_key, second.cache_key
  end

  test "an unset risk free rate leaves the cache key as it was" do
    build_textbook_case

    assert_equal performance.cache_key, performance(risk_free_rate: nil).cache_key
    assert_no_match(/_rf/, performance.cache_key, "no rate adds no segment")
    refute_equal performance.cache_key, performance(risk_free_rate: BigDecimal("0")).cache_key
  end

  # Same portfolio, two questions. TWR asks how the holdings did;
  # MWR asks how the investor did, and rewards or punishes the timing of their
  # own contributions. Averaging or substituting one for the other is the error
  # this row exists to prevent.
  test "mwr differs from twr when flows are unevenly timed" do
    start_date = Date.new(2026, 1, 1)
    mid_date = Date.new(2026, 7, 2)
    end_date = Date.new(2026, 12, 31)

    lay_balance account: @account, date: start_date, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: mid_date, opening: 1_000, closing: 2_000, cash_flow: 1_000
    lay_balance account: @account, date: end_date, opening: 2_000, closing: 2_200, market_flow: 200
    deposit account: @account, date: mid_date, amount: 1_000

    result = performance(start_date: start_date, end_date: end_date)

    # All of the growth lands in the final sub-period: 2,000 -> 2,200.
    assert_in_delta 0.10, result.twr.to_f, 0.000001

    # The investor had 1,000 committed for the year and 1,000 for half of it,
    # so the same 200 of gain is earned on less capital: about 13.5%.
    assert_in_delta 0.1346, result.mwr.to_f, 0.002
    refute_equal result.twr, result.mwr
  end

  # This is the defect the issue's proposed cache key would have
  # shipped. `entries_cache_version` counts entries and their timestamps; a
  # daily price sync rewrites holdings and balances and touches no entry, so a
  # figure cached on it stays stale until the user happens to edit a
  # transaction.
  test "cache key changes when a price sync completes without touching entries" do
    build_textbook_case

    before_key = performance.cache_key
    before_entries_version = @family.entries_cache_version

    @family.update!(latest_sync_completed_at: 1.hour.from_now)
    @family.reload

    assert_equal before_entries_version, @family.entries_cache_version,
                 "the fixture must not touch entries, or this proves nothing"
    refute_equal before_key, Portfolio::Performance.new(
      family: @family, account_ids: [ @account.id ],
      period: Period.custom(start_date: @day_one, end_date: @day_two)
    ).cache_key
  end

  test "annualized twr is reported for a period of a year or more" do
    start_date = Date.new(2026, 1, 1)
    end_date = Date.new(2026, 12, 31)

    lay_balance account: @account, date: start_date, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: end_date, opening: 1_000, closing: 1_100, market_flow: 100

    result = performance(start_date: start_date, end_date: end_date)

    assert_in_delta 0.10, result.twr.to_f, 0.000001
    assert_in_delta 0.10, result.annualized_twr.to_f, 0.001,
                    "a 10% year annualises to 10%"
  end

  test "max drawdown measures the largest peak to trough fall" do
    day_three = @day_two + 1.day
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_200, market_flow: 200
    lay_balance account: @account, date: @day_two, opening: 1_200, closing: 900, market_flow: -300
    lay_balance account: @account, date: day_three, opening: 900, closing: 1_000, market_flow: 100

    result = performance(end_date: day_three)

    # The index peaks at 1.20 and falls to 0.90: a 25% drawdown.
    assert_in_delta 0.25, result.max_drawdown.to_f, 0.000001
  end

  # The name matters: the series is rebased ON a base of 100, and its first point
  # is the level AFTER the first return. There is no 100 in the output, which is
  # why the assertions below start at 110.
  test "the index series is rebased on a base of one hundred and starts after the first return" do
    build_textbook_case

    series = performance.index_series

    assert_equal 2, series.size
    assert_in_delta 110.0, series.first.last.to_f, 0.000001
    assert_in_delta 121.0, series.last.last.to_f, 0.000001
    refute_in_delta 100.0, series.first.last.to_f, 0.000001,
                    "the base itself is not a point in the series"
  end

  # A missing rate carried through to the metric surface: a figure that could not be
  # converted is withheld, not approximated.
  test "every ratio is withheld when an exchange rate is missing" do
    eur = create_portfolio_account(family: @family, currency: "EUR")
    lay_balance account: eur, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: eur, date: @day_two, opening: 1_000, closing: 1_100, market_flow: 100

    result = performance(account_ids: [ eur.id ])

    assert result.rate_missing?
    assert_nil result.twr
    assert_nil result.mwr
    assert_nil result.volatility
    assert_nil result.max_drawdown
    assert_empty result.index_series
  end

  # The account and the family are both USD, so only the balance's own mark
  # says a holding in it was valued at 1:1 for want of a rate.
  test "every ratio is withheld when a balance was built from a holding at 1:1" do
    ordinary = create_portfolio_account(family: @family)
    [ [ @account, true ], [ ordinary, false ] ].each do |account, at_parity|
      lay_balance account: account, date: @day_one, opening: 1_000, closing: 1_000
      lay_balance account: account, date: @day_two, opening: 1_000, closing: 1_100, market_flow: 100,
                  holdings_valued_at_parity: at_parity
    end

    flagged = performance(account_ids: [ @account.id ])
    unflagged = performance(account_ids: [ ordinary.id ])

    assert flagged.rate_missing?
    assert_nil flagged.twr
    assert_not unflagged.rate_missing?, "the same balances without the mark"
    assert_in_delta 0.1, unflagged.twr.to_f, 0.000001
  end

  # A caller that builds a Performance only to read index_series must not pay
  # for income. Income carries a by-security read of its own, so if it rode
  # along in the shared metrics every such caller would run it for a figure it
  # never shows.
  test "income is computed only when it is asked for" do
    build_textbook_case
    subject = performance

    metric_queries = capture_sql_queries { subject.index_series }
    income_queries = capture_sql_queries { subject.income }

    assert_empty metric_queries.grep(/AS security_id/), "reading a return must not run the by-security query"
    assert_equal 1, income_queries.grep(/AS security_id/).size, "asking for income runs it once"
    assert_equal 1, income_queries.grep(/AS value_close/).size,
                 "beside one read of the daily rows of its own, so the total and the attribution are one snapshot"
  end

  # The same withholding for the fee ratio. Fees and income are money and are
  # still reported (see Portfolio::Drivers), but a ratio over a value some of
  # which could not be converted is a percentage of the wrong number.
  #
  # Mixed currencies on purpose: with only the EUR account nothing converts, the
  # average value is zero and the ratio is nil for that reason and not this one.
  # Here the USD account gives it a perfectly good denominator, which is the case
  # where a ratio over only the currencies that converted would be shown.
  test "the fee ratio is withheld when an exchange rate is missing" do
    eur = eur_account_with_fee
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 995, cash_flow: -5
    fee_entry account: @account, date: @day_two, amount: 5

    result = performance(account_ids: [ eur.id, @account.id ])

    assert result.rate_missing?
    assert result.income[:average_value].positive?, "the USD account is a real denominator"
    assert_equal BigDecimal(5), result.income[:fees], "the fees themselves are still reported"
    assert_nil result.income[:fee_ratio]
  end

  # The control for the test above: with the rates present the same fixture has
  # a ratio, so a nil there is the withholding and not an empty fixture.
  test "the fee ratio is reported when the rates are present" do
    eur = eur_account_with_fee
    set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.0
    set_rate from: "EUR", to: "USD", date: @day_two, rate: 1.0

    result = performance(account_ids: [ eur.id ])

    assert_not result.rate_missing?
    assert_in_delta 10 / 995.0, result.income[:fee_ratio].to_f, 0.000001
  end

  # The entry with no rate may be a reinvestment, which would then leave the
  # dividend that paid for it counted as cash.
  test "the reinvested split is not called complete when an exchange rate is missing" do
    eur = eur_account_with_fee

    assert_equal true, performance(account_ids: [ eur.id ]).income[:reinvestment_shortfall]

    set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.0
    set_rate from: "EUR", to: "USD", date: @day_two, rate: 1.0
    assert_equal false, performance(account_ids: [ eur.id ]).income[:reinvestment_shortfall]
  end

  # A rate stored after an instance read its returns: the rows it read are not
  # cached under the key a later instance reads, which computes the income
  # from rows that have the rate. The instance's own income is read at its
  # miss too, so it has the rate -- data newer than its key, never older.
  test "an income read after a rate is stored is not cached under the newer key" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    eur = eur_account_with_fee
    earlier = performance(account_ids: [ eur.id ])

    assert_nil earlier.twr, "precondition: the returns were read with no rate"

    travel 1.minute do
      set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.0
      set_rate from: "EUR", to: "USD", date: @day_two, rate: 1.0
    end

    assert_in_delta 10 / 995.0, earlier.income[:fee_ratio].to_f, 0.000001, "read at the miss, not from the returns' rows"
    later = performance(account_ids: [ eur.id ])
    assert_in_delta 10 / 995.0, later.income[:fee_ratio].to_f, 0.000001
    warm = performance(account_ids: [ eur.id ])
    warm.expects(:income_metrics).never
    assert_in_delta 10 / 995.0, warm.income[:fee_ratio].to_f, 0.000001, "the newer key's cached entry is the income with the rate"
  end

  # Rows read through #daily_returns before the key was taken can predate it.
  # The income entry, like the metrics, is computed from rows built for its
  # own key, not from those.
  test "the income is computed from rows built for its key, not ones read earlier" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    eur = eur_account_with_fee
    result = performance(account_ids: [ eur.id ])

    assert result.daily_returns.rate_missing?, "precondition: the rows were read with no rate"

    travel 1.minute do
      set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.0
      set_rate from: "EUR", to: "USD", date: @day_two, rate: 1.0
    end

    assert_in_delta 10 / 995.0, result.income[:fee_ratio].to_f, 0.000001
    warm = performance(account_ids: [ eur.id ])
    warm.expects(:income_metrics).never
    assert_in_delta 10 / 995.0, warm.income[:fee_ratio].to_f, 0.000001, "a later instance reads the cached entry, which has the rate"
  end

  # A dividend booked after this instance read its returns, with no sync to
  # move the key: the income's total and its attribution have to come from one
  # read, or the cached entry pairs a total without the dividend with an
  # attribution that has it, and says -10 of the income named no security.
  test "the income's total and its attribution come from one read of the data" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    result = performance
    result.twr

    income_trade account: @account, date: @day_two, amount: 10
    income = result.income
    by_security = Portfolio::IncomeBySecurity.from_income(income)

    assert_equal BigDecimal(10), by_security.amount_for(security_under_test)
    assert_equal BigDecimal(0), by_security.unattributed, "the total and the attribution read the same entries"
  end

  # The income does not reuse the series the returns read, even under one
  # key and with nothing changed: its total and its attribution have to be
  # read together, and the query cache would hand back the returns' rows.
  test "the income after the returns reads the series again" do
    eur = eur_account_with_fee
    set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.0
    set_rate from: "EUR", to: "USD", date: @day_two, rate: 1.0
    result = performance(account_ids: [ eur.id ])

    queries = capture_sql_queries do
      result.twr
      result.income
    end

    assert_equal 2, queries.count { |sql| sql.include?("balances_by_date") }
  end

  # The other way round is safe: the income has just read the rows for the same
  # key, and the returns need nothing else from the series.
  test "the returns after the income reuse the series it read" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_100, market_flow: 100
    income_trade account: @account, date: @day_two, amount: 10
    expected = performance.twr
    result = performance

    queries = capture_sql_queries do
      result.income
      assert_equal expected, result.twr
    end

    assert_equal 1, queries.count { |sql| sql.include?("balances_by_date") }
  end

  # Returns already computed keep the rows they came from.
  test "an income read after the returns leaves their series alone" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_100, market_flow: 100
    result = performance
    result.twr
    series = result.daily_returns

    result.income

    assert_same series, result.daily_returns
  end

  # #income is its own cache entry so that asking for it does not pay for the
  # returns, and that has to hold on a cold instance too. It needs one fact the
  # returns also use -- whether a rate is missing -- and reading that from the
  # metrics ran the whole of #compute first: eligibility, the drivers and an
  # XIRR solve, none of which the income reads. The fee ratio is still withheld
  # here, so the flag is read; it is read from the daily returns.
  test "reading the income alone computes none of the returns" do
    eur = eur_account_with_fee
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 995, cash_flow: -5
    fee_entry account: @account, date: @day_two, amount: 5
    result = performance(account_ids: [ eur.id, @account.id ])

    result.expects(:compute).never
    Portfolio::ReturnScope.expects(:resolve_all).never
    Portfolio::Xirr.expects(:new).never

    income = result.income

    assert_equal BigDecimal(5), income[:fees], "the USD fee converts; the EUR one has no rate"
    assert_nil income[:fee_ratio], "the missing rate still withholds the ratio"
  end

  # Regression: the key was built from family, user, accounts and period only,
  # so two instances whose rows genuinely differ shared one cache entry and
  # whichever ran first decided what both saw.
  test "cache key distinguishes different account cut off dates" do
    build_textbook_case
    period = Period.custom(start_date: @day_one, end_date: @day_two)

    without_cutoff = Portfolio::Performance.new(
      family: @family, account_ids: [ @account.id ], period: period
    )
    with_cutoff = Portfolio::Performance.new(
      family: @family, account_ids: [ @account.id ], period: period,
      active_until_dates: { @account.id => @day_one }
    )

    refute_equal without_cutoff.daily_returns.rows.last.value_close,
                 with_cutoff.daily_returns.rows.last.value_close,
                 "the fixture must produce different data, or this proves nothing"
    refute_equal without_cutoff.cache_key, with_cutoff.cache_key
  end

  # Every figure is converted into the family's currency, so changing the
  # currency has to change the key. Otherwise the old key would serve figures
  # converted into the previous currency until an unrelated sync changed it.
  test "cache key changes when the family currency changes" do
    build_textbook_case
    before_key = performance.cache_key

    @family.update!(currency: "EUR")

    refute_equal before_key, Portfolio::Performance.new(
      family: @family, account_ids: [ @account.id ],
      period: Period.custom(start_date: @day_one, end_date: @day_two)
    ).cache_key, "figures converted into USD must not be served to an EUR family"
  end

  # A rate stored or corrected changes every converted figure, and the rate
  # importers touch no family timestamp, so the key has to read the rates'
  # own freshness, as the other FX-converted caches do.
  test "cache key changes when an exchange rate is stored" do
    build_textbook_case
    before_key = performance.cache_key

    travel 1.minute do
      set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.1
    end

    refute_equal before_key, performance.cache_key
  end

  # Refreshing prices rebuilds a linked account's balances in place
  # (HoldingsController#sync_prices runs Balance::Materializer directly),
  # completing no Sync and writing no account, so only the balance rows
  # themselves say the figures changed. A rebuild stamps every row it
  # writes, as the materializer's upsert does.
  test "cache key changes when the accounts' balances are rebuilt without a sync" do
    build_textbook_case
    before_key = performance.cache_key

    travel 1.minute do
      @account.balances.update_all(updated_at: Time.current)
    end

    refute_equal before_key, performance.cache_key
  end

  # A row removed that was not the latest written leaves the latest write
  # where it was; only the count moves.
  test "cache key changes when a balance row is removed" do
    build_textbook_case
    oldest = @account.balances.order(:date).first
    oldest.update_columns(updated_at: 1.day.ago)
    before_key = performance.cache_key

    oldest.delete

    refute_equal before_key, performance.cache_key
  end

  # Two writes inside one second: a key cut to whole seconds would not move,
  # and the figures computed without the second rate would be served on.
  test "cache key changes when a rate is stored within the same second as the previous one" do
    build_textbook_case
    second = Time.zone.parse("2026-11-16 10:00:00")
    ExchangeRate.update_all(updated_at: second - 1.day)
    set_rate(from: "EUR", to: "USD", date: @day_one, rate: 1.1).update_columns(updated_at: second + 0.1)
    before_key = performance.cache_key

    set_rate(from: "GBP", to: "USD", date: @day_one, rate: 1.3).update_columns(updated_at: second + 0.6)

    refute_equal before_key, performance.cache_key
  end

  # A rate stored after an instance has read its rows moves the key. The
  # entry computed on that miss must come from current data, or the stale
  # rows are cached under the newer key and served to every later instance.
  test "a miss after the key has moved recomputes from current rows" do
    eur = create_portfolio_account(family: @family, currency: "EUR")
    lay_balance account: eur, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: eur, date: @day_two, opening: 1_000, closing: 1_100, market_flow: 100
    result = performance(account_ids: [ eur.id ])

    assert result.daily_returns.rate_missing?, "precondition: the rows were read with no rate"

    travel 1.minute do
      set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.0
    end

    assert_not_nil result.twr, "computed from rows that have the rate"
    assert_in_delta 0.10, result.twr.to_f, 0.000001
  end

  # The flow scope is the accounts themselves (see Portfolio::DailyReturns),
  # so there is no second set to pass, and none to key the cache on.
  test "the flow scope cannot be widened beyond the accounts measured" do
    assert_raises(ArgumentError) do
      Portfolio::Performance.new(
        family: @family, account_ids: [ @account.id ],
        period: Period.custom(start_date: @day_one, end_date: @day_two),
        scope_account_ids: [ @account.id, create_portfolio_account(family: @family).id ]
      )
    end
  end

  test "an empty scope reports nothing rather than raising" do
    result = performance(account_ids: [])

    refute result.any?
    assert_nil result.twr
  end

  # Eligibility at the scope level. The account's value moved by revaluation only, so
  # nothing records what was paid in. Over a year an XIRR of its opening and
  # closing values solves to 20%, a figure the records do not support.
  test "mwr is withheld when an account in the scope is valuation tracked" do
    start_date = Date.new(2026, 1, 1)
    end_date = Date.new(2026, 12, 31)
    lay_balance account: @account, date: start_date, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: end_date, opening: 1_000, closing: 1_200, revaluation: 200

    result = performance(start_date: start_date, end_date: end_date)

    assert_in_delta 0.20, result.twr.to_f, 0.000001, "the value return is still reportable"
    assert_nil result.mwr
  end

  # The chained figure removes only the flows it knows about. A valuation-tracked
  # account has none on record, so a deposit into it moves its stated value and
  # chains as return: the aggregate cannot be called time-weighted once any
  # account in it is valuation tracked.
  test "flows are known only when no account in the scope is valuation tracked" do
    build_textbook_case
    valued = build_valuation_tracked_account

    assert performance.flows_known?, "every account records its flows"
    refute performance(account_ids: [ @account.id, valued.id ]).flows_known?,
           "one valuation-tracked account makes the scope's flows unknown"
    refute performance(account_ids: [ valued.id ]).flows_known?
  end

  # An account with no balances in the period has nothing chained, so it cannot
  # turn the label either.
  test "an account with no balances in the period does not make the flows unknown" do
    build_textbook_case
    empty = create_portfolio_account(family: @family)

    assert performance(account_ids: [ @account.id, empty.id ]).flows_known?
  end

  # An account with one balance day is not valuation tracked -- ReturnScope
  # cannot classify it -- but it still feeds the chained figures (its arrival
  # is a composition flow), and one day does not show whether its flows are
  # on record. Its flows are not known, so the scope's are not either.
  test "an account with one balance day beside a trade-tracked one makes the flows unknown" do
    build_textbook_case
    one_row = create_portfolio_account(family: @family)
    lay_balance account: one_row, date: @day_two, opening: 500, closing: 550, market_flow: 50

    assert performance.flows_known?, "the trade-tracked account alone records its flows"
    mixed = performance(account_ids: [ @account.id, one_row.id ])
    assert_not_nil mixed.twr, "the one-day account does not withhold the chained figure"
    refute mixed.flows_known?, "so the chained figure is not labelled time-weighted"
  end

  # The rule must not overreach: an account with no balances in the period
  # contributes nothing, so it cannot make the scope's flows unknown.
  test "an account with no balances in the period does not withhold mwr" do
    start_date = Date.new(2026, 1, 1)
    mid_date = Date.new(2026, 7, 2)
    end_date = Date.new(2026, 12, 31)
    lay_balance account: @account, date: start_date, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: mid_date, opening: 1_000, closing: 2_000, cash_flow: 1_000
    lay_balance account: @account, date: end_date, opening: 2_000, closing: 2_200, market_flow: 200
    deposit account: @account, date: mid_date, amount: 1_000
    empty = create_portfolio_account(family: @family)

    result = performance(account_ids: [ @account.id, empty.id ], start_date: start_date, end_date: end_date)

    assert_in_delta 0.1346, result.mwr.to_f, 0.002
  end

  # No rows in the period is not the same as holding nothing: an account
  # whose last row predates the period carries that balance into every day.
  # It still does not withhold the figure. With no row in the period nothing
  # was applied to it there, so its value is constant capital that cannot
  # hide a flow, and the figure is the scope's return on all of it.
  test "an account carrying a balance into the period with no rows in it does not withhold mwr" do
    start_date = Date.new(2026, 1, 1)
    mid_date = Date.new(2026, 7, 2)
    end_date = Date.new(2026, 12, 31)
    lay_balance account: @account, date: start_date, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: mid_date, opening: 1_000, closing: 2_000, cash_flow: 1_000
    lay_balance account: @account, date: end_date, opening: 2_000, closing: 2_200, market_flow: 200
    deposit account: @account, date: mid_date, amount: 1_000
    carried = create_portfolio_account(family: @family)
    lay_balance account: carried, date: start_date - 10.days, opening: 9_000, closing: 9_000

    alone = performance(start_date: start_date, end_date: end_date)
    with_carried = performance(account_ids: [ @account.id, carried.id ], start_date: start_date, end_date: end_date)

    assert_equal BigDecimal("11200"), with_carried.drivers[:value_close], "precondition: the carried balance is in the figure"
    assert_not_nil with_carried.mwr
    assert_operator with_carried.mwr, :<, alone.mwr, "the same 200 gain over 9,000 more capital"
    assert_in_delta 0.0190, with_carried.mwr.to_f, 0.0005
  end

  # A single day is one row. The money-weighted figure needs at least two:
  # the close is dated the day after the last row, so a span exists, but one
  # day gives Newton too little to solve, and it would otherwise return its
  # 10% starting guess as the answer.
  test "a one day period has no money weighted return" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    buy_trade account: @account, date: @day_one, qty: 1, price: 10

    result = performance(start_date: @day_one, end_date: @day_one)

    assert_nil result.mwr
  end

  # Regression. DailyReturns compacts active_until_dates, so `{ id => nil }` is
  # valid input meaning "no cut-off". The cache key read the RAW hash and called
  # nil.to_date on it, raising NoMethodError before any metric was computed --
  # and a cache key is on the path of every figure, so nothing would have worked.
  test "a nil cut off date is a key, not a crash" do
    period = Period.custom(start_date: @day_one, end_date: @day_two)

    nil_cutoff = Portfolio::Performance.new(
      family: @family, account_ids: [ @account.id ], period: period,
      active_until_dates: { @account.id => nil }
    )
    none = Portfolio::Performance.new(family: @family, account_ids: [ @account.id ], period: period)

    assert_equal none.cache_key, nil_cutoff.cache_key,
                 "a nil cut-off means no cut-off, so it is the same scope and may share an entry"
  end

  # Composition flows at the metric surface. Both accounts are trade-tracked, so the
  # money-weighted return is supported. The flat account holds 1,000 throughout;
  # Arriving appears on day two holding 500. Nothing gained or lost value, so
  # both returns are zero. Reading the arrival as return reported a 50% TWR and
  # an MWR near 1e15.
  test "twr and mwr of a flat portfolio stay zero when an account arrives" do
    day_three = @day_two + 1.day
    arriving = create_portfolio_account(family: @family)
    buy_trade account: @account, date: @day_one - 30, qty: 1, price: 1
    buy_trade account: arriving, date: @day_one - 30, qty: 1, price: 1
    [ @day_one, @day_two, day_three ].each { |date| lay_balance account: @account, date: date, opening: 1_000, closing: 1_000 }
    [ @day_two, day_three ].each { |date| lay_balance account: arriving, date: date, opening: 500, closing: 500 }

    result = performance(account_ids: [ @account.id, arriving.id ], end_date: day_three)

    assert_not_nil result.twr
    assert_in_delta 0.0, result.twr.to_f, 0.000001, "money arriving in the scope is not a return"
    assert_not_nil result.mwr, "both accounts are trade-tracked, so the figure is supported"
    assert_in_delta 0.0, result.mwr.to_f, 0.000001
  end

  # The flat account holds 1,000; Leaving holds 10 and is
  # cut off after day two. Nothing gained or lost value. Treating the departure
  # as an investor loss reported an MWR of about -84% over three days.
  test "twr and mwr of a flat portfolio stay zero when an account leaves" do
    day_three = @day_two + 1.day
    leaving = create_portfolio_account(family: @family)
    buy_trade account: @account, date: @day_one - 30, qty: 1, price: 1
    buy_trade account: leaving, date: @day_one - 30, qty: 1, price: 1
    [ @day_one, @day_two, day_three ].each { |date| lay_balance account: @account, date: date, opening: 1_000, closing: 1_000 }
    [ @day_one, @day_two ].each { |date| lay_balance account: leaving, date: date, opening: 10, closing: 10 }

    result = Portfolio::Performance.new(
      family: @family, account_ids: [ @account.id, leaving.id ],
      period: Period.custom(start_date: @day_one, end_date: day_three),
      active_until_dates: { leaving.id => @day_two }
    )

    assert_not_nil result.twr
    assert_in_delta 0.0, result.twr.to_f, 0.000001
    assert_not_nil result.mwr, "both accounts are trade-tracked, so the figure is supported"
    assert_in_delta 0.0, result.mwr.to_f, 0.000001, "money leaving the scope is not an investor loss"
  end

  # Time-weighted figures need some account in the scope with two or more
  # balance days. Here the only account has one, so every time-weighted
  # figure is withheld. An account with one day beside one with more does not
  # withhold them (see the next test).
  test "time weighted figures are withheld when an account in the scope has one balance day" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_100, market_flow: 100

    result = performance

    assert_nil result.twr, "a single balance day supports no return (was 10%)"
    assert_nil result.annualized_twr
    assert_nil result.volatility
    assert_nil result.max_drawdown
    assert_empty result.index_series
  end

  # A new brokerage synced today: its first balance row is the period's last
  # day. Since composition flows, DailyReturns prices that arrival inside the
  # aggregate, so it is not a reason to withhold the whole scope's figures:
  #
  #   day two: value_open 1,000, arrival +500, value_close 1,010 + 550
  #   r = 1,560 / (1,000 + 500) - 1 = 4%
  #
  # Withheld, every period ending today showed no return for the whole
  # portfolio until tomorrow's sync. (Before composition flows the arrival read
  # as a 56% day, which is what the veto was guarding against.)
  test "an account synced today with one balance day does not withhold the scope's time weighted figures" do
    one_row = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_010, market_flow: 10
    lay_balance account: one_row, date: @day_two, opening: 500, closing: 550, market_flow: 50, start_non_cash: 500

    result = performance(account_ids: [ @account.id, one_row.id ])

    assert_in_delta 0.04, result.twr.to_f, 0.000001
    assert_not_nil result.volatility
    assert_equal 2, result.index_series.size
    # Its flows over that one day are not known to be trades, so the
    # money-weighted figure stays withheld (ReturnScope cannot classify an
    # account with fewer than two balance days).
    assert_nil result.mwr
  end

  # The empty-account carve-out below must not swallow the whole scope. With
  # no account holding a balance, DailyReturns still emits a row per calendar
  # day, every one zero, and chaining them reads as a 0% return and a flat
  # index -- a figure for a portfolio that held nothing.
  test "time weighted figures are withheld when no account holds a balance in the period" do
    empty = create_portfolio_account(family: @family)

    result = performance(account_ids: [ @account.id, empty.id ])

    assert result.any?, "the period still has its calendar rows"
    assert_nil result.twr, "nothing was held, so nothing was returned (was 0%)"
    assert_nil result.volatility
    assert_nil result.max_drawdown
    assert_empty result.index_series
  end

  # Eligibility reads the same window DailyReturns does. The account has two
  # balance days in the period, but its cut-off is the first, so the series
  # holds one day of it and that supports no return. Counted over the whole
  # period, it passed and the chained zero of its departure day was quoted.
  test "a cut-off that leaves one in-window balance day withholds time weighted figures" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_010, market_flow: 10

    uncut = performance
    cut = Portfolio::Performance.new(
      family: @family, account_ids: [ @account.id ],
      period: Period.custom(start_date: @day_one, end_date: @day_two),
      active_until_dates: { @account.id => @day_one }
    )

    assert_in_delta 0.01, uncut.twr.to_f, 0.000001, "without the cut-off the account supports a return"
    assert_nil cut.twr, "one day in the window supports none"
    assert_empty cut.index_series
  end

  # The rule must not overreach, mirroring the MWR carve-out: an account with no
  # balance rows in the period contributes nothing and cannot make the figure
  # unsupported.
  test "an account with no balance rows in the period does not withhold time weighted figures" do
    empty = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_010, market_flow: 10

    result = performance(account_ids: [ @account.id, empty.id ])

    assert_in_delta 0.01, result.twr.to_f, 0.000001
  end

  # No annualisation below a year, applied to the money-weighted return. The
  # same flows read annually give 603.36 -- 60,336% -- for a gain of a few
  # percent over two days, which is an extrapolation of the
  # period, not a figure the assets earned. GIPS is explicit that a return for a
  # period under a year must not be annualised. The deposit is dated before the
  # period so the account is trade-tracked without adding an in-period flow.
  test "the money weighted return is the return over the period, not annualised" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_035.7143, market_flow: 35.7143
    deposit account: @account, date: @day_one - 10.days, amount: 1_000

    result = performance

    assert_in_delta 0.035714, result.mwr.to_f, 0.00001,
                    "the figure is the 3.5714% the period returned, not its annualisation"
    assert_nil result.annualized_mwr,
               "a period under a year has no annualised money-weighted return"
  end

  # A total loss annualises differently on each side:
  #
  #   twr  -> -1 exactly, so growth is 0, its root is 0, and the annualised
  #           figure is -1 too: everything lost over any span is still
  #           everything lost.
  #   mwr  -> nil before annualisation is even reached. A total loss leaves no
  #           terminal value, so the flow series never changes sign and XIRR
  #           has nothing to solve. The `chained.nil?` branch answers first.
  test "a total loss annualises to -1 on the time-weighted side and to nothing on the money-weighted" do
    start_date = Date.new(2026, 1, 1)
    end_date = Date.new(2026, 12, 31)

    lay_balance account: @account, date: start_date, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: end_date, opening: 1_000, closing: 0, market_flow: -1_000
    deposit account: @account, date: start_date + 5, amount: 1

    result = performance(start_date: start_date, end_date: end_date)

    assert_equal BigDecimal(-1), result.twr, "everything was lost"
    assert_equal BigDecimal(-1), result.annualized_twr, "growth is zero, and its root is zero"
    assert_nil result.mwr, "no terminal value means no sign change for XIRR to solve"
    assert_nil result.annualized_mwr
  end

  # A day that closes below zero chains past -1: growth is negative, and a
  # negative has no real fractional root.
  test "a loss of more than everything has no annualised time-weighted return" do
    start_date = Date.new(2026, 1, 1)
    end_date = Date.new(2026, 12, 31)

    lay_balance account: @account, date: start_date, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: end_date, opening: 1_000, closing: -500, market_flow: -1_500

    result = performance(start_date: start_date, end_date: end_date)

    assert_equal BigDecimal("-1.5"), result.twr, "precondition: the chain passed -1"
    assert_nil result.annualized_twr
  end

  # The money-weighted figure is "the return over the period", and for capital present throughout it
  # is. For capital that arrives mid-period it is not the holding-period figure,
  # and the gap is large enough that a reader has to be told.
  #
  # The rate is solved per unit of the period's OWN span, so money at work for
  # half the period is discounted over half a unit: 10% over half a unit
  # compounds to (1.10)^2 - 1 = 21% per unit. The time-weighted figure reports
  # the 10% the assets earned. Neither is wrong; they answer different
  # questions, and this pins the difference so the choice cannot drift silently.
  test "money weighted extrapolates capital that arrives mid period, and time weighted does not" do
    start_date = Date.new(2026, 1, 1)
    arrival = Date.new(2026, 7, 2)
    end_date = Date.new(2026, 12, 31)

    lay_balance account: @account, date: start_date, opening: 0, closing: 0
    lay_balance account: @account, date: arrival, opening: 0, closing: 1_000, cash_flow: 1_000
    lay_balance account: @account, date: end_date, opening: 1_000, closing: 1_100, market_flow: 100
    deposit account: @account, date: arrival, amount: 1_000

    result = performance(start_date: start_date, end_date: end_date)

    assert_in_delta 0.10, result.twr.to_f, 0.000001,
                    "the assets earned 10%, and that is the holding-period figure"
    assert_in_delta 0.21, result.mwr.to_f, 0.005,
                    "an IRR per unit time extrapolates the idle half of the period"
    assert_operator result.mwr.to_f, :>, result.twr.to_f,
                    "if these ever converge the solver stopped solving per unit span"
  end

  # The other side of the boundary: at a year or more the annualised figure is
  # reported, and it is exactly the annual rate the same flows produce.
  #
  # The tolerance on mwr is tight on purpose. The closing value is dated at the
  # end of the last row's day, so a 365-day period spans 365 days and the rate
  # is the annual one: 0.13462698. Dated at the last row's own date instead the
  # series spans 364 days and the rate is 0.13475242 -- 1.25e-4 out, which this
  # delta rejects and a loose one would wave through.
  test "the annualised money weighted return is reported at a year or more" do
    start_date = Date.new(2026, 1, 1)
    mid_date = Date.new(2026, 7, 2)
    end_date = Date.new(2026, 12, 31)

    lay_balance account: @account, date: start_date, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: mid_date, opening: 1_000, closing: 2_000, cash_flow: 1_000
    lay_balance account: @account, date: end_date, opening: 2_000, closing: 2_200, market_flow: 200
    deposit account: @account, date: mid_date, amount: 1_000

    result = performance(start_date: start_date, end_date: end_date)

    assert_in_delta 0.13462698, result.mwr.to_f, 0.000001,
                    "a 365-day period spans 365 days, so the period rate is the annual rate"

    assert_not_nil result.annualized_mwr, "365 days reaches MIN_DAYS_FOR_ANNUALISATION"
    assert_in_delta result.mwr.to_f, result.annualized_mwr.to_f, 1e-9,
                    "annualising a rate already measured over a year returns it unchanged"
  end

  # Eligibility used to cost up to four queries per account, and both supported?
  # methods paid it separately on the same uncached path. The property is that
  # the count does not grow with the account count, so that is what is asserted
  # rather than a number I have to keep in my head: three resolution queries
  # plus the Account load the call site has always done.
  test "eligibility for many accounts is resolved in a fixed number of queries" do
    few = performance(account_ids: 2.times.map { build_valuation_tracked_account }.map(&:id))
    many = performance(account_ids: 6.times.map { build_valuation_tracked_account }.map(&:id))

    few_queries = capture_sql_queries { few.send(:return_scopes) }
    many_queries = capture_sql_queries { many.send(:return_scopes) }

    assert_equal few_queries.size, many_queries.size,
                 "resolution must not grow with the account count: 2 accounts took " \
                 "#{few_queries.size}, 6 took #{many_queries.size}"
    assert_operator many_queries.size, :<=, 4,
                    "expected the account load plus three resolution queries, got #{many_queries.size}"
  end

  # The second call site. It reads only balance_days, so it cost 1 + N rather
  # than 1 + 4N, and it now shares the resolution with money_weighted_supported?.
  test "both supported checks share one eligibility resolution" do
    accounts = 3.times.map { build_valuation_tracked_account }
    subject = performance(account_ids: accounts.map(&:id))

    first = capture_sql_queries { subject.send(:time_weighted_supported?) }
    # The other call site, not the same one twice: this is what proves the two
    # share a resolution rather than each memoising its own.
    shared = ActiveRecord::Base.uncached do
      capture_sql_queries { subject.send(:money_weighted_supported?, Array.new(2) { Struct.new(:unvalued_journal).new(false) }) }
    end

    assert_operator first.size, :<=, 4
    assert_empty shared,
                 "money_weighted_supported? reads the resolution time_weighted_supported? already paid for"
  end

  # Opening value out, a withdrawal back, a later deposit out and the closing
  # value back: the flows change sign three times, so more than one rate can
  # solve them (Portfolio::Xirr, MULTIPLE ROOTS). The figure is still quoted,
  # and it is the rate Portfolio::Xirr gives for exactly these flows; what
  # changes is that it now says it may be one of several.
  test "an ambiguous money-weighted series is flagged" do
    build_ambiguous_case

    result = performance(end_date: ambiguous_end_date)

    assert result.money_weighted_return_ambiguous?
    assert_equal Portfolio::Xirr.rate(ambiguous_flows, days_per_unit: 3), result.mwr,
                 "the flag travels with the rate; the rate itself is unchanged"
  end

  # The control: deposit-then-growth changes sign once, so its rate is unique.
  test "a single-sign-change series is not flagged" do
    build_textbook_case

    result = performance

    assert_not_nil result.mwr
    assert_not result.money_weighted_return_ambiguous?
  end

  # The hedge belongs beside a figure. Whenever the rate is withheld there is
  # no figure to hedge, so the flag is false -- including when the flows that
  # were NOT solved would have read as ambiguous, which is the case each of
  # these is built on.
  test "a withheld money-weighted return is not flagged" do
    build_ambiguous_case

    [ Portfolio::Xirr::ConvergenceError, Portfolio::Xirr::NoSignChangeError, Portfolio::Xirr::NoDurationError ].each do |error|
      Portfolio::Xirr.any_instance.stubs(:rate).raises(error)
      result = performance(end_date: ambiguous_end_date)

      assert_nil result.mwr, "#{error.name.demodulize} withholds the rate"
      assert_not result.money_weighted_return_ambiguous?, "#{error.name.demodulize}: no rate, no hedge"
    ensure
      Portfolio::Xirr.any_instance.unstub(:rate)
    end

    unsupported = performance(account_ids: [ @account.id, build_valuation_tracked_account.id ], end_date: ambiguous_end_date)
    assert_nil unsupported.mwr, "a valuation-tracked account withholds the rate"
    assert_not unsupported.money_weighted_return_ambiguous?

    eur = create_portfolio_account(family: @family, currency: "EUR")
    build_ambiguous_case(account: eur)
    missing_rate = performance(account_ids: [ eur.id ], end_date: ambiguous_end_date)
    assert missing_rate.rate_missing?
    assert_nil missing_rate.mwr
    assert_not missing_rate.money_weighted_return_ambiguous?
  end

  # The flag is part of the cached figures, so a warm read has to carry it --
  # and the version has to have moved, because entries written before the flag
  # existed have no `mwr_ambiguous` and would read as false.
  test "the cached metrics carry the ambiguity flag" do
    build_ambiguous_case
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)

    assert performance(end_date: ambiguous_end_date).money_weighted_return_ambiguous?, "the cold read computes it"

    warm = performance(end_date: ambiguous_end_date)
    warm.expects(:compute).never
    assert warm.money_weighted_return_ambiguous?, "the warm read is served from the cache with the flag intact"

    assert_includes warm.cache_key, "_#{Portfolio::Performance::CACHE_VERSION}_"
    refute_equal "v7", Portfolio::Performance::CACHE_VERSION, "v7 entries were cached without the flag"
    refute_equal "v8", Portfolio::Performance::CACHE_VERSION, "v8 entries were cached before family scoping and the one-day TWR change"
    refute_equal "v9", Portfolio::Performance::CACHE_VERSION, "v9 drivers left a trade's commission in market"
    refute_equal "v10", Portfolio::Performance::CACHE_VERSION, "v10 entries predate income by security, so their income has no by_security"
    refute_equal "v11", Portfolio::Performance::CACHE_VERSION, "v11 entries converted a foreign journal in one step"
    refute_equal "v12", Portfolio::Performance::CACHE_VERSION, "v12 entries read a transfer leg with a pending counterpart as internal"
    refute_equal "v14", Portfolio::Performance::CACHE_VERSION, "v14 entries were cached without flows_known"
    refute_equal "v15", Portfolio::Performance::CACHE_VERSION, "v15 entries counted a one-day account's flows as known"
    refute_equal "v16", Portfolio::Performance::CACHE_VERSION, "v16 entries counted an account's first priced positions as a gain"
    refute_equal "v17", Portfolio::Performance::CACHE_VERSION, "v17 entries counted a first row's sale with no holdings row as a gain"
    refute_equal "v23", Portfolio::Performance::CACHE_VERSION, "v23 entries were cached without sharpe and sortino"
  end

  test "the cached metrics carry whether the flows are known" do
    build_textbook_case
    valued = build_valuation_tracked_account
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)

    refute performance(account_ids: [ @account.id, valued.id ]).flows_known?, "the cold read computes it"

    warm = performance(account_ids: [ @account.id, valued.id ])
    warm.expects(:compute).never
    refute warm.flows_known?, "the warm read is served from the cache with the flag intact"
  end

  # End to end, with nothing set by hand between the layers. Every other
  # journal test lays the balance row's market flow itself, so it assumes the
  # two valuations of the arriving position agree rather than checking it:
  # Balance::BaseCalculator books the journal's value as market movement from
  # the holdings it materialises, and DailyReturns values the same journal as
  # an external flow from the same holding's price and takes it back out of
  # market. If those two numbers ever differ, `unexplained` carries the gap.
  #
  # So the journal arrives through the real Balance::Materializer: 1,000 cash,
  # five units journalled in at 100 on day two, the price 110 on day three.
  # The arrival is a flow and earns nothing; day three earns 50 on 1,500.
  test "a journal through the real balance calculator is valued once, and the drivers reconcile" do
    day_three = @day_two + 1.day
    @account.entries.create!(
      name: "Opening balance", date: @day_one - 1.day, amount: 1_000, currency: "USD",
      entryable: Valuation.new(kind: "opening_anchor")
    )
    Security::Price.create!(security: security_under_test, date: @day_two, price: 100, currency: "USD")
    Security::Price.create!(security: security_under_test, date: day_three, price: 110, currency: "USD")
    security_journal account: @account, date: @day_two, qty: 5

    Balance::Materializer.new(@account, strategy: :forward).materialize_balances

    booked = @account.balances.find_by!(date: @day_two, currency: "USD")
    result = performance(end_date: day_three)
    journal_day = result.daily_returns.rows.find { |row| row.date == @day_two }

    assert_equal BigDecimal(500), booked.net_market_flows, "the calculator books the arrival as market movement"
    assert_equal booked.net_market_flows, journal_day.external_flow,
                 "and DailyReturns values the same journal at the same 500"
    assert_not journal_day.suppressed
    assert_equal BigDecimal(0), journal_day.market, "so the arrival is a flow and not a gain"

    drivers = result.drivers
    assert_equal BigDecimal(0), drivers[:unexplained], "the two valuations agree: #{drivers.inspect}"
    assert_equal BigDecimal(500), drivers[:external_net]
    assert_equal BigDecimal(50), drivers[:market]
    assert_equal 0, drivers[:suppressed_days]
    assert_in_delta 50 / 1_500.0, result.twr.to_f, 0.000001, "the journal earns nothing; the price move does"
  end

  # Chaining multiplies one daily factor into the level each day, and a daily
  # return is a quotient (close / denominator) carrying dozens of digits. A
  # BigDecimal product keeps every digit of both sides, so an unrounded level
  # grows by that many digits a day: two years of daily returns left the
  # time-weighted return and each index point near 28,000 significant digits,
  # drawdown dividing those numbers took most of a second, and the cached
  # metrics for one account reached 10 MB.
  #
  # With no flows the chain telescopes to last close / first open - 1, which
  # gives an oracle that does not use the chain at all.
  test "two years of daily returns keep a bounded precision and a small cached payload" do
    start_date = Date.new(2024, 3, 1)
    # 734 days: off the eleven-day cycle of the moves below, so the period
    # ends away from where it started and the return is not zero.
    end_date = start_date + 733
    opening = BigDecimal("1000")
    first_open = opening

    (start_date..end_date).each_with_index do |date, i|
      market = BigDecimal((((i * 7) % 11) - 5).to_s) * BigDecimal("1.37")
      lay_balance account: @account, date: date, opening: opening, closing: opening + market, market_flow: market,
                  start_non_cash: opening
      opening += market
    end

    result = performance(start_date: start_date, end_date: end_date)
    expected_twr = (opening / first_open) - 1
    assert_not expected_twr.zero?, "precondition: the period must have a return to check"

    assert_in_delta expected_twr.to_f, result.twr.to_f, 1e-12,
                    "rounding each level must not move the figure"
    assert_operator result.twr.precision, :<=, 30,
                    "a return needs no more significant digits than a fraction can show"
    assert result.index_series.all? { |(_date, level)| level.precision <= 30 },
           "every index point is bounded too, not only the last"
    assert_operator result.max_drawdown.precision, :<=, 60

    payload = Marshal.dump(result.send(:compute)).bytesize
    assert_operator payload, :<, 250_000, "730 days of metrics must not cache megabytes"
  end

  # The ids are resolved through the family. An account of another family
  # contributes nothing and is not in the cache key, so a caller passing
  # request-supplied ids cannot value, or cache under this family, someone
  # else's balances.
  test "an account of another family is left out of the figures and the cache key" do
    foreign = create_portfolio_account(family: families(:dylan_family))
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: foreign, date: @day_one, opening: 9_000, closing: 9_000
    lay_balance account: foreign, date: @day_two, opening: 9_000, closing: 18_000, market_flow: 9_000

    result = performance(account_ids: [ @account.id, foreign.id ])

    assert_equal [ @account.id.to_s ], result.account_ids
    assert_equal BigDecimal("1000"), result.drivers[:value_close]
    assert_not_nil result.twr
    assert_in_delta 0.0, result.twr.to_f, 0.000001
    assert_equal performance.cache_key, result.cache_key
  end

  # A journal the series could not value leaves its flow out while its value
  # is in the close. The chained return skips the day; the money-weighted
  # return sums flows, so it read 1,000 -> 1,500 with nothing paid in as a 50%
  # gain for a portfolio that earned nothing.
  test "the money weighted return is withheld when a journal in the period could not be valued" do
    buy_trade account: @account, date: @day_one - 30, qty: 1, price: 1
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_500, market_flow: 500
    security_journal account: @account, date: @day_two, qty: 5

    result = performance

    assert result.daily_returns.rows.last.unvalued_journal, "the fixture must be an unvalued journal day"
    assert_nil result.mwr
    assert_nil result.annualized_mwr
  end

  # The other side: a day suppressed for its denominator (the portfolio held
  # nothing yet) has every flow, so the money-weighted return is still quoted.
  test "the money weighted return is still quoted over a day suppressed for an empty opening" do
    day_three = @day_two + 1.day
    buy_trade account: @account, date: @day_one - 30, qty: 1, price: 1
    lay_balance account: @account, date: @day_one, opening: 0, closing: 0
    lay_balance account: @account, date: @day_two, opening: 0, closing: 1_000, cash_flow: 1_000
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 1_100, market_flow: 100
    deposit account: @account, date: @day_two, amount: 1_000

    result = performance(end_date: day_three)

    assert result.daily_returns.rows.first.suppressed
    assert_not_nil result.mwr
  end

  # A whole position journalled out on a day with no price is valued
  # from the day before, so the money-weighted return sees the giveaway as
  # the outflow it was, not as a 500 loss.
  test "a position journalled out on an unpriced day gives a zero money weighted return" do
    buy_trade account: @account, date: @day_one - 30, qty: 1, price: 1
    holding_snapshot account: @account, date: @day_one, qty: 5, price: 100, cost_basis: 100
    lay_balance account: @account, date: @day_one, opening: 1_500, closing: 1_500
    lay_balance account: @account, date: @day_two, opening: 1_500, closing: 1_000, market_flow: -500
    security_journal account: @account, date: @day_two, qty: -5, price: 0

    result = performance

    assert_not_nil result.mwr
    assert_in_delta 0.0, result.mwr.to_f, 0.000001
    assert_not_nil result.twr
    assert_in_delta 0.0, result.twr.to_f, 0.000001
  end

  # A transfer to an account past its cut-off leaves the scope. At the
  # metric surface that is a zero return, not a 40% loss.
  test "a transfer to an account past its cut off is not a loss at the metric surface" do
    day_three = @day_two + 1.day
    closed = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: day_three, opening: 1_000, closing: 600, cash_flow: -400
    Transfer::Creator.new(
      family: @family, source_account_id: @account.id, destination_account_id: closed.id,
      date: day_three, amount: 400
    ).create

    result = Portfolio::Performance.new(
      family: @family, account_ids: [ @account.id, closed.id ],
      period: Period.custom(start_date: @day_one, end_date: day_three),
      active_until_dates: { closed.id => @day_two }
    )

    assert_not_nil result.twr
    assert_in_delta 0.0, result.twr.to_f, 0.000001
  end

  private
    # Day one holds 1,000; day two withdraws 800; day three deposits 500 and
    # gains 10. See "an ambiguous money-weighted series is flagged".
    def build_ambiguous_case(account: @account)
      day_three = @day_two + 1.day
      lay_balance account: account, date: @day_one, opening: 1_000, closing: 1_000
      lay_balance account: account, date: @day_two, opening: 1_000, closing: 200, cash_flow: -800
      lay_balance account: account, date: day_three, opening: 200, closing: 710, cash_flow: 500, market_flow: 10
      deposit account: account, date: @day_two, amount: -800
      deposit account: account, date: day_three, amount: 500
    end

    def ambiguous_end_date
      @day_two + 1.day
    end

    # The flows Performance#money_weighted builds from build_ambiguous_case,
    # the closing value dated at the end of the last day.
    def ambiguous_flows
      [
        Portfolio::Xirr::Flow.new(date: @day_one, amount: BigDecimal(-1_000)),
        Portfolio::Xirr::Flow.new(date: @day_two, amount: BigDecimal(800)),
        Portfolio::Xirr::Flow.new(date: ambiguous_end_date, amount: BigDecimal(-500)),
        Portfolio::Xirr::Flow.new(date: ambiguous_end_date + 1, amount: BigDecimal(710))
      ]
    end

    # 1,000 EUR, then a 10 EUR fee: closing values 1,000 and 990, so the mean is
    # 995 and the ratio 10 / 995. No exchange rate is stored.
    def eur_account_with_fee
      eur = create_portfolio_account(family: @family, currency: "EUR")
      fee_entry account: eur, date: @day_two, amount: 10
      lay_balance account: eur, date: @day_one, opening: 1_000, closing: 1_000
      lay_balance account: eur, date: @day_two, opening: 1_000, closing: 990, cash_flow: -10
      eur
    end

    def build_valuation_tracked_account
      account = create_portfolio_account(family: @family)
      lay_balance account: account, date: @day_one, opening: 1_000, closing: 1_000
      lay_balance account: account, date: @day_two, opening: 1_000, closing: 1_100, market_flow: 100
      account
    end

    def build_textbook_case
      lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_100, market_flow: 100, start_non_cash: 1_000
      lay_balance account: @account, date: @day_two, opening: 1_100, closing: 2_310,
                  cash_flow: 1_000, market_flow: 210
      deposit account: @account, date: @day_two, amount: 1_000
    end

    def performance(account_ids: [ @account.id ], start_date: @day_one, end_date: @day_two, risk_free_rate: nil, active_until_dates: {})
      Portfolio::Performance.new(
        family: @family,
        account_ids: account_ids,
        period: Period.custom(start_date: start_date, end_date: end_date),
        risk_free_rate: risk_free_rate,
        active_until_dates: active_until_dates
      )
    end

    RISK_SERIES_CLOSES = [ 1_000, 1_010, 1_005, 1_020, 1_015, 1_030, 1_025, 1_018, 1_040, 1_035, 1_050,
                           1_042, 1_060, 1_055, 1_048, 1_070, 1_065, 1_080, 1_072, 1_090, 1_085 ].freeze

    # Twenty days up 1.0% in all.
    SMALL_GAIN_CLOSES = [ 1_000, 1_004, 1_001, 1_006, 1_003, 1_007, 1_005, 1_002, 1_008, 1_004, 1_009,
                          1_006, 1_003, 1_008, 1_005, 1_010, 1_007, 1_004, 1_011, 1_008, 1_010 ].freeze

    # Twenty daily returns, one balance row a day from `from`. With
    # `cash_flow_on_first`, the first day opens empty and the opening value
    # arrives as a deposit at the start of it.
    def lay_risk_series(from: @day_one, cash_flow_on_first: nil, closes: RISK_SERIES_CLOSES)
      trade_tracked!(@account)
      days = closes.each_cons(2).to_a
      if cash_flow_on_first
        open, close = days.shift
        lay_balance account: @account, date: from, opening: 0, closing: close,
                    cash_flow: cash_flow_on_first, market_flow: close - open
        from += 1
      end
      lay_closes days, from: from, start_non_cash: cash_flow_on_first ? 0 : closes.first
    end

    # One balance row a day from `from`, for [ open, close ] pairs.
    def lay_closes(days, from:, start_non_cash: 0)
      days.each_with_index do |(open, close), i|
        lay_balance account: @account, date: from + i, opening: open, closing: close,
                    market_flow: close - open, start_non_cash: i.zero? ? start_non_cash : 0
      end
    end

    def risk_series_end
      @day_one + 19
    end

    # A trade long before every period these tests read, so the account's
    # flows are known (ReturnScope#trade_tracked?) without a flow inside the
    # series. Without one an account is valuation tracked, and Sharpe and
    # Sortino are withheld for it.
    def trade_tracked!(account)
      buy_trade account: account, date: @day_one - 400, qty: 1, price: 1
    end
end
