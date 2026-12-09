require "test_helper"

class Portfolio::DriversTest < ActiveSupport::TestCase
  include PortfolioReturnsTestHelper

  setup do
    @family = families(:empty) # USD
    @account = create_portfolio_account(family: @family)
    @day_one = Date.new(2026, 3, 2)
    @day_two = Date.new(2026, 3, 3)
  end

  # The fee is already inside the return, because it reduced the
  # closing balance on the day it was charged. Reporting it separately is what
  # lets a user see what it cost them without it being counted twice.
  test "fees reduce the return and are reported separately" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 990, cash_flow: -10
    fee_entry account: @account, date: @day_two, amount: 10

    drivers = drivers_for

    assert_equal BigDecimal("10"), drivers.fees
    assert_equal BigDecimal("0"), drivers.external_net, "a fee is not a withdrawal"
    assert_equal BigDecimal("-10"), drivers.change
    assert drivers.reconciles?
  end

  # This is the defect the drivers table would otherwise ship
  # with. Balance::BaseCalculator#market_value_change_on_date returns 0 unless
  # the account is :investment AND the day carries no valuation, and the forward
  # calculator skips it outright on a valuation day -- so a manually valued
  # account records its entire move in the adjustment columns. A drivers table
  # reading only net_market_flows reports a flat zero for those accounts.
  test "a valuation tracked account reports its move as revaluations not market" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_200, revaluation: 200

    drivers = drivers_for

    assert_equal BigDecimal("0"), drivers.market,
                 "net_market_flows is empty on a valuation day, and pretending otherwise would be a lie"
    assert_equal BigDecimal("200"), drivers.revaluations
    assert_equal BigDecimal("200"), drivers.market_including_revaluations,
                 "callers that just want 'the holdings moved' get one figure"
    assert drivers.reconciles?
  end

  # The local balance never moves; the rate does. Attributing that
  # to the market would say the holdings gained when they did not.
  test "fx effect carries a rate only move and market stays zero" do
    eur = create_portfolio_account(family: @family, currency: "EUR")
    lay_balance account: eur, date: @day_one, opening: 1_000, closing: 1_000

    set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.0
    set_rate from: "EUR", to: "USD", date: @day_two, rate: 1.1

    drivers = drivers_for(account_ids: [ eur.id ])

    assert_equal BigDecimal("0"), drivers.market
    assert_equal BigDecimal("0"), drivers.revaluations
    assert_in_delta 100.0, drivers.fx_effect.to_f, 0.01
    assert drivers.reconciles?
  end

  # The whole table is worthless if the parts do not add up to the
  # whole, and each account shape composes its change differently.
  test "drivers reconcile to the period change for every account shape" do
    # 1. Trade-tracked, single currency: market flow plus income, a fee and a deposit.
    traded = create_portfolio_account(family: @family)
    lay_balance account: traded, date: @day_one, opening: 1_000, closing: 1_100, market_flow: 100, start_non_cash: 1_000
    lay_balance account: traded, date: @day_two, opening: 1_100, closing: 2_355,
                cash_flow: 1_040, market_flow: 215
    deposit account: traded, date: @day_two, amount: 1_000
    income_trade account: traded, date: @day_two, amount: 50
    fee_entry account: traded, date: @day_two, amount: 10

    traded_drivers = drivers_for(account_ids: [ traded.id ])
    assert traded_drivers.reconciles?, "trade-tracked: #{traded_drivers.to_h.inspect}"
    assert_equal BigDecimal("1000"), traded_drivers.external_net
    assert_equal BigDecimal("50"), traded_drivers.income
    assert_equal BigDecimal("10"), traded_drivers.fees
    assert_equal BigDecimal("315"), traded_drivers.market

    # 2. Valuation-tracked.
    valued = create_portfolio_account(family: @family)
    lay_balance account: valued, date: @day_one, opening: 500, closing: 500
    lay_balance account: valued, date: @day_two, opening: 500, closing: 650, revaluation: 150

    valued_drivers = drivers_for(account_ids: [ valued.id ])
    assert valued_drivers.reconciles?, "valuation-tracked: #{valued_drivers.to_h.inspect}"

    # 3. Foreign currency, with both a local move and a rate move.
    eur = create_portfolio_account(family: @family, currency: "EUR")
    lay_balance account: eur, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: eur, date: @day_two, opening: 1_000, closing: 1_100, market_flow: 100
    set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.0
    set_rate from: "EUR", to: "USD", date: @day_two, rate: 1.2

    eur_drivers = drivers_for(account_ids: [ eur.id ])
    assert eur_drivers.reconciles?, "foreign currency: #{eur_drivers.to_h.inspect}"
    assert eur_drivers.fx_effect.positive?, "a strengthening rate is a gain to this family"
  end

  # Regression, and the reason `reconciles?` is worth asserting at all. When
  # fx_effect is defined as the residual of the reconciliation, this returns
  # true for any input whatsoever: every component could be zero while the value
  # moved, and the books still "balanced". fx_effect is measured from the
  # rate change, so an unexplained move is reported as one.
  #
  # The fixture is not an arriving account: an arrival is described by the
  # composition driver, so it would prove nothing here. This one cannot be
  # described: the account is present from the period's first
  # day, and its day-two row opens at 1,200 after day one closed at 1,000 -- a
  # 200 jump that no driver, composition included, describes.
  test "reconciles is falsifiable and reports an unexplained move" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_200, closing: 1_200

    drivers = drivers_for

    assert_equal BigDecimal("0"), drivers.fx_effect,
                 "a family with one currency has no currency movement to report"
    assert_equal BigDecimal("200"), drivers.unexplained
    refute drivers.reconciles?, "a move nothing describes is not explained, and must not be dressed up as one"
  end

  # An arriving account's opening position is described by the
  # composition driver, so the books balance without anything left over.
  test "composition changes reconcile through the composition driver, leaving nothing unexplained" do
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000

    drivers = drivers_for

    assert drivers.reconciles?, "an arrival is described, not unexplained: #{drivers.to_h.inspect}"
    assert_equal BigDecimal("0"), drivers.unexplained
    assert_equal BigDecimal("1000"), drivers.composition
    assert_equal BigDecimal("1000"), drivers.to_h[:composition]
  end

  test "an ordinary period leaves nothing unexplained" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_100, market_flow: 100
    lay_balance account: @account, date: @day_two, opening: 1_100, closing: 2_150,
                cash_flow: 1_000, market_flow: 50

    deposit account: @account, date: @day_two, amount: 1_000

    drivers = drivers_for

    assert_equal BigDecimal("0"), drivers.unexplained
    assert drivers.reconciles?
    assert drivers.complete?, "no day was suppressed, so the drivers describe every day"
    assert_equal 0, drivers.to_h[:suppressed_days]
  end

  # The contract over a suppressed journal day, pinned because neither
  # `unexplained` nor `reconciles?` can say anything about it.
  #
  # The journal has no holding row for its date, so `journal_holdings.currency`
  # is NULL: DailyReturns cannot value it and suppresses the day, but no rate is
  # missing either, so `rate_missing?` is not set and Portfolio::Performance
  # withholds nothing. The journal is therefore NOT an external flow, and its
  # 500 stays where the balance row booked it, in market. The identity still
  # holds -- unexplained is 0 and the period reconciles -- while the drivers
  # report a 500 market gain the holdings never earned.
  #
  # So the drivers say so themselves: `complete?` is false and `to_h` carries
  # the suppressed day count, which a caller presenting them must read.
  test "a suppressed journal day still reconciles, so the drivers say a day was suppressed" do
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_500, market_flow: 500
    security_journal account: @account, date: @day_two, qty: 5

    drivers = drivers_for
    day = drivers.rows.last

    assert day.suppressed, "the fixture must be a suppressed journal day"
    assert_not drivers.daily_returns.rate_missing?, "and one no missing rate accounts for"

    assert_equal BigDecimal("0"), drivers.external_net, "an unvalued journal is not a flow"
    assert_equal BigDecimal("500"), drivers.market, "its value stays in market"
    assert_equal BigDecimal("0"), drivers.unexplained, "the identity holds over the rows as recorded"
    assert drivers.reconciles?, "so reconciling says nothing about the suppressed day"

    assert_not drivers.complete?
    assert_equal [ @day_two ], drivers.suppressed_dates
    assert_equal 1, drivers.to_h[:suppressed_days]
  end

  # One journal out and two in, same security and quantity, same day. Only
  # one arrival can be the departure, so the other five shares are capital
  # that arrived. Read as two internal moves they landed in the market
  # driver, and the drivers still reconciled, so only the attribution was
  # wrong.
  test "a second journal in is an external flow, not market, when one journal out cannot explain it" do
    arrival = create_portfolio_account(family: @family)
    second_arrival = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 500, closing: 500
    lay_balance account: @account, date: @day_two, opening: 500, closing: 0, market_flow: -500
    [ arrival, second_arrival ].each do |account|
      lay_balance account: account, date: @day_one, opening: 0, closing: 0
      lay_balance account: account, date: @day_two, opening: 0, closing: 500, market_flow: 500
    end
    security_journal account: @account, date: @day_two, qty: -5, price: 100
    security_journal account: arrival, date: @day_two, qty: 5, price: 100
    security_journal account: second_arrival, date: @day_two, qty: 5, price: 100

    drivers = drivers_for(account_ids: [ @account.id, arrival.id, second_arrival.id ])

    assert_equal BigDecimal("500"), drivers.external_net, "five shares arrived from outside"
    assert_equal BigDecimal("0"), drivers.market, "none of the change was the market's"
    assert_equal BigDecimal("500"), drivers.change
    assert drivers.reconciles?
  end

  test "an empty scope reports zeroes rather than raising" do
    drivers = drivers_for(account_ids: [])

    assert_equal BigDecimal("0"), drivers.change
    assert drivers.reconciles?
  end

  # One minor unit of slack and no more. Converting entry flows and balance
  # rows by different paths leaves sub-cent dust in a multi-currency family,
  # which must not read as a failure to reconcile; a cent and a half must.
  test "reconciles allows a residual of up to one minor unit" do
    assert drivers_with_residual(BigDecimal("0.004")).reconciles?
    assert drivers_with_residual(BigDecimal("0.01")).reconciles?, "the boundary itself reconciles"
    refute drivers_with_residual(BigDecimal("0.015")).reconciles?
  end

  # One unit of the series' currency when that is coarser than a cent: JPY has
  # no minor unit, so a 0.3 JPY residual is dust there. A currency with three
  # decimals keeps the cent, so the dust it accumulates still reconciles.
  test "reconciles allows a residual below the currency's smallest unit" do
    assert drivers_with_residual(BigDecimal("0.3"), currency: "JPY").reconciles?
    assert drivers_with_residual(BigDecimal("1"), currency: "JPY").reconciles?, "the boundary itself reconciles"
    refute drivers_with_residual(BigDecimal("1.5"), currency: "JPY").reconciles?
    refute drivers_with_residual(BigDecimal("0.3"), currency: "USD").reconciles?, "a cent is still the bound for USD"
    assert drivers_with_residual(BigDecimal("0.05"), currency: "MGA").reconciles?, "MGA has one decimal, so its unit is 0.1"
    refute drivers_with_residual(BigDecimal("0.15"), currency: "MGA").reconciles?

    assert drivers_with_residual(BigDecimal("0.004"), currency: "KWD").reconciles?
    refute drivers_with_residual(BigDecimal("0.015"), currency: "KWD").reconciles?
  end

  # Positions an account brings into the scope on a first row that opens
  # holding nothing are an arrival, not a market gain.
  test "positions first priced on an arrival's first row are composition, not market" do
    arriving = create_portfolio_account(family: @family)
    lay_balance account: @account, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: @account, date: @day_two, opening: 1_000, closing: 1_000
    lay_balance account: arriving, date: @day_two, opening: 0, closing: 500, market_flow: 500

    drivers = drivers_for(account_ids: [ @account.id, arriving.id ])

    assert_equal BigDecimal("500"), drivers.composition
    assert_equal BigDecimal("0"), drivers.market
    assert drivers.reconciles?
  end

  # A commission recorded on a trade (`trades.fee`) and folded into its entry
  # amount -- the manual trade form, SnapTrade and IBKR all write it so -- is
  # booked by Balance::BaseCalculator as a market loss. It is a fee, so it
  # moves from `market` to `fees`; the period's change does not move.
  test "a commission folded into a buy's amount is a fee, not a market loss" do
    commission_ledger(trades: [ { date: @day_two, qty: 100, price: 50, fee: 5 } ])

    drivers = drivers_for

    assert_equal BigDecimal("5"), drivers.fees
    assert_equal BigDecimal("0"), drivers.market, "the price never moved, so the market did not"
    assert_equal BigDecimal("-5"), drivers.change
    assert drivers.reconciles?
  end

  test "a commission folded into a sell's amount is a fee too" do
    commission_ledger(trades: [ { date: @day_one, qty: 100, price: 50, fee: 0 },
                                { date: @day_two, qty: -40, price: 50, fee: 3 } ])

    drivers = drivers_for

    assert_equal BigDecimal("3"), drivers.fees
    assert_equal BigDecimal("0"), drivers.market
    assert drivers.reconciles?
  end

  # A writer that keeps the amount free of the fee never charged it to the
  # balance, so there is nothing in `market` to move.
  test "a fee kept out of the trade's amount stays where the balance put it" do
    commission_ledger(trades: [ { date: @day_two, qty: 100, price: 50, fee: 5, fee_in_amount: false } ])

    drivers = drivers_for

    assert_equal BigDecimal("0"), drivers.fees
    assert_equal BigDecimal("0"), drivers.market
    assert_equal BigDecimal("0"), drivers.change
  end

  # A trade with no quantity buys nothing: the balance books its amount as
  # cash leaving, not as a market move, so there is no commission in `market`
  # to take out, even when the fee equals the amount.
  test "a commission on a trade with no quantity is not moved out of market" do
    commission_ledger(trades: [ { date: @day_two, qty: 0, price: 50, fee: 5 } ])

    drivers = drivers_for

    assert_equal BigDecimal("0"), drivers.market, "the balance booked the amount as cash out, not as a market move"
    assert_equal BigDecimal("0"), drivers.fees
  end

  test "a trade with no fee moves nothing between market and fees" do
    commission_ledger(trades: [ { date: @day_two, qty: 100, price: 50, fee: 0 } ])

    drivers = drivers_for

    assert_equal BigDecimal("0"), drivers.fees
    assert_equal BigDecimal("0"), drivers.market
  end

  # Converted as the trade's own amount is: into the account's currency, then
  # into the family's at the previous day's rate, so what leaves `market` is
  # exactly what the balance row put there.
  test "a foreign trade's commission converts at the trade's rate" do
    @account = create_portfolio_account(family: @family, currency: "EUR")
    set_rate from: "EUR", to: "USD", date: @day_one - 2.days, rate: 1.1
    set_rate from: "EUR", to: "USD", date: @day_one - 1.day, rate: 1.1
    set_rate from: "EUR", to: "USD", date: @day_one, rate: 1.1
    set_rate from: "EUR", to: "USD", date: @day_two, rate: 1.2
    commission_ledger(currency: "EUR", trades: [ { date: @day_two, qty: 100, price: 50, fee: 5 } ])

    drivers = drivers_for

    assert_equal BigDecimal("5.5"), drivers.fees, "5 EUR at the previous day's 1.1"
    assert_equal BigDecimal("0"), drivers.market
    assert drivers.reconciles?
  end

  # A commission is converted as its trade's amount is, so a trade in a
  # currency with no rate to the account's has a commission that converts to
  # nothing. The account's own balance needs no rate, so only the commission
  # can say the fees are short of one.
  test "a commission on a trade with no rate flags a missing rate" do
    lay_balance account: @account, date: @day_one, opening: 10_000, closing: 10_000
    lay_balance account: @account, date: @day_two, opening: 10_000, closing: 10_000
    @account.entries.create!(
      name: "Buy", date: @day_two, currency: "EUR", amount: 5_005,
      entryable: Trade.new(security: security_under_test, qty: 100, price: 50, fee: 5, currency: "EUR",
                           investment_activity_label: "Buy")
    )

    returns = Portfolio::DailyReturns.new(
      account_ids: [ @account.id ], currency: @family.currency,
      period: Period.custom(start_date: @day_one, end_date: @day_two)
    )

    assert returns.rate_missing?, "a commission that could not be converted leaves the fees short"
  end

  # A sale whose proceeds equal its commission has a zero entry amount, so
  # the flow check, which skips zero amounts, never sees it. The commission is
  # still a fee that could not be converted.
  test "a commission on a zero-amount trade with no rate flags a missing rate" do
    lay_balance account: @account, date: @day_one, opening: 10_000, closing: 10_000
    lay_balance account: @account, date: @day_two, opening: 10_000, closing: 10_000
    @account.entries.create!(
      name: "Sell", date: @day_two, currency: "EUR", amount: 0,
      entryable: Trade.new(security: security_under_test, qty: -1, price: 5, fee: 5, currency: "EUR",
                           investment_activity_label: "Sell")
    )
    period = Period.custom(start_date: @day_one, end_date: @day_two)

    unrated = Portfolio::DailyReturns.new(account_ids: [ @account.id ], currency: @family.currency, period: period)
    assert unrated.rate_missing?, "the commission could not be converted"

    set_rate from: "EUR", to: "USD", date: @day_two, rate: 1.0
    rated = Portfolio::DailyReturns.new(account_ids: [ @account.id ], currency: @family.currency, period: period)
    assert_not rated.rate_missing?, "with the rate it converts, so nothing else was short of one"
    assert_equal BigDecimal("5"), rated.rows.last.fees
  end

  # Both balance calculators book an investment account's market movement on
  # a valuation day as on any other, so a commission there is in `market`,
  # not in the revaluation, and moving it to `fees` leaves a flat price flat.
  test "a commission on a valuation day is a fee, not a market gain" do
    commission_ledger(trades: [ { date: @day_two, qty: 100, price: 50, fee: 5 } ]) do
      @account.entries.create!(
        name: "Valuation", date: @day_two, amount: 9_995, currency: @account.currency,
        entryable: Valuation.new(kind: "reconciliation")
      )
    end

    drivers = drivers_for

    assert_equal BigDecimal("5"), drivers.fees
    assert_equal BigDecimal("0"), drivers.market, "the price never moved"
    assert_equal BigDecimal("0"), drivers.revaluations, "the valuation agreed with the ledger"
    assert drivers.reconciles?
  end

  private
    # 10,000 cash from the day before the period, the security priced flat at
    # the trades' price, and the given trades, through the real calculator.
    def commission_ledger(trades:, currency: "USD")
      @account.entries.create!(
        name: "Opening balance", date: @day_one - 1.day, amount: 10_000, currency: currency,
        entryable: Valuation.new(kind: "opening_anchor")
      )
      [ @day_one - 1.day, @day_one, @day_two ].each do |date|
        Security::Price.create!(security: security_under_test, date: date, price: trades.first[:price], currency: currency)
      end
      trades.each do |trade|
        qty = BigDecimal(trade[:qty].to_s)
        price = BigDecimal(trade[:price].to_s)
        fee = BigDecimal(trade[:fee].to_s)
        @account.entries.create!(
          name: qty.negative? ? "Sell" : "Buy", date: trade[:date], currency: currency,
          amount: qty * price + (trade.fetch(:fee_in_amount, true) ? fee : 0),
          entryable: Trade.new(security: security_under_test, qty: qty, price: price, fee: fee, currency: currency,
                               investment_activity_label: qty.negative? ? "Sell" : "Buy")
        )
      end
      yield if block_given?
      Balance::Materializer.new(@account, strategy: :forward).materialize_balances
    end

    def drivers_for(account_ids: [ @account.id ])
      Portfolio::Drivers.new(
        Portfolio::DailyReturns.new(
          account_ids: account_ids,
          currency: @family.currency,
          period: Period.custom(start_date: @day_one, end_date: @day_two)
        )
      )
    end

    def drivers_with_residual(residual, currency: "USD")
      row = Portfolio::DailyReturns::Row.new(
        date: @day_one, value_open: BigDecimal("1000"), value_close: BigDecimal("1000") + residual,
        external_flow: 0, composition_flow: 0, income: 0, fees: 0, market: 0,
        revaluations: 0, fx_effect: 0, rate_missing: false, suppressed: false
      )
      Portfolio::Drivers.new(Struct.new(:rows, :currency).new([ row ], currency))
    end
end
