require "test_helper"

# Rows are built by hand, consistent with the engine: a holding's value is
# recorded on each day of the grid under test, and a trade's amount is what was
# paid on its day.
class InvestmentStatement::GainsSeriesTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    @statement = InvestmentStatement.new(@family, user: nil)
    @period = Period.custom(start_date: Date.current - 4, end_date: Date.current)
  end

  test "selected securities' lines add up to the total on every date" do
    account, alpha, beta = create_main_scenario

    widget = series_for(account).widget([ alpha.id, beta.id ])
    total, alpha_line, beta_line = widget.series

    assert_equal [ 200, 200, 250, 400, 400 ], values_of(total.series)
    assert_equal [ "Alpha", "Beta" ], [ alpha_line.name, beta_line.name ]
    assert_equal [ 100, 100, 150, 200, 200 ], values_of(alpha_line.series)
    assert_equal [ 100, 100, 100, 200, 200 ], values_of(beta_line.series)
    assert_lines_add_up_to(total, [ alpha_line, beta_line ])
  end

  test "the total is the sum of every security, including one that is not selected" do
    account, alpha, beta = create_main_scenario
    gamma = Security.create!(ticker: "GGG", name: "Gamma")
    (-4..0).each { |offset| set_holding(account, gamma, date: day(offset), qty: 10, amount: 1000) }

    everything = series_for(account).widget([])
    assert_equal [ 1200, 1200, 1250, 1400, 1400 ], values_of(everything.series.first.series)

    selected = series_for(account).widget([ alpha.id, beta.id ])
    assert_equal [ 200, 200, 250, 400, 400 ], values_of(selected.series.first.series)
  end

  test "a dividend, which has no quantity, does not change the line" do
    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")

    create_trade_for(account: account, security: alpha, qty: 10, price: 100, date: day(-4))
    create_trade_for(account: account, security: alpha, qty: 0, price: 1, amount: 50, date: day(-2))
    (-4..-2).each { |offset| set_holding(account, alpha, date: day(offset), qty: 10, amount: 1000) }
    (-1..0).each { |offset| set_holding(account, alpha, date: day(offset), qty: 10, amount: 1100) }

    widget = series_for(account).widget([ alpha.id ])
    assert_equal [ 0, 0, 0, 100, 100 ], values_of(security_lines(widget).first.series)
  end

  test "an excluded trade still counts as paid" do
    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")

    create_trade_for(account: account, security: alpha, qty: 10, price: 100, date: day(-4), excluded: true)
    (-4..0).each { |offset| set_holding(account, alpha, date: day(offset), qty: 10, amount: 1000) }

    widget = series_for(account).widget([ alpha.id ])
    assert_equal [ 0, 0, 0, 0, 0 ], values_of(security_lines(widget).first.series)
  end

  test "the same security in two accounts adds up" do
    first = create_investment_account(balance: 0)
    second = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")

    create_trade_for(account: first, security: alpha, qty: 10, price: 100, date: day(-4))
    create_trade_for(account: second, security: alpha, qty: 5, price: 100, date: day(-4))
    (-4..0).each do |offset|
      set_holding(first, alpha, date: day(offset), qty: 10, amount: 1100)
      set_holding(second, alpha, date: day(offset), qty: 5, amount: 600)
    end

    widget = series_for(first, second).widget([ alpha.id ])
    assert_equal [ 200, 200, 200, 200, 200 ], values_of(security_lines(widget).first.series)
  end

  test "a holding without trades counts its whole value as gain" do
    account = create_investment_account(balance: 0)
    gamma = Security.create!(ticker: "GGG", name: "Gamma")

    (-4..0).each { |offset| set_holding(account, gamma, date: day(offset), qty: 10, amount: 1000) }

    widget = series_for(account).widget([ gamma.id ])
    assert_equal [ 1000, 1000, 1000, 1000, 1000 ], values_of(security_lines(widget).first.series)
  end

  test "a buy or sale counts the same whichever way its provider signs the amount" do
    account = create_investment_account(balance: 0)
    coin = Security.create!(ticker: "CCC", name: "Coin")

    create_trade_for(account: account, security: coin, qty: 10, price: 100, date: day(-4), amount: -1000)
    create_trade_for(account: account, security: coin, qty: -5, price: 120, date: day(-2), amount: 600)
    (-4..-3).each { |offset| set_holding(account, coin, date: day(offset), qty: 10, amount: 1100) }
    (-2..0).each { |offset| set_holding(account, coin, date: day(offset), qty: 5, amount: 600) }

    widget = series_for(account).widget([ coin.id ])
    assert_equal [ 100, 100, 200, 200, 200 ], values_of(security_lines(widget).first.series)
  end

  test "income paid in the asset itself costs nothing" do
    account = create_investment_account(balance: 0)
    coin = Security.create!(ticker: "CCC", name: "Coin")

    create_trade_for(account: account, security: coin, qty: 1, price: 100, date: day(-2), amount: -100, label: "Interest")
    (-2..0).each { |offset| set_holding(account, coin, date: day(offset), qty: 1, amount: 100) }

    widget = series_for(account).widget([ coin.id ])
    assert_equal [ 0, 0, 100, 100, 100 ], values_of(security_lines(widget).first.series)
  end

  test "an open position its provider last valued before the rest keeps that value" do
    account = create_investment_account(balance: 0)
    coinstats_item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    coinstats_account = coinstats_item.coinstats_accounts.create!(name: "Brokerage", currency: "USD")
    provider = AccountProvider.create!(account: account, provider: coinstats_account)
    fresh = Security.create!(ticker: "FRE", name: "Fresh")
    stale = Security.create!(ticker: "STA", name: "Stale")
    gone = Security.create!(ticker: "GON", name: "Gone")

    [ fresh, stale, gone ].each { |security| create_trade_for(account: account, security: security, qty: 10, price: 100, date: day(-4)) }
    (-4..0).each { |offset| set_holding(account, fresh, date: day(offset), qty: 10, amount: 1100) }
    (-4..-1).each { |offset| set_holding(account, stale, date: day(offset), qty: 10, amount: 1200) }
    (-4..-1).each { |offset| set_holding(account, gone, date: day(offset), qty: 10, amount: 1000) }
    account.holdings.update_all(account_provider_id: provider.id)
    account.holdings.where(security: gone).update_all(updated_at: 1.day.ago)

    series = series_for(account)
    assert_equal [ fresh, stale ], series.active_options
    assert_equal [ 200, 200, 200, 200, 200 ], values_of(security_lines(series.widget([ stale.id ])).first.series)
  end

  test "a foreign-currency position is converted at the day's rate" do
    account = create_investment_account(balance: 0, currency: "EUR")
    alpha = Security.create!(ticker: "AAA", name: "Alpha")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)

    create_trade_for(account: account, security: alpha, qty: 10, price: 100, date: day(-4))
    (-4..-1).each { |offset| set_holding(account, alpha, date: day(offset), qty: 10, amount: 1000) }
    set_holding(account, alpha, date: day(0), qty: 10, amount: 1100)

    line = security_lines(series_for(account).widget([ alpha.id ])).first
    assert_in_delta 0, line.series.values.first.value.amount.to_f, 0.01
    assert_in_delta 110, line.series.values.last.value.amount.to_f, 0.01
  end

  test "a weekly grid has a point per week and one for the end date" do
    start_date = Date.current - 370
    period = Period.custom(start_date: start_date, end_date: Date.current)
    assert_equal "1 week", period.interval

    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")
    create_trade_for(account: account, security: alpha, qty: 10, price: 100, date: start_date)

    grid = (0..52).map { |week| start_date + 7 * week } + [ Date.current ]
    grid.each do |date|
      set_holding(account, alpha, date: date, qty: 10, amount: date == Date.current ? 1200 : 1000)
    end

    widget = series_for(account, period: period).widget([ alpha.id ])
    line = security_lines(widget).first
    assert_equal grid, line.series.values.map(&:date)
    assert_equal [ 0 ] * (grid.size - 1) + [ 200 ], values_of(line.series)
    assert_equal values_of(line.series), values_of(widget.series.first.series)
  end

  test "a period longer than five years is charted by month" do
    period = Period.custom(start_date: Date.current - (6 * 365), end_date: Date.current)
    assert_equal "1 month", period.interval

    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")
    set_holding(account, alpha, date: Date.current, qty: 10, amount: 1000)

    widget = series_for(account, period: period).widget([ alpha.id ])
    assert_equal "month", widget.chart_data[:granularity]
  end

  test "without investment accounts there is nothing to show" do
    widget = series_for.widget([ SecureRandom.uuid ])
    assert_empty widget.options
    assert_empty widget.series
    assert_empty widget.selected_ids
    assert_nil widget.chart_data
    assert_nil widget.headline
    assert_nil @statement.gains_widget(period: @period, security_ids: []).headline
  end

  test "gains_security_options excludes cash and foreign securities and orders by name" do
    account = create_investment_account(balance: 0)
    zeta = Security.create!(ticker: "ZZZ", name: "Zeta")
    alpha = Security.create!(ticker: "AAA", name: "Alpha")
    cash = Security.create!(ticker: "CASH-GAINS-TEST", name: "Cash", kind: "cash")
    foreign = Security.create!(ticker: "FRN", name: "Foreign")

    [ zeta, alpha, cash ].each do |security|
      Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 1, amount: 1, currency: "USD")
    end

    other_account = families(:dylan_family).accounts.create!(
      name: "Other #{SecureRandom.hex(3)}", balance: 0, currency: "USD", accountable: Investment.new
    )
    Holding.create!(account: other_account, security: foreign, date: Date.current, qty: 1, price: 1, amount: 1, currency: "USD")

    assert_equal [ alpha, zeta ], @statement.gains_security_options
  end

  test "gains_selected_security_ids drops unknown, blank and foreign ids" do
    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")
    Holding.create!(account: account, security: alpha, date: Date.current, qty: 1, price: 1, amount: 1, currency: "USD")

    foreign = Security.create!(ticker: "FRN", name: "Foreign")
    other_account = families(:dylan_family).accounts.create!(
      name: "Other #{SecureRandom.hex(3)}", balance: 0, currency: "USD", accountable: Investment.new
    )
    Holding.create!(account: other_account, security: foreign, date: Date.current, qty: 1, price: 1, amount: 1, currency: "USD")

    selected = @statement.gains_selected_security_ids([ "", SecureRandom.uuid, foreign.id, alpha.id ])
    assert_equal [ alpha.id.to_s ], selected
  end

  test "widget ignores ids that are not options" do
    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")
    Holding.create!(account: account, security: alpha, date: Date.current, qty: 1, price: 1, amount: 1, currency: "USD")

    widget = series_for(account).widget([ SecureRandom.uuid, alpha.id ])
    assert_equal [ "Total", "Alpha" ], widget.series.map(&:name)
    assert_equal [ alpha.id.to_s ], widget.selected_ids
  end

  test "without a selection the widget shows the total, headlined by its last value" do
    account, _alpha, _beta = create_main_scenario

    widget = series_for(account).widget([])
    assert_equal [ "All investments" ], widget.series.map(&:name)
    assert_equal [ 200, 200, 250, 400, 400 ], values_of(widget.series.first.series)
    assert_empty widget.selected_ids
    assert_equal [ "Alpha", "Beta" ], widget.options.map(&:name)
    assert_equal 400, widget.headline.amount.to_f
    assert_equal widget.series.first.series.values.last.value.amount, widget.headline.amount
    assert_equal "day", widget.chart_data[:granularity]
    assert_equal [ "All investments" ], widget.chart_data[:series].map { |line| line[:name] }
  end

  test "with one security the widget shows the total and the security's line" do
    account, alpha, _beta = create_main_scenario

    widget = series_for(account).widget([ alpha.id ])
    assert_equal [ "Total", "Alpha" ], widget.series.map(&:name)
    assert_equal alpha, widget.series.last.security
    assert_equal [ 100, 100, 150, 200, 200 ], values_of(widget.series.last.series)
    assert_equal 200, widget.headline.amount.to_f
    assert_equal "day", widget.chart_data[:granularity]
    assert_equal "Total", widget.chart_data[:series].first[:name]
    assert_equal 200.0, widget.chart_data[:series].first[:values].last[:value]
  end

  test "with several securities the total is headlined by the sum of their last values" do
    account, alpha, beta = create_main_scenario

    widget = series_for(account).widget([ beta.id, alpha.id ])
    assert_equal [ alpha.id.to_s, beta.id.to_s ], widget.selected_ids
    assert_equal [ "Total", "Alpha", "Beta" ], widget.series.map(&:name)
    assert_equal [ Category::COLORS[0], Category::COLORS[1] ], widget.series.drop(1).map(&:color)
    assert_equal 400, widget.headline.amount.to_f
  end

  test "widget chart key changes with the selection and not with its order" do
    account, alpha, beta = create_main_scenario
    builder = series_for(account)

    none = builder.widget([]).chart_key
    only_alpha = builder.widget([ alpha.id ]).chart_key
    both = builder.widget([ alpha.id, beta.id ]).chart_key

    assert_not_equal none, only_alpha
    assert_not_equal only_alpha, both
    assert_equal both, builder.widget([ beta.id, alpha.id ]).chart_key
  end

  test "nothing picked charts the open positions, apart from the closed ones" do
    account, alpha, beta = create_main_scenario
    set_holding(account, beta, date: day(0), qty: 0, amount: 0)

    widget = series_for(account).widget(nil)
    assert_equal [ alpha ], widget.active_options
    assert_equal [ beta ], widget.closed_options
    assert_equal [ "Total", "Alpha" ], widget.series.map(&:name)
    assert_equal 200, widget.headline.amount.to_f
    assert widget.follows_open
    assert_not series_for(account).widget([ alpha.id ]).follows_open
  end

  test "with every position closed, applying no pick still follows the open ones" do
    account, _alpha, _beta = create_main_scenario
    account.holdings.where(date: day(0)).update_all(qty: 0, amount: 0)

    widget = series_for(account).widget(nil)
    assert_empty widget.active_options
    assert_not widget.follows_open
    assert_equal 1, widget.series.size
    assert_nil @statement.gains_selection_to_save([ "" ])
  end

  test "only the first line carries the dates, with the year on a weekly axis" do
    account, _alpha, _beta = create_main_scenario
    period = Period.custom(start_date: 2.years.ago.to_date, end_date: Date.current)

    first, second = series_for(account, period: period).widget(nil).chart_data[:series]
    assert_equal I18n.l(period.start_date, format: "%b %Y"), first[:values].first[:short_label]
    assert_equal [ :value ], second[:values].first.keys
    assert_equal first[:values].size, second[:values].size
  end

  test "picking exactly the open positions is saved as the default" do
    _account, alpha, beta = create_main_scenario

    assert_nil @statement.gains_selection_to_save([ "", alpha.id ])
    assert_equal [ alpha.id, beta.id ].sort, @statement.gains_selection_to_save([ alpha.id, beta.id ]).sort
    assert_equal [], @statement.gains_selection_to_save([ "" ])
  end

  test "a selection of unknown ids falls back to the total" do
    account, _alpha, _beta = create_main_scenario

    widget = series_for(account).widget([ SecureRandom.uuid ])
    assert_equal [ "All investments" ], widget.series.map(&:name)
    assert_equal [ 200, 200, 250, 400, 400 ], values_of(widget.series.first.series)
    assert_empty widget.selected_ids
    assert_equal 400, widget.headline.amount.to_f
  end

  test "the total of a selection leaves out the securities that are not selected" do
    account, alpha, _beta = create_main_scenario
    gamma = Security.create!(ticker: "GGG", name: "Gamma")
    (-4..0).each { |offset| set_holding(account, gamma, date: day(offset), qty: 10, amount: 1000) }

    widget = series_for(account).widget([ alpha.id ])
    assert_equal [ 100, 100, 150, 200, 200 ], values_of(widget.series.first.series)
  end

  test "a period that runs past today is charted up to today" do
    account, _alpha, _beta = create_main_scenario
    period = Period.custom(start_date: day(-4), end_date: day(3))

    widget = series_for(account, period: period).widget([])
    assert_equal Date.current, widget.series.first.series.values.last.date
    assert_equal [ 200, 200, 250, 400, 400 ], values_of(widget.series.first.series)
  end

  test "the change is what the headlined total moved within the period" do
    account, alpha, _beta = create_main_scenario
    period = Period.custom(start_date: day(-2), end_date: day(0))

    assert_equal 150, series_for(account, period: period).widget([]).change.amount.to_f
    assert_equal 50, series_for(account, period: period).widget([ alpha.id ]).change.amount.to_f
    assert_not_equal series_for(account).widget([]).chart_key, series_for(account, period: period).widget([]).chart_key
  end

  test "cash a broker reports as a holding is not a gain" do
    account, _alpha, _beta = create_main_scenario
    cash = Security.create!(ticker: "CASH-GAINS-TOTAL", name: "Cash", kind: "cash")
    set_holding(account, cash, date: day(0), qty: 5000, amount: 5000)

    assert_equal 400, series_for(account).widget([]).headline.amount.to_f
  end

  test "an account with no positions has nothing to chart" do
    widget = series_for(create_investment_account(balance: 0)).widget([])

    assert_nil widget.chart_data
    assert_nil widget.headline
    assert_nil widget.change
  end

  test "an account without today's holdings yet carries its latest snapshot forward" do
    account = create_investment_account(balance: 0)
    alpha = Security.create!(ticker: "AAA", name: "Alpha")
    create_trade_for(account: account, security: alpha, qty: 10, price: 100, date: day(-4))
    set_holding(account, alpha, date: day(-4), qty: 10, amount: 1100)
    set_holding(account, alpha, date: day(-3), qty: 10, amount: 1100)
    set_holding(account, alpha, date: day(-2), qty: 10, amount: 1150)
    set_holding(account, alpha, date: day(-1), qty: 10, amount: 1200)

    widget = series_for(account).widget([ alpha.id ])
    assert_equal [ 100, 100, 150, 200, 200 ], values_of(widget.series.first.series)
    assert_equal 200, widget.headline.amount.to_f
  end

  test "a period that starts after today has no data" do
    account, alpha, _beta = create_main_scenario
    period = Period.custom(start_date: day(1), end_date: day(5))

    widget = series_for(account, period: period).widget([ alpha.id ])
    assert_equal [ alpha.id.to_s ], widget.selected_ids
    assert_empty widget.series
    assert_nil widget.chart_data
    assert_nil widget.headline
  end

  private
    # Two securities in one account, on the five days of @period:
    # Alpha is bought on day -4 and worth 1100, 1100, 1150, 1200, 1200.
    # Beta is bought on day -4, worth 1100 until day -2, and sold on day -1 for 1200.
    # Total gains per day are 200, 200, 250, 400, 400.
    def create_main_scenario
      account = create_investment_account(balance: 0)
      alpha = Security.create!(ticker: "AAA", name: "Alpha")
      beta = Security.create!(ticker: "BBB", name: "Beta")

      create_trade_for(account: account, security: alpha, qty: 10, price: 100, date: day(-4))
      create_trade_for(account: account, security: beta, qty: 5, price: 200, date: day(-4))
      create_trade_for(account: account, security: beta, qty: -5, price: 240, date: day(-1))

      set_holding(account, alpha, date: day(-4), qty: 10, amount: 1100)
      set_holding(account, alpha, date: day(-3), qty: 10, amount: 1100)
      set_holding(account, alpha, date: day(-2), qty: 10, amount: 1150)
      set_holding(account, alpha, date: day(-1), qty: 10, amount: 1200)
      set_holding(account, alpha, date: day(0), qty: 10, amount: 1200)

      set_holding(account, beta, date: day(-4), qty: 5, amount: 1100)
      set_holding(account, beta, date: day(-3), qty: 5, amount: 1100)
      set_holding(account, beta, date: day(-2), qty: 5, amount: 1100)

      [ account, alpha, beta ]
    end

    def series_for(*accounts, period: @period)
      InvestmentStatement::GainsSeries.new(family: @family, account_ids: accounts.map(&:id), period: period)
    end

    # The widget's security lines: every series after the total.
    def security_lines(widget)
      widget.series.drop(1)
    end

    def day(offset)
      Date.current + offset
    end

    def values_of(series)
      series.values.map { |value| value.value.amount.to_f }
    end

    def assert_lines_add_up_to(total, lines)
      total.series.values.zip(*lines.map { |line| line.series.values }).each do |point, *parts|
        assert_in_delta point.value.amount.to_f, parts.sum { |part| part.value.amount.to_f }, 0.01
      end
    end

    def create_investment_account(balance:, cash_balance: 0, currency: "USD")
      @family.accounts.create!(
        name: "Investment #{SecureRandom.hex(3)}",
        balance: balance,
        cash_balance: cash_balance,
        currency: currency,
        accountable: Investment.new
      )
    end

    def create_trade_for(account:, security:, qty:, price:, date: Date.current, amount: qty * price, excluded: false, label: nil)
      account.entries.create!(
        name: "Trade #{SecureRandom.hex(3)}",
        amount: amount,
        date: date,
        currency: account.currency,
        excluded: excluded,
        entryable: Trade.new(
          security: security,
          qty: qty,
          price: price,
          currency: account.currency,
          investment_activity_label: label
        )
      )
    end

    def set_holding(account, security, date:, qty:, amount:)
      Holding.create!(
        account: account, security: security, date: date,
        qty: qty, price: qty.zero? ? 0 : amount / qty, amount: amount, currency: account.currency
      )
    end
end
