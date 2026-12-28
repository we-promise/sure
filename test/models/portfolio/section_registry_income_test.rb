require "test_helper"

# The income section's locals, against real balance history rather than stubs:
# what matters here is which rows reach which figure, and a stubbed
# Portfolio::Performance would assert the registry's mental model of them.
class Portfolio::SectionRegistryIncomeTest < ActiveSupport::TestCase
  include PortfolioReturnsTestHelper

  setup do
    @family = families(:empty) # USD
    @account = create_portfolio_account(family: @family)
    @as_of = Date.new(2026, 9, 15)
    @period = Period.custom(start_date: @as_of - 30, end_date: @as_of)
    @window_start = @as_of.prev_year + 1.day
    travel_to @as_of
  end

  # The period picker must not move the yearly figure, and the yearly figure
  # must not widen the period's. Three payouts, each in a different place:
  # before the year, inside the year but before the period, inside both.
  test "the trailing total covers the twelve months to as_of, whatever the period is" do
    pay Date.new(2025, 8, 1), 400   # a year and six weeks back: outside the window
    pay Date.new(2026, 3, 10), 200  # inside the window, outside the 30-day period
    pay @as_of - 10, 30             # inside both
    lay_history

    locals = income_locals

    assert_equal BigDecimal(30), locals[:income][:total], "the period holds one payout"
    assert_equal BigDecimal(230), locals[:trailing][:total],
                 "the year holds two: 400 is a year and six weeks old"
  end

  # Both sides of the boundary, because a window one day too wide or too narrow
  # passes any test that only looks away from the edge.
  test "the trailing window starts the day after the same date a year earlier" do
    pay @window_start - 1, 7    # the day before the window opens
    pay @window_start, 11       # its first day
    pay @as_of, 13              # its last day
    lay_history

    assert_equal BigDecimal(24), income_locals[:trailing][:total],
                 "11 and 13 are in the window, 7 is a day too old"
  end

  # The bars and the drivers table are the same rows, so for one
  # period they have to add up to the same figure.
  test "the period's bars add up to the drivers table's income line" do
    pay @as_of - 40, 5
    pay @as_of - 20, 20
    pay @as_of - 3, 9
    lay_history
    @period = Period.custom(start_date: @as_of - 60, end_date: @as_of)

    locals = income_locals
    performance = InvestmentStatement.new(@family, user: nil).performance(period: @period)

    assert_equal BigDecimal(34), performance.drivers[:income]
    assert_equal performance.drivers[:income], locals[:bars].sum { |bar| BigDecimal(bar[:income].to_s) }
    assert_equal performance.drivers[:income], locals[:income][:total]
  end

  test "the bars carry the month, rounded income, and a zero second series" do
    pay Date.new(2026, 9, 2), BigDecimal("12.345")
    lay_history

    bars = income_locals[:bars]

    assert_equal 1, bars.size
    assert_equal Date.new(2026, 9, 1), bars.first[:date]
    assert_equal 12.35, bars.first[:income], "rounded to the cent, not 12.345000000000001"
    assert_equal 0, bars.first[:expense]
    assert_equal "Sep", bars.first[:short_label]
  end

  # The chart draws positive heights only, so a month that netted negative has
  # to travel on the other series or it vanishes and the bars stop adding up to
  # the drivers table.
  test "a month that netted negative is drawn on the second series, not lost" do
    pay Date.new(2026, 8, 5), 50
    pay Date.new(2026, 9, 2), -8
    lay_history
    @period = Period.custom(start_date: @as_of - 60, end_date: @as_of)

    bars = income_locals[:bars]

    assert_equal [ 50.0, 0.0 ], bars.map { |bar| bar[:income] }
    assert_equal [ 0.0, 8.0 ], bars.map { |bar| bar[:expense] }
    assert_equal income_locals[:income][:total],
                 bars.sum(BigDecimal(0)) { |bar| BigDecimal(bar[:income].to_s) - BigDecimal(bar[:expense].to_s) },
                 "income less reversals is the total the drivers table reports"
  end

  # The point of the unattributed bucket, at the level a user sees it.
  test "the security table and its unattributed row add up to the period's income" do
    income_trade account: @account, date: @as_of - 10, amount: 5, security: securities(:aapl)
    income_transaction account: @account, date: @as_of - 9, amount: 7
    lay_history

    locals = income_locals

    assert_equal BigDecimal(7), locals[:securities].unattributed
    assert_equal locals[:income][:total],
                 locals[:securities].rows.sum(BigDecimal(0), &:amount) + locals[:securities].unattributed
    assert_equal BigDecimal(12), locals[:income][:total]
  end

  # Income, fees and the bars are money, so they are reported whatever happens,
  # but an entry in a currency with no rate drops out of their sum. The section
  # says so, for either window, because it prints both.
  test "the income section flags a missing exchange rate, and not otherwise" do
    pay @as_of - 10, 5
    lay_history

    assert_equal false, income_locals[:rate_missing], "the control: nothing foreign, so nothing missing"
  end

  test "the income section flags a missing exchange rate on a payout in the period" do
    pay @as_of - 10, 5
    lay_history
    eur = create_portfolio_account(family: @family, currency: "EUR")
    income_trade account: eur, date: @as_of - 5, amount: 2

    assert_equal true, income_locals[:rate_missing]
  end

  # 200 days back is inside the year and outside the 30-day period. The trailing
  # total is printed beside the period's, so its gap has to be flagged too.
  test "the income section flags a missing exchange rate that is only in the trailing year" do
    pay @as_of - 10, 5
    lay_history
    eur = create_portfolio_account(family: @family, currency: "EUR")
    income_trade account: eur, date: @as_of - 200, amount: 2

    assert_equal true, income_locals[:rate_missing]
  end

  test "a period with no income still shows the section, with no bars" do
    lay_history

    section = registry.sections.find { |s| s[:key] == "income" }

    assert section[:visible]
    assert_empty section[:locals][:bars]
    assert_equal BigDecimal(0), section[:locals][:income][:total]
  end

  # The section's table is built from the cached income hash, so it has to
  # carry the events and the reinvested split as well as the amounts, or every
  # dividend reads as received in cash.
  test "the section's table carries each security's events and reinvested amount" do
    dividend = pay @as_of - 10, 30
    @account.entries.create!(
      name: "Reinvestment", date: @as_of - 10, amount: 20, currency: "USD",
      entryable: Trade.new(security: security_under_test, qty: 2, price: 10, currency: "USD",
                           investment_activity_label: "Reinvestment")
    )
    lay_history

    securities = income_locals[:securities]
    row = securities.rows.sole

    assert_equal [ dividend.id ], row.events.map(&:entry_id)
    assert_equal BigDecimal(20), row.reinvested
    assert_equal BigDecimal(10), securities.cash_received
  end

  test "the income section flags a missing exchange rate that is only in a period before the trailing year" do
    lay_history
    eur = create_portfolio_account(family: @family, currency: "EUR")
    income_trade account: eur, date: Date.new(2025, 8, 5), amount: 2
    assert_equal false, income_locals[:rate_missing], "the control: outside both windows"

    @period = Period.custom(start_date: Date.new(2025, 7, 15), end_date: Date.new(2025, 8, 30))

    assert_equal true, income_locals[:rate_missing]
  end

  # 15 and 5 paid in the year, only the 5 in the period, on a cost of 10 x 40.
  # From the row's own amount it would be 1.25%.
  test "the yield is the year's income over the cost, not the period's" do
    pay_from aapl, 15, days_ago: 200
    pay_from aapl, 5, days_ago: 10
    lay_history
    hold aapl

    assert_equal BigDecimal(5), income_locals[:securities].rows.sole.amount
    assert_in_delta 0.05, income_locals[:yields].fetch(aapl.id).to_f, 0.0000001
  end

  test "the yield covers every account the security is held in" do
    pay_from aapl, 30, days_ago: 10
    lay_history
    hold aapl
    hold aapl, account: create_portfolio_account(family: @family), qty: 20, cost_basis: 10

    assert_in_delta 0.05, income_locals[:yields].fetch(aapl.id).to_f, 0.0000001, "30 / (400 + 200)"
  end

  # The income covers the whole position, so a cost that covers part of it
  # would overstate the yield.
  test "there is no yield while the cost of any position in the security is unknown" do
    pay_from aapl, 5, days_ago: 10
    lay_history
    hold aapl
    assert income_locals[:yields].key?(aapl.id), "the control: every cost is known"

    hold aapl, account: create_portfolio_account(family: @family), cost_basis: nil

    assert_empty income_locals[:yields]
  end

  test "there is no yield for a security no longer held, or held at no cost" do
    pay_from aapl, 5, days_ago: 10
    pay_from securities(:msft), 5, days_ago: 9
    lay_history
    @account.holdings.create!(security: aapl, date: @as_of, qty: 10, price: 50, amount: 500, currency: "USD", cost_basis: 0, cost_basis_locked: true)

    assert_equal 2, income_locals[:securities].rows.size
    assert_empty income_locals[:yields]
  end

  # A cost in a currency with no rate withholds that security's yield and no
  # other's; with the rate stored, 5 over 400 and 400 at 2.0.
  test "a position in a currency with no rate withholds only its own security's yield" do
    msft = securities(:msft)
    pay_from aapl, 5, days_ago: 10
    pay_from msft, 6, days_ago: 9
    lay_history
    hold msft
    hold aapl
    hold aapl, account: create_portfolio_account(family: @family, currency: "EUR")

    assert_equal [ msft.id ], income_locals[:yields].keys

    set_rate from: "EUR", to: "USD", date: @as_of, rate: 2
    assert_in_delta 5.0 / 1200, income_locals[:yields].fetch(aapl.id).to_f, 0.0000001
  end

  # 5 paid here over a cost of 400; the 50 came from units in a broker that is
  # closed, and those are not in the cost.
  test "the yield leaves out income from an account that no longer holds the security" do
    pay_from aapl, 5, days_ago: 10
    lay_history
    hold aapl
    closed = create_portfolio_account(family: @family, name: "Closed broker")
    income_trade account: closed, date: @as_of - 100, amount: 50, security: aapl
    closed.update!(status: "disabled", disabled_at: @as_of - 50)

    assert_equal BigDecimal(55), income_locals[:trailing][:total], "the premise: its income is in the year"
    assert_in_delta 0.0125, income_locals[:yields].fetch(aapl.id).to_f, 0.0000001
  end

  test "there is no yield, rather than 0%, when only accounts that no longer hold the security were paid" do
    lay_history
    hold aapl
    income_trade account: create_portfolio_account(family: @family), date: @as_of - 10, amount: 5, security: aapl

    assert_equal [ aapl ], income_locals[:securities].rows.map(&:security)
    assert_empty income_locals[:yields]
  end

  # SnapTrade records no security on a cash dividend, so it could be any
  # holding's in that account. Interest is no holding's.
  test "there is no yield while an account holding the security has a dividend that names none" do
    pay_from aapl, 5, days_ago: 10
    lay_history
    hold aapl
    other = create_portfolio_account(family: @family)
    income_transaction account: other, date: @as_of - 100, amount: 9
    income_transaction account: @account, date: @as_of - 100, amount: 9, label: "Interest"
    assert_in_delta 0.0125, income_locals[:yields].fetch(aapl.id).to_f, 0.0000001, "neither concerns this holding"

    income_transaction account: @account, date: @as_of - 100, amount: 9

    assert_empty income_locals[:yields]
  end

  # Income that dropped out of the year would understate the yield, whichever
  # security it came from.
  test "there is no yield while a rate is missing in the year" do
    pay_from aapl, 5, days_ago: 10
    lay_history
    hold aapl
    income_trade account: create_portfolio_account(family: @family, currency: "EUR"), date: @as_of - 200, amount: 3, security: aapl

    assert_empty income_locals[:yields]
  end

  # Both years are fixed by `as_of`: the period holds only the first payment.
  test "a security's last twelve months are set beside the twelve before, whatever the period is" do
    [ [ 10, 6 ], [ 200, 5 ], [ 364, 3 ], [ 365, 4 ], [ 700, 2 ], [ 730, 90 ] ].each { |days, amount| pay_from aapl, amount, days_ago: days }

    assert_equal({ aapl.id => { current: 14, previous: 6 } }, income_locals[:years])
  end

  test "a security that paid nothing the year before, or less than was reversed, is not compared" do
    record_since 800
    pay_from aapl, 6, days_ago: 10
    assert_empty income_locals[:years]

    pay_from aapl, -6, days_ago: 400
    assert_empty income_locals[:years]
  end

  test "the earlier year is not worked out when no account has records that old" do
    pay_from aapl, 6, days_ago: 10
    windows = -> { [].tap { |starts| InvestmentStatement.any_instance.stubs(:performance).with { |period:| starts << period.start_date }.returns(@performance); income_locals } }
    @performance = InvestmentStatement.new(@family, user: nil).performance(period: @period)

    assert_not_includes windows.call, @as_of.prev_year(2) + 1
    record_since 800
    assert_includes windows.call, @as_of.prev_year(2) + 1
  end

  # Paid monthly throughout, an account linked 14 months ago has two of the
  # earlier year's twelve payments.
  test "a security is compared only when the records of every account it paid into reach the earlier year's first day" do
    first_day = (@as_of - (@as_of.prev_year(2) + 1)).to_i
    [ 10, 400 ].each { |days| pay_from aapl, 6, days_ago: days }
    assert_empty income_locals[:years]

    entry = record_since first_day - 1
    assert_empty income_locals[:years]
    entry.update!(date: entry.date - 1)
    assert_equal [ aapl.id ], income_locals[:years].keys

    second = create_portfolio_account(family: @family)
    income_trade account: second, date: @as_of - 20, amount: 3, security: aapl
    assert_empty income_locals[:years]
    record_since first_day, account: second
    assert_equal [ aapl.id ], income_locals[:years].keys
  end

  # Its own dividends may be older than the first record its provider sent.
  test "a security is not compared while an account holding it has no records that old" do
    record_since 800
    [ 10, 400 ].each { |days| pay_from aapl, 6, days_ago: days }
    second = create_portfolio_account(family: @family)
    hold aapl, account: second
    assert_empty income_locals[:years]

    record_since 800, account: second
    assert_equal [ aapl.id ], income_locals[:years].keys
  end

  # What it paid after the account was closed is not read.
  test "a security is not compared once an account it paid into is closed" do
    record_since 800
    [ 10, 400 ].each { |days| pay_from aapl, 6, days_ago: days }
    closed = create_portfolio_account(family: @family)
    record_since 800, account: closed
    income_trade account: closed, date: @as_of - 400, amount: 3, security: aapl
    lay_balance account: closed, date: @as_of - 100, opening: 1_000, closing: 1_000
    assert_equal({ current: 6, previous: 9 }, income_locals[:years][aapl.id])

    closed.disable!
    assert_empty income_locals[:years]
  end

  # Linking an account dates an opening balance two years back, whatever the
  # provider sent.
  test "an opening balance is not a record of the earlier year" do
    [ 10, 400 ].each { |days| pay_from aapl, 6, days_ago: days }
    @account.entries.create!(name: "Opening balance", date: @as_of - 800, amount: 1_000, currency: "USD", entryable: Valuation.new(kind: "opening_anchor"))

    assert_empty income_locals[:years]
  end

  test "no security is compared while a rate is missing in either year" do
    record_since 800
    [ 10, 400 ].each { |days| pay_from aapl, 6, days_ago: days }
    euros = create_portfolio_account(family: @family, currency: "EUR")

    [ 200, 500 ].each do |days|
      entry = income_trade account: euros, date: @as_of - days, amount: 3, security: aapl
      assert_empty income_locals[:years], "#{days} days ago"
      entry.destroy!
    end
    assert_equal [ aapl.id ], income_locals[:years].keys
  end

  # It may be this security's, also in an account that never names one.
  test "no security is compared while a dividend in either year names none" do
    record_since 800
    [ 10, 400 ].each { |days| pay_from aapl, 6, days_ago: days }
    other = create_portfolio_account(family: @family)

    [ 200, 500 ].each do |days|
      entry = income_transaction account: other, date: @as_of - days, amount: 3
      assert_empty income_locals[:years], "#{days} days ago"
      entry.destroy!
    end
    income_transaction account: other, date: @as_of - 200, amount: 3, label: "Interest"
    assert_equal [ aapl.id ], income_locals[:years].keys
  end

  # Three yearly payments are more history than any other figure reads.
  test "the next payment is worked out from three years, whatever the period is, for a security still held" do
    msft = securities(:msft)
    [ aapl, msft ].each { |security| 3.times { |years| income_trade account: @account, date: @as_of.prev_year(years) - 60, amount: 50 + years, security: security } }
    hold aapl

    entry = income_locals[:expected].sole

    assert_equal [ aapl, @as_of.next_year - 60, 50, :annual ], [ entry.security, entry.date, entry.amount, entry.cadence ]
  end

  # The control is the same payments with the rate stored.
  test "no payment is expected while a rate is missing" do
    4.times { |quarter| income_trade account: @account, date: (@as_of - 40) << (3 * quarter), amount: 50, security: aapl }
    hold aapl
    income_trade account: create_portfolio_account(family: @family, currency: "EUR"), date: @as_of - 20, amount: 5, security: aapl
    assert_empty income_locals[:expected]

    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @as_of - 20, rate: 1)
    assert_equal [ 50 ], income_locals[:expected].map(&:amount)
  end

  # It may be the payment that looks overdue. One from before the last payment
  # cannot be, and nor can one in an account that does not hold the security.
  test "a security has no expected payment while a newer dividend that names none is in an account holding it" do
    4.times { |quarter| income_trade account: @account, date: (@as_of - 95) << (3 * quarter), amount: 50, security: aapl }
    hold aapl
    other = create_portfolio_account(family: @family)

    [ [ @account, 95 ], [ @account, 120 ], [ other, 3 ] ].each { |account, days| income_transaction account: account, date: @as_of - days, amount: 50 }
    income_transaction account: @account, date: @as_of - 3, amount: 50, label: "Interest"
    assert_equal [ 50 ], income_locals[:expected].map(&:amount)

    income_transaction account: @account, date: @as_of - 94, amount: 50
    assert_empty income_locals[:expected]
  end

  # Tax on another security's dividend, or a payment taken back, is money out.
  test "a debit that names no security hides no expected payment" do
    4.times { |quarter| income_trade account: @account, date: (@as_of - 40) << (3 * quarter), amount: 50, security: aapl }
    hold aapl

    income_transaction account: @account, date: @as_of - 3, amount: -5
    assert_equal [ 50 ], income_locals[:expected].map(&:amount)

    income_transaction account: @account, date: @as_of - 2, amount: 5
    assert_empty income_locals[:expected], "a debit does not take back what was paid after it"
  end

  # The debit can be the tax on another security's dividend.
  test "a larger debit beside a dividend that names no security does not cancel it" do
    4.times { |quarter| income_trade account: @account, date: (@as_of - 80) << (3 * quarter), amount: 50, security: aapl }
    hold aapl
    income_transaction account: @account, date: @as_of - 14, amount: 5
    income_transaction account: @account, date: @as_of - 13, amount: "-7.5"

    assert_empty income_locals[:expected]
  end

  test "a dividend that names no security and was taken back hides no expected payment" do
    4.times { |quarter| income_trade account: @account, date: (@as_of - 80) << (3 * quarter), amount: 50, security: aapl }
    hold aapl
    income_transaction account: @account, date: @as_of - 14, amount: 5
    income_transaction account: @account, date: @as_of - 13, amount: -5
    assert_equal [ 50 ], income_locals[:expected].map(&:amount)

    income_transaction account: @account, date: @as_of - 12, amount: 5
    assert_empty income_locals[:expected]
  end

  test "money taken back in one account does not cancel a dividend in another" do
    other = create_portfolio_account(family: @family)
    4.times { |quarter| income_trade account: @account, date: (@as_of - 80) << (3 * quarter), amount: 50, security: aapl }
    hold aapl
    income_transaction account: @account, date: @as_of - 14, amount: 5
    income_transaction account: other, date: @as_of - 13, amount: -5

    assert_empty income_locals[:expected]
  end

  # The payment that was taken back is not the last one, so the dividend that
  # names none is newer. Of two parts paid days apart, the later one is the last.
  test "a dividend that names no security is compared with the last payment that was kept" do
    4.times { |quarter| income_trade account: @account, date: (@as_of - 95) << (3 * quarter), amount: 50, security: aapl }
    income_trade account: @account, date: @as_of - 92, amount: 10, security: aapl
    hold aapl
    income_transaction account: @account, date: @as_of - 93, amount: 50
    income_trade account: @account, date: @as_of - 3, amount: 50, security: aapl
    income_trade account: @account, date: @as_of - 2, amount: -50, security: aapl
    assert_equal [ 60 ], income_locals[:expected].map(&:amount)

    income_transaction account: @account, date: @as_of - 4, amount: 50
    assert_empty income_locals[:expected]
  end

  # Tax withheld can name the security when its dividend does not.
  test "money taken back after a dividend that names no security does not stand for a payment" do
    4.times { |quarter| income_trade account: @account, date: (@as_of - 95) << (3 * quarter), amount: 50, security: aapl }
    hold aapl
    income_trade account: @account, date: @as_of - 2, amount: -5, security: aapl
    assert_equal [ 50 ], income_locals[:expected].map(&:amount)

    income_transaction account: @account, date: @as_of - 4, amount: 50
    assert_empty income_locals[:expected]
  end

  test "a security with nothing but tax on record has no expected payment" do
    income_trade account: @account, date: @as_of - 2, amount: -5, security: aapl
    income_transaction account: @account, date: @as_of - 4, amount: 50
    hold aapl

    assert_empty income_locals[:expected]
  end

  # The other account's payment, named and later, is not this one.
  test "a dividend that names no security is compared with the last payment into its own account" do
    other = create_portfolio_account(family: @family)
    [ @account, other ].each do |account|
      4.times { |quarter| income_trade account: account, date: (@as_of - 95) << (3 * quarter), amount: 50, security: aapl }
      hold aapl, account: account
    end
    assert_equal [ 100 ], income_locals[:expected].map(&:amount)

    income_transaction account: @account, date: @as_of - 4, amount: 50
    income_trade account: other, date: @as_of - 3, amount: 50, security: aapl
    assert_empty income_locals[:expected]
  end

  test "in an account the security has not paid into yet, it is compared with the last payment anywhere" do
    other = create_portfolio_account(family: @family)
    4.times { |quarter| income_trade account: @account, date: (@as_of - 95) << (3 * quarter), amount: 50, security: aapl }
    hold aapl
    hold aapl, account: other

    income_transaction account: other, date: @as_of - 120, amount: 50
    assert_equal [ 50 ], income_locals[:expected].map(&:amount)

    income_transaction account: other, date: @as_of - 3, amount: 50
    assert_empty income_locals[:expected]
  end

  # Its entry carries no cash, so the security is listed with no payments.
  test "a security that has paid only in stock has no expected payment" do
    income_trade account: @account, date: @as_of - 40, amount: 0, security: aapl
    income_transaction account: @account, date: @as_of - 3, amount: 50
    hold aapl

    assert_empty income_locals[:expected]
  end

  test "a rate missing only in the picked period hides no expected payment" do
    4.times { |quarter| income_trade account: @account, date: (@as_of - 40) << (3 * quarter), amount: 50, security: aapl }
    hold aapl
    income_trade account: create_portfolio_account(family: @family, currency: "EUR"), date: @as_of - 500, amount: 5, security: aapl
    @period = Period.custom(start_date: @as_of - 600, end_date: @as_of)

    assert income_locals[:rate_missing], "precondition: the period has the missing rate"
    assert_equal [ 50 ], income_locals[:expected].map(&:amount)
  end

  test "interest on an account's own cash is not an expected payment" do
    cash = Security.cash_for(@account)
    4.times { |month| income_trade account: @account, date: (@as_of - 5) << month, amount: 3, security: cash, label: "Interest" }
    hold cash

    assert_empty income_locals[:expected]
  end

  private
    def aapl
      securities(:aapl)
    end

    # An entry that is no income, so the account's records reach that far back.
    def record_since(days_ago, account: @account)
      account.entries.create!(name: "Deposit", date: @as_of - days_ago, amount: -5, currency: account.currency, entryable: Transaction.new)
    end

    def pay_from(security, amount, days_ago:)
      income_trade account: @account, date: @as_of - days_ago, amount: amount, security: security
    end

    def hold(security, account: @account, qty: 10, cost_basis: 40)
      holding_snapshot account: account, date: @as_of, qty: qty, price: 50, cost_basis: cost_basis, security: security
    end

    def pay(date, amount)
      entry = income_trade account: @account, date: date, amount: amount
      (@payouts ||= {})[date] = BigDecimal(amount.to_s)
      entry
    end

    # A balance row for every day from before the earliest payout to `as_of`,
    # stepping by exactly what was paid so each day's components add up.
    def lay_history
      running = BigDecimal(1_000)

      (Date.new(2025, 7, 1)..@as_of).each do |date|
        flow = (@payouts || {}).fetch(date, BigDecimal(0))
        lay_balance account: @account, date: date, opening: running, closing: running + flow, cash_flow: flow
        running += flow
      end
    end

    def registry
      Portfolio::SectionRegistry.new(
        statement: InvestmentStatement.new(@family, user: nil),
        period: @period,
        as_of: @as_of,
        user: nil
      )
    end

    def income_locals
      registry.sections.find { |section| section[:key] == "income" }[:locals]
    end
end
