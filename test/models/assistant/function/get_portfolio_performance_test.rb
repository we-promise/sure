require "test_helper"

class Assistant::Function::GetPortfolioPerformanceTest < ActiveSupport::TestCase
  include PortfolioReturnsTestHelper

  setup do
    @admin = users(:family_admin)
    @member = users(:family_member)
    @family = @admin.family
    @day_one = Date.current - 5.days
    @day_two = Date.current - 4.days

    # The member's brokerage, shared with the admin. Whether the admin counts
    # it is the share's include_in_finances flag.
    @shared = create_portfolio_account(family: @family, name: "Member brokerage", balance: 2_310)
    @shared.update!(owner: @member)
    @share = @shared.account_shares.create!(user: @admin, permission: "read_only", include_in_finances: true)
    lay_balance account: @shared, date: @day_one, opening: 1_000, closing: 1_100, market_flow: 100, start_non_cash: 1_000
    lay_balance account: @shared, date: @day_two, opening: 1_100, closing: 2_310, cash_flow: 1_000, market_flow: 210
    valuation account: @shared, date: @day_one, amount: 1_100
    deposit account: @shared, date: @day_two, amount: 1_000
  end

  test "reports the portfolio page's figures for the same user and period" do
    result = call("period" => "last_30_days")
    period = Period.custom(start_date: @day_one, end_date: Date.current)
    expected = InvestmentStatement.new(@family, user: @admin).performance(period: period)

    assert result[:available]
    assert_equal @family.currency, result[:currency]
    assert_equal rounded(expected.time_weighted_return), result[:time_weighted_return][:value]
    assert_equal rounded(expected.money_weighted_return), result[:money_weighted_return][:value]
    assert_equal rounded(expected.volatility), result[:volatility][:value]
    assert_equal rounded(expected.max_drawdown), result[:max_drawdown][:value]
    assert_equal expected.drivers[:value_close].to_d.round(2).to_f, result[:drivers][:value_close][:amount]
    assert_equal expected.drivers[:external_net].to_d.round(2).to_f, result[:drivers][:external_net][:amount]
  end

  # Hand computed: 100 on 1,000, then 210 on 1,100 plus the 1,000 paid in.
  test "a return is a fraction with its percentage" do
    result = call({ "start_date" => @day_one.iso8601, "end_date" => @day_two.iso8601 }, @member)

    assert_equal({ value: 0.21, formatted: "21.0%" }, result[:time_weighted_return])
    assert_equal({ amount: 1_000.0, formatted: "$1,000.00" }, result[:drivers][:external_net])
    assert_equal({ amount: 310.0, formatted: "$310.00" }, result[:drivers][:market])
  end

  # The page's Net contributions card reads other accounts by other rules, so
  # no driver may pass for it.
  test "the description keeps external_net apart from what the user put in" do
    description = Assistant::Function::GetPortfolioPerformance.description.squish

    assert_not call("period" => "last_30_days").key?(:net_contributions)
    assert_match(/drivers\.external_net .* includes purchases/, description)
    assert_match(/Do not answer "how much did I put in\?" from it/, description)
  end

  # One tool object answers every call of a chat turn.
  test "a later call of the same tool sees what changed since the first" do
    tool = Assistant::Function::GetPortfolioPerformance.new(@admin)
    first = tool.call("period" => "last_30_days")
    newcomer = create_portfolio_account(family: @family, name: "Synced meanwhile", balance: 300)
    newcomer.update!(owner: @admin)
    lay_balance account: newcomer, date: @day_one, opening: 300, closing: 300, start_non_cash: 300
    lay_balance account: newcomer, date: @day_two, opening: 300, closing: 300, start_non_cash: 300

    second = tool.call("period" => "last_30_days")

    assert_includes scope_ids(second), newcomer.id
    assert_equal 300, second[:drivers][:value_close][:amount] - first[:drivers][:value_close][:amount]

    valuation account: @shared, date: @day_one - 10, amount: 1_000
    assert_equal @day_one - 10, tool.call("period" => "last_30_days")[:period][:start_date]
  end

  # ---------------------------------------------------------- whose accounts

  # The same account and history; only the share's flag changes.
  test "an account shared without include_in_finances is left out" do
    with_shared = call("period" => "last_30_days")
    @share.update!(include_in_finances: false)
    without_shared = call("period" => "last_30_days")

    assert_includes scope_ids(with_shared), @shared.id
    assert_not_includes scope_ids(without_shared), @shared.id
    assert_in_delta 2_310, with_shared[:drivers][:value_close][:amount] - without_shared.dig(:drivers, :value_close, :amount).to_f, 0.001
  end

  test "an account not shared with the user is left out, and its owner still sees it" do
    @share.destroy!

    result = call("period" => "last_30_days")

    assert_not_includes scope_ids(result), @shared.id
    assert_no_match(/Member brokerage/, result.to_json)
    assert_includes scope_ids(call({ "period" => "last_30_days" }, @member)), @shared.id
  end

  test "another family's user gets none of this family's history" do
    result = call({ "period" => "last_30_days" }, users(:empty))

    assert_equal false, result[:available]
    assert_match(/No investment/, result[:message])
    assert_not result.key?(:time_weighted_return)
  end

  # ---------------------------------------------------------------- periods

  test "an unknown period, a half range or a bad date is an error, not a default" do
    assert_equal "invalid_period", call("period" => "last_decade")[:error]
    assert_equal "invalid_date", call("start_date" => @day_one.iso8601)[:error]
    assert_equal "invalid_date", call("end_date" => @day_one.iso8601)[:error]
    assert_equal "invalid_date", call("start_date" => "2026-02-30", "end_date" => "2026-03-01")[:error]
    assert_equal "invalid_date", call("start_date" => @day_two.iso8601, "end_date" => @day_one.iso8601)[:error]
  end

  test "a blank date is an error, not the default period; null is not given" do
    whole = { "start_date" => @day_one.iso8601, "end_date" => @day_two.iso8601 }

    [ "", " " ].each do |blank|
      [ { "start_date" => blank }, { "end_date" => blank }, { "start_date" => blank, "end_date" => blank },
        whole.merge("start_date" => blank), whole.merge("end_date" => blank) ].each do |params|
        assert_equal "invalid_date", call(params)[:error], params.inspect
      end
    end
    assert_match(/leave both out to use period/, call("period" => "last_30_days", "start_date" => "", "end_date" => "")[:message])
    assert_equal "current_year", call("start_date" => nil, "end_date" => nil)[:period][:key]
  end

  # Each of these is a date to Date.iso8601: "2026-06" is the first of June.
  test "a date not written YYYY-MM-DD is an error at either end" do
    whole = [ @day_one.iso8601, @day_two.iso8601 ]
    assert_nil call("start_date" => whole.first, "end_date" => whole.last)[:error]

    [ "2026-06", "-06-01", "2026-152", "2026-W23-1", "20260601", "2026-06-01T00:00:00Z", "2026-06-01\n", " 2026-06-01" ].each do |loose|
      assert_equal "invalid_date", call("start_date" => loose, "end_date" => whole.last)[:error], "start #{loose.inspect}"
      assert_equal "invalid_date", call("start_date" => "2026-01-01", "end_date" => loose)[:error], "end #{loose.inspect}"
    end
  end

  test "a custom range is the period reported, down to a single day" do
    result = call("start_date" => @day_one.iso8601, "end_date" => @day_two.iso8601)
    one_day = call("start_date" => @day_one.iso8601, "end_date" => @day_one.iso8601)

    assert_equal({ start_date: @day_one, end_date: @day_two }, result[:period])
    assert_equal({ start_date: @day_one, end_date: @day_one }, one_day[:period])
  end

  test "the default period is the current year" do
    assert_equal "current_year", call[:period][:key]
  end

  test "the month presets follow the family's custom month start" do
    @family.update!(month_start_day: 15)

    valuation account: @shared, date: Date.current - 80, amount: 1_000
    lay_balance account: @shared, date: Date.current - 80, opening: 1_000, closing: 1_000, start_non_cash: 1_000
    # Early in the custom month, the setup's days are still in the last one.
    lay_balance account: @shared, date: Date.current, opening: 2_310, closing: 2_310, start_non_cash: 2_310

    { "current_month" => Period.current_month_for(@family), "last_month" => Period.last_month_for(@family) }.each do |key, expected|
      assert_not_equal Period.from_key(key).start_date, expected.start_date, "the fixture really moves the month"

      period = call({ "period" => key }, @member)[:period]

      assert_equal expected.start_date, period[:start_date]
      assert_equal [ expected.end_date, Date.current ].min, period[:end_date]
    end
  end

  test "the description says the page counts the days without history on both sides" do
    description = Assistant::Function::GetPortfolioPerformance.description.squish

    assert_match(/empty days before that start and after that closing/, description)
    assert_match(/drivers\.value_close is the value at that end, not what is held now/, description)
  end

  test "the description says why a year of history can still have no annualised return" do
    assert_match(/a loss of more than everything has no yearly rate/, Assistant::Function::GetPortfolioPerformance.description.squish)
  end

  # The days before the first balance are not history: counted, they would
  # stretch a short record over the whole period and shrink its annual rate.
  test "the period starts at the first balance the user counts, and annualises over a full year of it" do
    account = @shared
    { 363 => false, 364 => true }.each do |days_back, annualised|
      travel_to Time.zone.now do
        start = Date.current - days_back
        account.balances.delete_all
        account.entries.destroy_all
        lay_balance account: account, date: start, opening: 1_000, closing: 1_000, start_non_cash: 1_000
        lay_balance account: account, date: start + 1, opening: 1_000, closing: 1_200, cash_flow: 100, market_flow: 100, start_non_cash: 1_000
        valuation account: account, date: start, amount: 1_000
        deposit account: account, date: start + 1, amount: 100

        result = call("period" => "last_5_years")

        assert_equal({ key: "last_5_years", start_date: start, end_date: Date.current }, result[:period])
        assert_not_nil result[:time_weighted_return]
        assert_not_nil result[:money_weighted_return]
        assert_equal annualised, result[:annualized_time_weighted_return].present?, "#{days_back + 1} days"
        assert_equal annualised, result[:annualized_money_weighted_return].present?, "#{days_back + 1} days"
        assert_equal result[:time_weighted_return], result[:annualized_time_weighted_return] if annualised
        assert_equal result[:money_weighted_return], result[:annualized_money_weighted_return] if annualised
      end
    end
  end

  # An account set up without a date is given an opening balance two years back,
  # and the sync carries it forward: a level nobody recorded, not history.
  test "an opening balance does not start the history of an account with activity" do
    valuation account: @shared, date: @day_one - 700, amount: 1_000, kind: "opening_anchor"
    lay_balance account: @shared, date: @day_one - 700, opening: 1_000, closing: 1_000, start_non_cash: 1_000

    result = call("period" => "all_time")

    assert_equal @day_one, result[:period][:start_date]
    assert_nil result[:annualized_time_weighted_return]
  end

  test "values recorded by hand are history, before any trade and on an account without one" do
    valued = balance_only_account
    valuation account: valued, date: @day_one - 400, amount: 500
    lay_balance account: valued, date: @day_one - 400, opening: 500, closing: 500
    assert_equal @day_one - 400, measured_start

    buy_trade account: valued, date: @day_one - 10, qty: 1, price: 5
    assert_equal @day_one - 400, measured_start
  end

  test "a value of zero recorded by hand does not start the history" do
    empty = balance_only_account
    valuation account: empty, date: @day_one - 400, amount: 0
    lay_balance account: empty, date: @day_one - 400, opening: 0, closing: 0
    assert_equal @day_one, measured_start

    lay_balance account: empty, date: @day_one - 10, opening: 0, closing: 500, cash_flow: 500
    assert_equal @day_one - 10, measured_start, "its first balance that is not zero does"
  end

  test "a scheduled entry does not start the history, today's does" do
    user = users(:empty)
    account = create_portfolio_account(family: user.family)
    account.update!(owner: user)
    lay_balance account: account, date: @day_one - 10, opening: 500, closing: 500
    lay_balance account: account, date: Date.current, opening: 500, closing: 500
    scheduled = deposit(account: account, date: Date.current + 1, amount: 100)
    start = -> { call({ "period" => "all_time" }, user)[:period][:start_date] }
    assert_equal @day_one - 10, start.call

    scheduled.update!(date: Date.current)
    assert_equal Date.current, start.call
  end

  test "a balance dated ahead is not named as the start of the history" do
    user = users(:empty)
    account = create_portfolio_account(family: user.family)
    account.update!(owner: user)
    lay_balance account: account, date: Date.current + 5, opening: 500, closing: 500

    assert_match(/No investment/, call({ "period" => "last_30_days" }, user)[:message])
  end

  # Nothing stored tells an opening balance the user dated from a default one,
  # so the answer names what is on record instead of denying any history.
  test "a period before the recorded history says when that starts" do
    valuation account: @shared, date: @day_one - 700, amount: 1_000, kind: "opening_anchor"
    lay_balance account: @shared, date: @day_one - 700, opening: 1_000, closing: 1_000, start_non_cash: 1_000

    before = call("start_date" => (@day_one - 90).iso8601, "end_date" => (@day_one - 1).iso8601)
    assert_equal false, before[:available]
    assert_match(/starts on #{@day_one.iso8601}, after this period/, before[:message])
    assert_match(/opening balance/, before[:message])

    after = call("start_date" => (@day_two + 1).iso8601, "end_date" => Date.current.iso8601)
    assert_match(/No investment/, after[:message])
  end

  # A linked account's current balance is an entry dated today.
  test "without activity the history starts at the first balance that is not zero" do
    account = balance_only_account
    valuation account: account, date: Date.current, amount: 500, kind: "current_anchor"
    lay_balance account: account, date: @day_one - 400, opening: 0, closing: 0
    lay_balance account: account, date: @day_one - 10, opening: 0, closing: 500, cash_flow: 500

    assert_equal @day_one - 10, measured_start
  end

  test "a pending transaction does not start the history" do
    @shared.entries.create!(name: "Pending", date: @day_one - 30, amount: 10, currency: "USD",
                            entryable: Transaction.new(extra: { "simplefin" => { "pending" => true } }))

    assert_equal @day_one, measured_start
  end

  # As the returns read balances: in the account's own currency only.
  test "a balance in a currency the account no longer uses is not history" do
    account = balance_only_account
    lay_balance(account: account, date: @day_one - 10, opening: 500, closing: 500).update_columns(currency: "EUR")

    assert_equal @day_one, measured_start
  end

  # The newcomer's opening balance is carried through the period, as a sync does.
  test "an account closed before the period does not start it" do
    @shared.balances.delete_all
    @shared.entries.destroy_all
    period_start, period_end = @day_one - 400, @day_one - 30
    [ period_start, period_start + 1 ].each { |date| lay_balance account: @shared, date: date, opening: 500, closing: 500, start_non_cash: 500 }
    deposit account: @shared, date: @day_one, amount: 1
    closed = create_portfolio_account(family: @family, name: "Closed brokerage")
    closed.update!(owner: @member)
    lay_balance account: closed, date: period_start - 10, opening: 1_000, closing: 1_000, start_non_cash: 1_000
    range = { "start_date" => period_start.iso8601, "end_date" => period_end.iso8601 }

    closed.update_columns(status: "disabled", disabled_at: (period_start + 1).in_time_zone.noon)
    assert_equal true, call(range, @member)[:available], "open on the first day of the period"

    closed.update_columns(disabled_at: period_start.in_time_zone.noon)
    result = call(range, @member)
    assert_equal false, result[:available]
    assert_match(/leaving out any closed before this period, starts on #{@day_one.iso8601}, after this period/, result[:message])
  end

  # $1,000 in on 1 January, $1,100 on the 31st, closed the day after: 10% over 31 days.
  test "the period ends when the last account closes" do
    one_month_in_2025 do |year, first, last|
      closed = call(year, @member)

      assert_equal({ start_date: first, end_date: last }, closed[:period])
      assert_equal 0.1, closed[:time_weighted_return][:value]
      assert_equal 0.1, closed[:money_weighted_return][:value]
      assert_nil closed[:annualized_time_weighted_return]
      assert_nil closed[:annualized_money_weighted_return]
      assert_equal [ 1_100, 1_000, 100 ], closed[:drivers].values_at(:value_close, :external_net, :market).map { |driver| driver[:amount] }
    end
  end

  test "an account that holds something in the period keeps it going to the end asked for, or to its own closing" do
    {
      "in the period" => [ Date.new(2025, 6, 1), Date.new(2025, 6, 2) ],
      "since before it" => [ Date.new(2024, 12, 1) ]
    }.each do |held, dates|
      one_month_in_2025 do |year, _first, _last|
        other = second_account(dates, 500)
        deposit account: other, date: Date.new(2026, 3, 1), amount: 1
        assert_equal Date.new(2025, 12, 31), call(year, @member)[:period][:end_date], held

        other.update_columns(status: "disabled", disabled_at: Date.new(2025, 7, 1).in_time_zone.noon)
        assert_equal Date.new(2025, 6, 30), call(year, @member)[:period][:end_date], "#{held}, then closed"
        other.destroy!
      end
    end
  end

  test "an account that ends every day at zero counts by its entries, open or since closed" do
    one_month_in_2025 do |year, _first, _last|
      swept = second_account([ Date.new(2025, 1, 1), Date.new(2025, 12, 31) ], 0)
      lay_balance account: swept, date: Date.new(2025, 6, 10), opening: 0, closing: 0, market_flow: 50, cash_flow: -50
      deposit account: swept, date: Date.new(2025, 6, 10), amount: -50
      result = call(year, @member)
      assert_equal [ Date.new(2025, 12, 31), 150 ], [ result[:period][:end_date], result[:drivers][:market][:amount] ]

      swept.update_columns(status: "disabled", disabled_at: Date.new(2025, 10, 1).in_time_zone.noon)
      result = call(year, @member)
      assert_equal [ Date.new(2025, 9, 30), 150 ], [ result[:period][:end_date], result[:drivers][:market][:amount] ]
    end
  end

  test "an account emptied before the period still ends it when it closes" do
    one_month_in_2025 do |year, _first, _last|
      @shared.balances.delete_all
      @shared.entries.destroy_all
      deposit account: @shared, date: Date.new(2023, 1, 1), amount: 500
      [ Date.new(2025, 1, 1), Date.new(2025, 1, 2) ].each { |date| lay_balance account: @shared, date: date, opening: 0, closing: 0 }

      assert_equal Date.new(2025, 1, 31), call(year, @member)[:period][:end_date]
    end
  end

  test "a period cut short to days without a balance is not available" do
    travel_to Time.zone.local(2026, 3, 15, 12) do
      @shared.balances.delete_all
      @shared.entries.destroy_all
      deposit account: @shared, date: Date.new(2025, 12, 1), amount: 1_000
      lay_balance account: @shared, date: Date.new(2025, 12, 20), opening: 1_000, closing: 1_000, start_non_cash: 1_000
      @shared.update_columns(status: "disabled", disabled_at: Date.new(2026, 1, 20).in_time_zone.noon)
      second_account([ Date.new(2026, 2, 1) ], 0)

      result = call({ "start_date" => "2026-01-01", "end_date" => "2026-03-15" }, @member)
      assert_equal false, result[:available]
      assert_match(/balances are recorded in this period/, result[:message])
    end
  end

  test "an account that holds nothing in the period does not keep it going" do
    one_month_in_2025 do |year, _first, last|
      others = {
        "never used" => -> { second_account([ Date.new(2025, 1, 1), Date.new(2025, 12, 31) ], 0) },
        "never funded, with the zero anchors a sync writes" => -> { second_account([ Date.new(2025, 6, 1) ], 0).tap { |account| { "opening_anchor" => 1, "current_anchor" => 2 }.each { |kind, day| account.entries.create!(date: Date.new(2025, 6, day), name: kind, amount: 0, currency: "USD", entryable: Valuation.new(kind: kind)) } } },
        "emptied years ago" => -> { second_account([ Date.new(2019, 1, 1) ], 500).tap { |account| lay_balance account: account, date: Date.new(2020, 1, 1), opening: 500, closing: 0, cash_flow: -500 } },
        "only in a currency it no longer uses" => -> { second_account([ Date.new(2025, 6, 1) ], 500).tap { |account| account.balances.update_all(currency: "EUR") } },
        "funded on the day it closed" => -> { second_account([ Date.new(2025, 7, 1) ], 500).tap { |account| account.update_columns(status: "disabled", disabled_at: Date.new(2025, 7, 1).in_time_zone.noon) } }
      }
      others.each do |what, build|
        account = build.call
        assert_equal last, call(year, @member)[:period][:end_date], what
        account.destroy!
      end
    end
  end

  test "an account closed on the day it first held money does not start the history" do
    { balances: ->(account, date) { lay_balance(account: account, date: date, opening: 500, closing: 500) },
      activity: ->(account, date) { deposit(account: account, date: date, amount: 500) } }.each do |kind, record|
      account = balance_only_account(name: kind.to_s)
      record.call(account, @day_one - 10)

      account.update_columns(status: "disabled", disabled_at: (@day_one - 9).in_time_zone.noon)
      assert_equal @day_one - 10, measured_start, "#{kind}: counted up to the day before it closed"

      account.update_columns(disabled_at: (@day_one - 10).in_time_zone.noon)
      assert_equal @day_one, measured_start, "#{kind}: never counted"
    end
  end

  # The job that answers a chat runs in the app's zone, not the family's.
  test "today is the family's" do
    @family.update!(timezone: "Pacific/Auckland")

    travel_to Time.utc(2026, 6, 30, 20) do
      @family.update_columns(month_start_day: 1)
      lay_balance account: @shared, date: Date.new(2026, 6, 30), opening: 2_310, closing: 2_310
      lay_balance account: @shared, date: Date.new(2026, 7, 1), opening: 2_310, closing: 2_310
      @shared.entries.update_all(date: Date.new(2026, 6, 29))

      assert_equal Date.new(2026, 7, 1), call("start_date" => "2026-06-30", "end_date" => "2026-12-31")[:period][:end_date]
      assert_equal Date.new(2026, 7, 1), measured_start("period" => "current_month")
      assert_nil call("start_date" => "2026-07-01", "end_date" => "2026-07-02")[:error]
      assert_equal "invalid_date", call("start_date" => "2026-07-02", "end_date" => "2026-07-03")[:error]
      assert_equal "UTC", Time.zone.name, "the caller's zone is left as it was"
    end
  end

  test "a range with no balance recorded in it is not available" do
    assert_equal false, call("start_date" => (@day_one - 90).iso8601, "end_date" => (@day_one - 1).iso8601)[:available]
    assert_equal false, call("start_date" => (@day_two + 1).iso8601, "end_date" => Date.current.iso8601)[:available]
    assert call("start_date" => @day_two.iso8601, "end_date" => Date.current.iso8601)[:available]
  end

  test "a start date far before any history costs no more days than there are" do
    result = call("start_date" => "0001-01-01", "end_date" => @day_two.iso8601)

    assert_equal({ start_date: @day_one, end_date: @day_two }, result[:period])
  end

  test "an account the user cannot see does not move the start" do
    hidden = create_portfolio_account(family: @family, name: "Hidden", balance: 100)
    hidden.update!(owner: @member)
    lay_balance account: hidden, date: @day_one - 400, opening: 100, closing: 100
    assert_equal @day_one, measured_start

    deposit account: hidden, date: @day_one - 400, amount: 100

    assert_equal @day_one, measured_start
  end

  test "all_time runs from the first balance to today" do
    assert_equal({ key: "all_time", start_date: @day_one, end_date: Date.current }, call("period" => "all_time")[:period])
  end

  test "all_time with no history says so" do
    assert_equal false, call({ "period" => "all_time" }, users(:empty))[:available]
  end

  test "a range that runs into the future is measured to today" do
    today = call("start_date" => @day_one.iso8601, "end_date" => Date.current.iso8601)
    ahead = call("start_date" => @day_one.iso8601, "end_date" => (Date.current + 200).iso8601)

    assert_equal today, ahead
    assert_equal Date.current, ahead[:period][:end_date]
  end

  test "a range wholly in the future is an error" do
    tomorrow = call("start_date" => (Date.current + 1).iso8601, "end_date" => (Date.current + 9).iso8601)

    assert_equal "invalid_date", tomorrow[:error]
    assert_nil call("start_date" => Date.current.iso8601, "end_date" => (Date.current + 9).iso8601)[:error]
  end

  # An account with no balance rows still gives a row per calendar day, so the
  # model's any? is true and its return chains to 0%.
  test "an account with no balance history is not available" do
    user = users(:empty)
    account = create_portfolio_account(family: user.family, name: "Unfunded brokerage")
    account.update!(owner: user)

    assert_equal false, call({ "period" => "last_30_days" }, user)[:available]

    lay_balance account: account, date: @day_one, opening: 0, closing: 500, cash_flow: 500
    lay_balance account: account, date: @day_two, opening: 500, closing: 500

    assert call({ "period" => "last_30_days" }, user)[:available], "the same account with history is available"
  end

  # ------------------------------------------------------- withheld figures

  test "a missing exchange rate withholds the returns and the drivers" do
    known = call("period" => "last_30_days")
    assert_equal false, known[:rate_missing]
    assert_not_nil known[:time_weighted_return]
    assert_not_nil known[:drivers]

    euro = create_portfolio_account(family: @family, currency: "EUR", name: "Euro brokerage")
    euro.update!(owner: @admin)
    lay_balance account: euro, date: @day_one, opening: 1_000, closing: 1_000
    lay_balance account: euro, date: @day_two, opening: 1_000, closing: 1_100, cash_flow: 50, market_flow: 50
    deposit account: euro, date: @day_two, amount: 50

    result = call("period" => "last_30_days")

    assert_equal true, result[:rate_missing]
    assert_equal true, result[:flows_known]
    assert_nil result.fetch(:money_weighted_withheld_because), "rate_missing is the reason"
    %i[time_weighted_return money_weighted_return volatility max_drawdown drivers].each { |figure| assert_nil result.fetch(figure), figure }
  end

  test "return_scopes names the account that withholds the money-weighted return" do
    known = call("period" => "last_30_days")
    assert_equal true, known[:flows_known]
    assert_not_nil known[:money_weighted_return]

    valued = create_portfolio_account(family: @family, name: "Valued account", balance: 600)
    valued.update!(owner: @admin)
    lay_balance account: valued, date: @day_one, opening: 500, closing: 500
    lay_balance account: valued, date: @day_two, opening: 500, closing: 500
    unchanged = call("period" => "last_30_days")
    assert_equal false, unchanged[:flows_known]
    assert_not unchanged[:drivers][:revaluations].key?(:note), "no note on an amount of zero"

    valued.balances.find_by!(date: @day_two).destroy!
    lay_balance account: valued, date: @day_two, opening: 500, closing: 600, revaluation: 100

    unfunded = create_portfolio_account(family: @family, name: "Unfunded account")
    unfunded.update!(owner: @admin)

    result = call("period" => "last_30_days")
    scopes = result[:return_scopes].index_by { |scope| scope[:account_id] }

    assert_not_includes scopes.keys, unfunded.id, "no history in the period, so it withholds nothing"

    assert_equal false, result[:flows_known]
    assert_match(/flows_known/, result[:drivers][:revaluations][:note])
    assert_not known[:drivers][:revaluations].key?(:note), "no note while every flow is recorded"
    assert_not_nil result[:time_weighted_return]
    assert_nil result[:money_weighted_return]
    assert_nil result.fetch(:money_weighted_withheld_because), "the account's own row has the reason"
    assert_equal "trade_tracked", scopes[@shared.id][:tracking]
    assert_equal true, scopes[@shared.id][:money_weighted_return]
    assert_nil scopes[@shared.id][:withheld_because]
    assert_equal "valuation_tracked", scopes[valued.id][:tracking]
    assert_equal true, scopes[valued.id][:time_weighted_return]
    assert_equal false, scopes[valued.id][:money_weighted_return]
    assert_match(/no record of money paid in or out/, scopes[valued.id][:withheld_because])
  end

  # Its arrival is priced as a flow, so it withholds the money-weighted figure
  # and not the time-weighted one.
  test "an account with one day of history withholds only the money-weighted return" do
    newcomer = create_portfolio_account(family: @family, name: "New account", balance: 300)
    newcomer.update!(owner: @admin)
    lay_balance account: newcomer, date: @day_two, opening: 0, closing: 300, cash_flow: 300

    result = call("period" => "last_30_days")
    scope = result[:return_scopes].find { |row| row[:account_id] == newcomer.id }

    assert_not_nil result[:time_weighted_return]
    assert_nil result[:money_weighted_return]
    assert_equal "insufficient", scope[:tracking]
    assert_equal false, scope[:time_weighted_return]
    assert_match(/Fewer than two days/, scope[:withheld_because])
  end

  # Everything was lost, so all the money went one way and no rate fits it.
  test "a money-weighted return that cannot be calculated says so" do
    known = call("period" => "last_30_days")
    assert_not_nil known[:money_weighted_return]
    assert_nil known.fetch(:money_weighted_withheld_because)

    lay_balance account: @shared, date: Date.current - 1, opening: 2_310, closing: 0, market_flow: -2_310
    lay_balance account: @shared, date: Date.current, opening: 0, closing: 0
    lost = call("period" => "last_30_days")

    # Today has nothing to divide by, which is not a security without a value.
    assert_operator lost[:suppressed_days], :>, 0
    assert_equal 0, lost[:unvalued_journal_days]
    assert_not lost[:drivers][:market].key?(:note), "nothing was moved in or out, so the market figure is whole"

    assert_equal true, lost[:flows_known]
    assert_equal false, lost[:rate_missing]
    assert_equal(-1.0, lost[:time_weighted_return][:value])
    assert_nil lost[:money_weighted_return]
    assert_match(/could not be calculated/, lost[:money_weighted_withheld_because])
    assert_no_match(/security/, lost[:money_weighted_withheld_because])
  end

  test "suppressed days are a count, not an amount among the drivers" do
    before = call("period" => "last_30_days")
    security_journal account: @shared, date: @day_two, qty: 5

    result = call("period" => "last_30_days")

    assert_operator result[:suppressed_days], :>, before[:suppressed_days]
    assert_kind_of Integer, result[:suppressed_days]
    assert_empty result[:drivers].keys & %i[suppressed_days unvalued_journal_days]
    assert_nil result[:money_weighted_return]
    assert_match(/security was moved in or out on a day its holdings could not be fully valued/, result[:money_weighted_withheld_because])
    assert_equal [ 0, 1 ], [ before, result ].pluck(:unvalued_journal_days)
    assert_match(/unvalued_journal_days/, result[:drivers][:market][:note])
    assert_not before[:drivers][:market].key?(:note), "no note while every day could be measured"
  end

  test "reports whether the money-weighted return may be one of several rates" do
    Portfolio::Performance.any_instance.stubs(:money_weighted_return_ambiguous?).returns(false)
    unique = call("period" => "last_30_days")
    Portfolio::Performance.any_instance.stubs(:money_weighted_return_ambiguous?).returns(true)
    ambiguous = call("period" => "last_30_days")

    assert_equal false, unique[:money_weighted_ambiguous]
    assert_equal true, ambiguous[:money_weighted_ambiguous]
    assert_equal unique[:money_weighted_return], ambiguous[:money_weighted_return]
  end

  test "the description uses the page's money-weighted wording" do
    description = Assistant::Function::GetPortfolioPerformance.description

    assert_includes description.squish, I18n.t("portfolios.performance.mwr_hint", locale: :en).squish
  end

  # --------------------------------------------------------------- registry

  test "is offered only to a user with preview features, guests included" do
    [ @admin, users(:intro_user) ].each do |user|
      user.update!(preferences: (user.preferences || {}).merge("preview_features_enabled" => false))
      assert_not_includes Assistant.function_classes(user), Assistant::Function::GetPortfolioPerformance

      user.update!(preferences: user.preferences.merge("preview_features_enabled" => true))
      assert_includes Assistant.function_classes(user), Assistant::Function::GetPortfolioPerformance
    end
  end

  private
    # The shared brokerage as the only account, held for January 2025 alone.
    def one_month_in_2025
      travel_to Time.zone.local(2026, 3, 15, 12) do
        @shared.balances.delete_all
        @shared.entries.destroy_all
        first, last = Date.new(2025, 1, 1), Date.new(2025, 1, 31)
        deposit account: @shared, date: first, amount: 1_000
        lay_balance account: @shared, date: first, opening: 0, closing: 1_000, cash_flow: 1_000
        (first + 1..last - 1).each { |date| lay_balance account: @shared, date: date, opening: 1_000, closing: 1_000, start_non_cash: 1_000 }
        lay_balance account: @shared, date: last, opening: 1_000, closing: 1_100, market_flow: 100, start_non_cash: 1_000
        @shared.update_columns(status: "disabled", disabled_at: (last + 1).in_time_zone.noon)
        yield({ "start_date" => "2025-01-01", "end_date" => "2025-12-31" }, first, last)
      end
    end

    def second_account(dates, balance)
      account = create_portfolio_account(family: @family, name: "Second", balance: balance)
      account.update!(owner: @member)
      dates.each { |date| lay_balance account: account, date: date, opening: balance, closing: balance, start_non_cash: balance }
      account
    end

    def valuation(account:, date:, amount:, kind: "reconciliation")
      account.entries.create!(name: "Valuation", date: date, amount: amount, currency: account.currency, entryable: Valuation.new(kind: kind))
    end

    # An account of the admin's own with balances and no entries.
    def balance_only_account(name: "Balances only")
      create_portfolio_account(family: @family, name: name).tap { |account| account.update!(owner: @admin) }
    end

    def measured_start(params = { "period" => "last_5_years" })
      call(params)[:period][:start_date]
    end

    def call(params = {}, user = @admin)
      Assistant::Function::GetPortfolioPerformance.new(user).call(params)
    end

    def scope_ids(result)
      Array(result[:return_scopes]).map { |scope| scope[:account_id] }
    end

    def rounded(fraction)
      fraction.to_d.round(6).to_f
    end
end
