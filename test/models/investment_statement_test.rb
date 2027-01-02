require "test_helper"

class InvestmentStatementTest < ActiveSupport::TestCase
  setup do
    @family = families(:empty)
    # families(:empty) defaults to currency "USD"
    @statement = InvestmentStatement.new(@family, user: nil)
  end

  # Stored in percent, passed as the fraction the engine reads. Unset stays
  # unset: no rate is not a zero rate.
  test "performance reads the family's risk-free rate as a fraction" do
    assert_nil @statement.performance.risk_free_rate

    @family.update!(risk_free_rate_percent: BigDecimal("4.35"))

    assert_equal BigDecimal("0.0435"), InvestmentStatement.new(@family).performance.risk_free_rate
  end

  test "portfolio_value and cash_balance with a single-currency family" do
    create_investment_account(balance: 1000, cash_balance: 100)

    assert_equal 1000, @statement.portfolio_value
    assert_equal 100, @statement.cash_balance
    assert_equal 900, @statement.holdings_value
  end

  test "account_ids narrows the accounts, the performance scope and the value" do
    kept = create_investment_account(balance: 1000, cash_balance: 100)
    create_investment_account(balance: 5000, cash_balance: 500)

    scoped = InvestmentStatement.new(@family, user: nil, account_ids: [ kept.id ])

    assert_equal [ kept.id ], scoped.investment_accounts.pluck(:id)
    assert_equal [ kept.id ], scoped.performance.account_ids
    assert_equal 1000, scoped.portfolio_value
    assert_equal 6000, @statement.portfolio_value
  end

  # The series cache is shared across requests: a narrowed statement reading
  # the family-wide key would show, or store, every account's history.
  test "a narrowed statement caches its series apart from the family-wide one" do
    kept = create_investment_account(balance: 1000)
    create_investment_account(balance: 5000)
    period = Period.from_key("last_30_days")
    scoped = InvestmentStatement.new(@family, user: nil, account_ids: [ kept.id ])

    assert_not_equal @statement.send(:series_cache_key, :value, period), scoped.send(:series_cache_key, :value, period)
  end

  test "portfolio_value converts foreign-currency accounts to family currency" do
    create_investment_account(balance: 1921.92, cash_balance: -162, currency: "USD")
    create_investment_account(balance: 1000, cash_balance: 1000, currency: "EUR")

    ExchangeRate.create!(
      from_currency: "EUR",
      to_currency: "USD",
      date: Date.current,
      rate: 1.1
    )

    # 1921.92 + 1000 * 1.1 = 3021.92
    assert_in_delta 3021.92, @statement.portfolio_value, 0.001
    # -162 + 1000 * 1.1 = 938
    assert_in_delta 938, @statement.cash_balance, 0.001
    # 3021.92 - 938 = 2083.92
    assert_in_delta 2083.92, @statement.holdings_value, 0.001
  end

  # At 1 the EUR account added 1,000 and portfolio_value read 2,921.92 (#3640).
  test "portfolio_value leaves out an account in a currency with no rate at all" do
    ExchangeRate.stubs(:provider).returns(nil)
    create_investment_account(balance: 1921.92, currency: "USD")
    create_investment_account(balance: 1000, currency: "EUR")

    assert_in_delta 1921.92, @statement.portfolio_value, 0.001
  end

  test "portfolio_value uses the latest stored rate however old" do
    ExchangeRate.stubs(:provider).returns(nil)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: 60.days.ago.to_date, rate: 1.1)
    create_investment_account(balance: 1921.92, currency: "USD")
    create_investment_account(balance: 1000, currency: "EUR")

    assert_in_delta 3021.92, @statement.portfolio_value, 0.001
  end

  test "current_holdings includes holdings from every investment account regardless of currency" do
    usd_account = create_investment_account(balance: 2100, currency: "USD")
    eur_account = create_investment_account(balance: 2000, currency: "EUR")

    usd_security = Security.create!(ticker: "AAPL", name: "Apple")
    eur_security = Security.create!(ticker: "ASML", name: "ASML")

    Holding.create!(
      account: usd_account, security: usd_security, date: Date.current,
      qty: 10, price: 210, amount: 2100, currency: "USD"
    )
    Holding.create!(
      account: eur_account, security: eur_security, date: Date.current,
      qty: 4, price: 500, amount: 2000, currency: "EUR"
    )

    assert_equal 2, @statement.current_holdings.count
  end

  test "top_holdings ranks by family-currency value across currencies" do
    usd_account = create_investment_account(balance: 2100, currency: "USD")
    eur_account = create_investment_account(balance: 2000, currency: "EUR")

    usd_security = Security.create!(ticker: "AAPL", name: "Apple")
    eur_security = Security.create!(ticker: "ASML", name: "ASML")

    Holding.create!(
      account: usd_account, security: usd_security, date: Date.current,
      qty: 10, price: 210, amount: 2100, currency: "USD"
    )
    Holding.create!(
      account: eur_account, security: eur_security, date: Date.current,
      qty: 4, price: 500, amount: 2000, currency: "EUR"
    )

    ExchangeRate.create!(
      from_currency: "EUR", to_currency: "USD",
      date: Date.current, rate: 1.1
    )

    # 2000 EUR = 2200 USD > 2100 USD, so ASML outranks AAPL in family currency
    top = @statement.top_holdings(limit: 2)
    assert_equal %w[ASML AAPL], top.map(&:ticker)
  end

  test "top_holdings rolls up the same security across accounts" do
    ira = create_investment_account(balance: 5000, cash_balance: 0, currency: "USD")
    taxable = create_investment_account(balance: 3000, cash_balance: 0, currency: "USD")
    other = create_investment_account(balance: 2000, cash_balance: 0, currency: "USD")

    aapl = Security.create!(ticker: "AAPL", name: "Apple")
    msft = Security.create!(ticker: "MSFT", name: "Microsoft")

    Holding.create!(
      account: ira, security: aapl, date: Date.current,
      qty: 10, price: 200, amount: 2000, currency: "USD"
    )
    Holding.create!(
      account: taxable, security: aapl, date: Date.current,
      qty: 15, price: 200, amount: 3000, currency: "USD"
    )
    Holding.create!(
      account: other, security: msft, date: Date.current,
      qty: 10, price: 200, amount: 2000, currency: "USD"
    )

    top = @statement.top_holdings(limit: 5)

    assert_equal %w[AAPL MSFT], top.map(&:ticker)
    assert_equal 1, top.count { |row| row.ticker == "AAPL" }
    assert_equal Money.new(5000, "USD"), top.first.amount_money
    # Portfolio total = 5000 + 3000 + 2000 = 10000; AAPL = 50%, MSFT = 20%
    assert_in_delta 50.0, top.first.weight, 0.01
    assert_in_delta 20.0, top.second.weight, 0.01
  end

  test "top_holdings weight is percent of total portfolio including cash" do
    account = create_investment_account(balance: 10_000, cash_balance: 4000, currency: "USD")
    security = Security.create!(ticker: "VOO", name: "Vanguard S&P 500")

    Holding.create!(
      account: account, security: security, date: Date.current,
      qty: 30, price: 200, amount: 6000, currency: "USD"
    )

    top = @statement.top_holdings(limit: 1)

    assert_equal 1, top.size
    # 6000 / 10000 portfolio = 60% (not 100% of holdings)
    assert_in_delta 60.0, top.first.weight, 0.01
  end

  test "top_holdings still lists positions when portfolio_value is stale zero" do
    # Cached Account#balance can lag behind Holding rows; presence must not
    # depend on portfolio_value alone.
    account = create_investment_account(balance: 0, cash_balance: 0, currency: "USD")
    security = Security.create!(ticker: "AAPL", name: "Apple")

    Holding.create!(
      account: account, security: security, date: Date.current,
      qty: 10, price: 200, amount: 2000, currency: "USD"
    )

    assert_equal 0, @statement.portfolio_value

    top = @statement.top_holdings(limit: 5)

    assert_equal 1, top.size
    assert_equal "AAPL", top.first.ticker
    assert_equal Money.new(2000, "USD"), top.first.amount_money
    # Falls back to holdings total as weight denominator when portfolio is 0
    assert_in_delta 100.0, top.first.weight, 0.01
  end

  test "top_holdings weight stays within 100 when cash is negative" do
    # Margin or an unsettled buy: balance 960 = holdings 1000 + cash -40.
    account = create_investment_account(balance: 960, cash_balance: -40, currency: "USD")
    security = Security.create!(ticker: "VTI", name: "Vanguard Total Market")

    Holding.create!(
      account: account, security: security, date: Date.current,
      qty: 5, price: 200, amount: 1000, currency: "USD"
    )

    top = @statement.top_holdings(limit: 1)

    assert_equal 1, top.size
    assert_in_delta 100.0, top.first.weight, 0.01
  end

  test "top_holdings ignores a negative holding row when weighting" do
    # Holding validates amount >= 0, but Holding::Materializer writes via
    # upsert_all, which skips validations — an over-sell can land a negative row.
    account = create_investment_account(balance: 500, cash_balance: 0, currency: "USD")
    good = Security.create!(ticker: "AAPL", name: "Apple")
    bad = Security.create!(ticker: "MSFT", name: "Microsoft")

    Holding.create!(
      account: account, security: good, date: Date.current,
      qty: 5, price: 200, amount: 1000, currency: "USD"
    )

    negative = Holding.new(
      account: account, security: bad, date: Date.current,
      qty: 2, price: 250, amount: -500, currency: "USD"
    )
    negative.save!(validate: false)

    top = @statement.top_holdings(limit: 5)

    assert_equal [ "AAPL" ], top.map(&:ticker)
    assert_in_delta 100.0, top.first.weight, 0.01
  end

  test "top_holdings ignores a negative row sharing a security with a good one" do
    # current_holdings is DISTINCT ON (account_id, security_id), so one security
    # held in two accounts yields two rows. A negative row in one account must
    # not net against the good row in the other before the value is taken.
    ira = create_investment_account(balance: 1000, cash_balance: 0, currency: "USD")
    taxable = create_investment_account(balance: 0, cash_balance: 0, currency: "USD")
    security = Security.create!(ticker: "AAPL", name: "Apple")

    Holding.create!(
      account: ira, security: security, date: Date.current,
      qty: 5, price: 200, amount: 1000, currency: "USD"
    )

    negative = Holding.new(
      account: taxable, security: security, date: Date.current,
      qty: 2, price: 250, amount: -500, currency: "USD"
    )
    negative.save!(validate: false)

    # Trades give both rows a cost basis, so combined_holding_trend actually has
    # something to combine — without them Holding#trend is nil and the trend
    # half of the filtering would go unexercised.
    create_trade_for(account: ira, security: security, qty: 5, price: 200)
    create_trade_for(account: taxable, security: security, qty: 2, price: 250)

    top = @statement.top_holdings(limit: 5)

    assert_equal [ "AAPL" ], top.map(&:ticker)
    assert_equal Money.new(1000, "USD"), top.first.amount_money
    assert_in_delta 100.0, top.first.weight, 0.01

    # The bad row must not reach the trend either: netting it in would give
    # current 500 (1000 + -500) against previous 1500.
    assert_equal Money.new(1000, "USD"), top.first.trend.current
    assert_equal Money.new(1000, "USD"), top.first.trend.previous
  end

  test "top_holdings computes trends only for the selected limit" do
    large = create_investment_account(balance: 5000, cash_balance: 0)
    small = create_investment_account(balance: 1000, cash_balance: 0)

    top_security = Security.create!(ticker: "TOP1", name: "Top One")
    skipped_security = Security.create!(ticker: "SKIP", name: "Skipped")

    Holding.create!(
      account: large, security: top_security, date: Date.current,
      qty: 50, price: 100, amount: 5000, currency: "USD",
      cost_basis: 90, cost_basis_locked: true
    )
    Holding.create!(
      account: small, security: skipped_security, date: Date.current,
      qty: 10, price: 100, amount: 1000, currency: "USD",
      cost_basis: 90, cost_basis_locked: true
    )

    # Only the one holding in the selected top security should ask for a trend
    Holding.any_instance.expects(:trend).once.returns(nil)

    top = @statement.top_holdings(limit: 1)

    assert_equal %w[TOP1], top.map(&:ticker)
  end

  # allocation shares top_holdings' denominator, and the part of the portfolio
  # no holding accounts for is its own cash row, so the weights sum to 100.
  test "allocation rolls up duplicate securities and weights sum to 100%" do
    # Coherent balances: each account's balance is its holdings plus its cash,
    # so the weight residual is genuinely cash and not stale balance data.
    ira = create_investment_account(balance: 3000, cash_balance: 0, currency: "USD")
    taxable = create_investment_account(balance: 2000, cash_balance: 1500, currency: "USD")

    aapl = Security.create!(ticker: "AAPL", name: "Apple")
    msft = Security.create!(ticker: "MSFT", name: "Microsoft")

    Holding.create!(
      account: ira, security: aapl, date: Date.current,
      qty: 10, price: 100, amount: 1000, currency: "USD"
    )
    Holding.create!(
      account: taxable, security: aapl, date: Date.current,
      qty: 5, price: 100, amount: 500, currency: "USD"
    )
    Holding.create!(
      account: ira, security: msft, date: Date.current,
      qty: 20, price: 100, amount: 2000, currency: "USD"
    )

    allocation = @statement.allocation

    # Portfolio 5000 (account balances) vs holdings 3500: the 1500 the
    # holdings do not explain is reported as a cash row so the weights still
    # sum to 100 and MSFT carries the same 40% here as in top_holdings.
    assert_equal 3, allocation.size
    assert_equal %w[MSFT AAPL CASH], allocation.map(&:ticker)
    assert_equal Money.new(1500, "USD"), allocation.find { |a| a.ticker == "AAPL" }.amount
    assert_in_delta 40.0, allocation.first.weight, 0.01
    assert allocation.last.cash?
    assert_equal Money.new(1500, "USD"), allocation.last.amount
    assert_in_delta 100.0, allocation.sum(&:weight), 0.01
  end

  # The latent bug behind the divergence: the two methods used different
  # denominators, so one security could report two percentages. Nothing renders
  # allocation today, so this guards whoever wires it up.
  test "top_holdings and allocation report the same weight for a security" do
    account = create_investment_account(balance: 10_000, cash_balance: 4000, currency: "USD")
    security = Security.create!(ticker: "VOO", name: "Vanguard S&P 500")

    Holding.create!(
      account: account, security: security, date: Date.current,
      qty: 30, price: 200, amount: 6000, currency: "USD"
    )

    top_weight = @statement.top_holdings(limit: 1).first.weight
    allocation = @statement.allocation
    allocation_weight = allocation.find { |row| row.ticker == "VOO" }.weight

    assert_in_delta 60.0, top_weight, 0.01
    assert_equal top_weight, allocation_weight
    assert_equal [ "VOO", "CASH" ], allocation.map(&:ticker)
    assert_in_delta 40.0, allocation.last.weight, 0.01
    assert_equal I18n.t("models.investment_statement.cash"), allocation.last.name
    assert_nil allocation.last.security
    assert_nil allocation.last.trend
  end

  test "allocation omits the cash row when account balances are a stale zero" do
    account = create_investment_account(balance: 0, cash_balance: 0, currency: "USD")
    security = Security.create!(ticker: "AAPL", name: "Apple")

    Holding.create!(
      account: account, security: security, date: Date.current,
      qty: 10, price: 200, amount: 2000, currency: "USD"
    )

    allocation = @statement.allocation

    assert_equal %w[AAPL], allocation.map(&:ticker)
    assert_in_delta 100.0, allocation.first.weight, 0.01
  end

  # A margin balance or an unsettled buy puts portfolio value (960) below the
  # holdings (1000): the residual is negative, so there is no cash row.
  test "allocation shows no cash row when cash is negative" do
    account = create_investment_account(balance: 960, cash_balance: -40, currency: "USD")
    security = Security.create!(ticker: "VOO", name: "Vanguard S&P 500")
    Holding.create!(account: account, security: security, date: Date.current, qty: 5, price: 200, amount: 1000, currency: "USD")

    allocation = @statement.allocation

    assert_equal %w[VOO], allocation.map(&:ticker), "negative cash must not produce a cash row"
    assert_in_delta 100.0, allocation.first.weight, 0.01
  end

  # A portfolio of cash alone is all cash, as every other grouping reports it,
  # rather than an empty allocation.
  test "allocation of a portfolio holding only cash is one cash row" do
    create_investment_account(balance: 2000, cash_balance: 2000, currency: "USD")

    allocation = @statement.allocation

    assert_equal [ [ "CASH", Money.new(2000, "USD"), BigDecimal("100") ] ], allocation.map { |row| [ row.ticker, row.amount, row.weight ] }
    assert_equal @statement.allocation_by("asset_class").map(&:amount), allocation.map(&:amount)
  end

  # Characterisation: every field the dashboard's investment summary, the
  # Reports investment section and the printed report read from a top_holdings
  # row, on a portfolio with account cash and one security in two accounts and
  # two currencies. Allocation's own cash row must leave all of it unchanged.
  test "top_holdings reports the same rows to its callers whatever allocation adds" do
    usd = create_investment_account(balance: 3000, cash_balance: 1000, currency: "USD")
    eur = create_investment_account(balance: 1000, cash_balance: 0, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)
    voo = Security.create!(ticker: "VOO", name: "Vanguard S&P 500")
    nameless = Security.create!(ticker: "NONAME")
    Holding.create!(account: usd, security: voo, date: Date.current, qty: 5, price: 200, amount: 1000, currency: "USD")
    Holding.create!(account: eur, security: voo, date: Date.current, qty: 5, price: 200, amount: 1000, currency: "EUR")
    Holding.create!(account: usd, security: nameless, date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD")

    top = @statement.top_holdings(limit: 5)

    # Portfolio 3000 + 1100 = 4100. VOO 1000 + 1100 = 2100 (51.22%); NONAME 1000 (24.39%).
    assert_equal [ [ voo, "VOO", "Vanguard S&P 500", Money.new(2100, "USD"), BigDecimal("51.22") ],
                   [ nameless, "NONAME", "NONAME", Money.new(1000, "USD"), BigDecimal("24.39") ] ],
                 top.map { |row| [ row.security, row.ticker, row.name, row.amount_money, row.weight ] }
    assert_equal top.map(&:weight), @statement.allocation.first(2).map(&:weight),
                 "allocation's security rows carry the weights top_holdings reports"
  end

  test "allocation weights sum to 100% with mixed currencies" do
    usd_account = create_investment_account(balance: 2100, currency: "USD")
    eur_account = create_investment_account(balance: 2000, currency: "EUR")

    usd_security = Security.create!(ticker: "AAPL", name: "Apple")
    eur_security = Security.create!(ticker: "ASML", name: "ASML")

    Holding.create!(
      account: usd_account, security: usd_security, date: Date.current,
      qty: 10, price: 210, amount: 2100, currency: "USD"
    )
    Holding.create!(
      account: eur_account, security: eur_security, date: Date.current,
      qty: 4, price: 500, amount: 2000, currency: "EUR"
    )

    ExchangeRate.create!(
      from_currency: "EUR", to_currency: "USD",
      date: Date.current, rate: 1.1
    )

    allocation = @statement.allocation
    assert_equal 2, allocation.size
    assert_in_delta 100.0, allocation.sum(&:weight), 0.01
    # Every row is labeled in family currency
    assert allocation.all? { |a| a.amount.currency.iso_code == "USD" }
  end

  test "unrealized_gains sums in family currency with mixed-currency holdings" do
    usd_account = create_investment_account(balance: 2100, currency: "USD")
    eur_account = create_investment_account(balance: 2000, currency: "EUR")

    usd_security = Security.create!(ticker: "AAPL", name: "Apple")
    eur_security = Security.create!(ticker: "ASML", name: "ASML")

    Holding.create!(
      account: usd_account, security: usd_security, date: Date.current,
      qty: 10, price: 210, amount: 2100, currency: "USD",
      cost_basis: 200, cost_basis_locked: true
    )
    Holding.create!(
      account: eur_account, security: eur_security, date: Date.current,
      qty: 4, price: 500, amount: 2000, currency: "EUR",
      cost_basis: 450, cost_basis_locked: true
    )

    ExchangeRate.create!(
      from_currency: "EUR", to_currency: "USD",
      date: Date.current, rate: 1.1
    )

    # AAPL unrealized = 2100 - (10 * 200) = 100 USD
    # ASML unrealized = 2000 - (4 * 450) = 200 EUR → 220 USD @ 1.1
    # Total = 320 USD
    assert_in_delta 320, @statement.unrealized_gains, 0.001
    assert_equal "USD", @statement.unrealized_gains_money.currency.iso_code
  end

  test "unrealized_gains_trend is denominated in family currency" do
    usd_account = create_investment_account(balance: 2100, currency: "USD")
    eur_account = create_investment_account(balance: 2000, currency: "EUR")

    usd_security = Security.create!(ticker: "AAPL", name: "Apple")
    eur_security = Security.create!(ticker: "ASML", name: "ASML")

    Holding.create!(
      account: usd_account, security: usd_security, date: Date.current,
      qty: 10, price: 210, amount: 2100, currency: "USD",
      cost_basis: 200, cost_basis_locked: true
    )
    Holding.create!(
      account: eur_account, security: eur_security, date: Date.current,
      qty: 4, price: 500, amount: 2000, currency: "EUR",
      cost_basis: 450, cost_basis_locked: true
    )

    ExchangeRate.create!(
      from_currency: "EUR", to_currency: "USD",
      date: Date.current, rate: 1.1
    )

    trend = @statement.unrealized_gains_trend
    assert_equal "USD", trend.current.currency.iso_code
    assert_equal "USD", trend.previous.currency.iso_code
    # current = 2100 USD + (2000 EUR * 1.1) = 4300 USD
    assert_in_delta 4300, trend.current.amount, 0.001
    # previous (cost basis) = (10 * 200) USD + (4 * 450 * 1.1) EUR→USD = 2000 + 1980 = 3980 USD
    assert_in_delta 3980, trend.previous.amount, 0.001
  end

  # ------------------------------ period return: unconvertible accounts

  # ExchangeRate.rate_sql leaves an unconvertible row out on its own, but row
  # by row. The two legs read different rows, so an account is left out of
  # both or neither, and the count says how many were left out.
  test "an account whose in-period rows have no rate is left out of both legs" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current)
    usd = create_investment_account(balance: 10_500)
    switched = create_investment_account(balance: 5000)
    usd.balances.create!(date: period.date_range.begin - 1.day, balance: 10_000,
                         currency: "USD", start_non_cash_balance: 10_000, net_market_flows: 0)
    usd.balances.create!(date: period.date_range.end, balance: 10_500,
                         currency: "USD", start_non_cash_balance: 10_000, net_market_flows: 500)
    # Start value in the family currency, flows after a switch to a currency
    # with no rate anywhere.
    switched.balances.create!(date: period.date_range.begin - 1.day, balance: 4000,
                              currency: "USD", start_non_cash_balance: 4000, net_market_flows: 0)
    switched.balances.create!(date: period.date_range.end, balance: 4000,
                              currency: "EUR", start_non_cash_balance: 4000, net_market_flows: 300)

    trend = @statement.period_return_trend(period: period)

    assert_equal 10_000, trend.previous.amount, "the start value stayed while its flows were dropped"
    assert_equal 10_500, trend.current.amount
    assert_equal 1, @statement.period_return_unconvertible_count(period: period)
  end

  test "an account whose start value has no rate is left out of both legs" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current)
    usd = create_investment_account(balance: 10_500)
    switched = create_investment_account(balance: 5000)
    usd.balances.create!(date: period.date_range.begin - 1.day, balance: 10_000,
                         currency: "USD", start_non_cash_balance: 10_000, net_market_flows: 0)
    usd.balances.create!(date: period.date_range.end, balance: 10_500,
                         currency: "USD", start_non_cash_balance: 10_000, net_market_flows: 500)
    switched.balances.create!(date: period.date_range.begin - 1.day, balance: 4000,
                              currency: "EUR", start_non_cash_balance: 4000, net_market_flows: 0)
    switched.balances.create!(date: period.date_range.end, balance: 4000,
                              currency: "USD", start_non_cash_balance: 4000, net_market_flows: 300)

    trend = @statement.period_return_trend(period: period)

    assert_equal 10_000, trend.previous.amount
    assert_equal 10_500, trend.current.amount, "the flows stayed while their start value was dropped"
    assert_equal 1, @statement.period_return_unconvertible_count(period: period)
  end

  test "an account whose currency has no rate at all is counted as left out" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current)
    usd = create_investment_account(balance: 10_500)
    eur = create_investment_account(balance: 5000, currency: "EUR")
    [ [ usd, "USD" ], [ eur, "EUR" ] ].each do |account, currency|
      account.balances.create!(date: period.date_range.begin - 1.day, balance: 10_000,
                               currency: currency, start_non_cash_balance: 10_000, net_market_flows: 0)
      account.balances.create!(date: period.date_range.end, balance: 10_500,
                               currency: currency, start_non_cash_balance: 10_000, net_market_flows: 500)
    end
    # A rate from EUR to another currency does not convert it into USD.
    ExchangeRate.create!(from_currency: "EUR", to_currency: "AUD", date: period.date_range.begin, rate: 9)

    trend = @statement.period_return_trend(period: period)

    assert_equal 10_000, trend.previous.amount
    assert_equal 10_500, trend.current.amount
    assert_equal 1, @statement.period_return_unconvertible_count(period: period)
  end

  test "an account whose currency has a rate is converted and not counted" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current)
    eur = create_investment_account(balance: 5000, currency: "EUR")
    eur.balances.create!(date: period.date_range.begin - 1.day, balance: 1000,
                         currency: "EUR", start_non_cash_balance: 1000, net_market_flows: 0)
    eur.balances.create!(date: period.date_range.end, balance: 1100,
                         currency: "EUR", start_non_cash_balance: 1000, net_market_flows: 100)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: period.date_range.begin - 30, rate: 2)

    trend = @statement.period_return_trend(period: period)

    assert trend, "the account was left out although its currency has a rate"
    assert_equal 2000, trend.previous.amount
    assert_equal 2200, trend.current.amount
    assert_equal 0, @statement.period_return_unconvertible_count(period: period)
  end

  # Only the rows the two legs read decide it: an older row in a currency
  # with no rate changes nothing in this period's figure.
  test "an unconvertible row before the start value does not leave the account out" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current)
    account = create_investment_account(balance: 10_500)
    account.balances.create!(date: period.date_range.begin - 60.days, balance: 3000,
                             currency: "EUR", start_non_cash_balance: 3000, net_market_flows: 0)
    account.balances.create!(date: period.date_range.begin - 1.day, balance: 10_000,
                             currency: "USD", start_non_cash_balance: 10_000, net_market_flows: 0)
    account.balances.create!(date: period.date_range.end, balance: 10_500,
                             currency: "USD", start_non_cash_balance: 10_000, net_market_flows: 500)

    trend = @statement.period_return_trend(period: period)

    assert trend, "the account was left out for a row neither leg reads"
    assert_equal 10_000, trend.previous.amount
    assert_equal 10_500, trend.current.amount
    assert_equal 0, @statement.period_return_unconvertible_count(period: period)
  end

  # A buy in a currency with no rate into the account's is dropped from the
  # balance by the sync, while the units it bought still rise in the
  # holdings: counted, the buy would read as a market gain of its full value.
  test "a synced buy with no rate into the account currency leaves the account out of the period return" do
    opening_positions_accounts
    account = create_investment_account(balance: 0)
    ExchangeRate.where(from_currency: "EUR", to_currency: "USD").delete_all
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    create_anchor_entry(account: account, date: Date.new(2026, 2, 27), amount: 1000)
    create_foreign_buy_trade(account: account, date: Date.new(2026, 3, 10))
    materialize_account_balances(account)

    trend = @statement.period_return_trend(period: opening_positions_period)

    assert_equal 10_000, trend.previous.amount
    assert_equal 10_200, trend.current.amount, "the bought units counted as a gain"
    assert_equal 1, @statement.period_return_unconvertible_count(period: opening_positions_period)
  end

  # Same dropped buy, but the holding is priced in the account's currency, so
  # no row is valued at parity: only the unrated-trade exclusion can leave
  # this account out.
  test "an unrated buy priced in the account currency leaves the account out through its trade alone" do
    opening_positions_accounts
    account = create_investment_account(balance: 0)
    ExchangeRate.where(from_currency: "EUR", to_currency: "USD").delete_all
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    security = create_portfolio_security
    Security::Price.create!(security: security, date: Date.new(2026, 3, 10), price: 100, currency: "USD")
    create_anchor_entry(account: account, date: Date.new(2026, 2, 27), amount: 1000)
    create_foreign_buy_trade(account: account, security: security, date: Date.new(2026, 3, 10))
    materialize_account_balances(account)

    refute account.balances.find_by!(date: Date.new(2026, 3, 10)).holdings_valued_at_parity

    trend = @statement.period_return_trend(period: opening_positions_period)

    assert_equal 10_200, trend.current.amount, "the bought units counted as a gain"
    assert_equal 1, @statement.period_return_unconvertible_count(period: opening_positions_period)
  end

  # A stored rate converts the buy itself, so the trade is not unrated; the
  # holding it bought is still valued at 1:1 for want of a table rate, and
  # the parity row alone leaves the account out.
  test "a buy with only a stored rate leaves the account out through its parity-valued holding" do
    opening_positions_accounts
    account = create_investment_account(balance: 0)
    ExchangeRate.where(from_currency: "EUR", to_currency: "USD").delete_all
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    create_anchor_entry(account: account, date: Date.new(2026, 2, 27), amount: 1000)
    create_foreign_buy_trade(account: account, date: Date.new(2026, 3, 10), stored_rate: 2)
    materialize_account_balances(account)

    assert account.balances.find_by!(date: Date.new(2026, 3, 10)).holdings_valued_at_parity
    refute_includes @statement.send(:period_return_unrated_trade_account_ids, opening_positions_period), account.id

    trend = @statement.period_return_trend(period: opening_positions_period)

    assert_equal 10_200, trend.current.amount
    assert_equal 1, @statement.period_return_unconvertible_count(period: opening_positions_period)
  end

  # With a table rate the sync converts both the buy and the holding, so the
  # account stays in and its market move (none: buy at cost) counts.
  test "a synced buy with a table rate stays in the period return" do
    opening_positions_accounts
    account = create_investment_account(balance: 0)
    ExchangeRate.where(from_currency: "EUR", to_currency: "USD").delete_all
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.new(2026, 3, 9), rate: 2)
    create_anchor_entry(account: account, date: Date.new(2026, 2, 27), amount: 1000)
    create_foreign_buy_trade(account: account, date: Date.new(2026, 3, 10))
    materialize_account_balances(account)

    refute account.balances.find_by!(date: Date.new(2026, 3, 10)).holdings_valued_at_parity

    trend = @statement.period_return_trend(period: opening_positions_period)

    assert_equal 11_000, trend.previous.amount
    assert_equal 11_200, trend.current.amount
    assert_equal 0, @statement.period_return_unconvertible_count(period: opening_positions_period)
  end

  # The bound is the rows the two legs read: a parity row or an unrated trade
  # dated on the last balance row before the period feeds the start value, so
  # either leaves its account out.
  test "a parity row or an unrated trade on the last row before the period leaves the account out" do
    opening_positions_accounts
    ExchangeRate.where(from_currency: "EUR", to_currency: "USD").delete_all

    parity = create_investment_account(balance: 0)
    parity.balances.create!(date: Date.new(2026, 2, 28), balance: 1100, currency: "USD",
                            start_non_cash_balance: 100, net_market_flows: 100, holdings_valued_at_parity: true)
    parity.balances.create!(date: Date.new(2026, 3, 28), balance: 1200, currency: "USD",
                            start_non_cash_balance: 100, net_market_flows: 100)

    unrated = create_investment_account(balance: 0)
    create_foreign_buy_trade(account: unrated, date: Date.new(2026, 2, 28))
    unrated.balances.create!(date: Date.new(2026, 2, 28), balance: 1000, currency: "USD",
                             start_non_cash_balance: 0, net_market_flows: 100)
    unrated.balances.create!(date: Date.new(2026, 3, 28), balance: 1100, currency: "USD",
                             start_non_cash_balance: 100, net_market_flows: 100)

    trend = @statement.period_return_trend(period: opening_positions_period)

    assert_equal 10_000, trend.previous.amount
    assert_equal 10_200, trend.current.amount
    assert_equal 2, @statement.period_return_unconvertible_count(period: opening_positions_period)
  end

  test "period_return_trend returns nil when no balance data in period" do
    period = Period.custom(start_date: 10.years.ago.to_date, end_date: 9.years.ago.to_date)
    assert_nil @statement.period_return_trend(period: period)
  end

  test "period_return_trend returns nil when start portfolio value is zero" do
    account = create_investment_account(balance: 5000)
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current)
    # Balance only inside the period — nothing strictly before period_start means start_value = 0
    account.balances.create!(
      date: period.date_range.begin,
      balance: 5000,
      currency: @family.currency,
      net_market_flows: 200
    )
    assert_nil @statement.period_return_trend(period: period)
  end

  # A held for years; B's history starts on 10 March with positions it already
  # held, which its first row books as 5,000 of market. They arrived, so the
  # period return is A's 200 and B's later 100, not 5,300.
  test "period_return_trend does not count an arriving account's opening positions as a return" do
    _held, arriving = opening_positions_accounts

    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 5_000, currency: "USD", net_market_flows: 5_000)
    arriving.balances.create!(date: Date.new(2026, 3, 28), balance: 5_100, currency: "USD",
                              start_non_cash_balance: 5_000, net_market_flows: 100)

    trend = @statement.period_return_trend(period: opening_positions_period)

    assert_equal 10_000, trend.previous.amount
    assert_equal 10_300, trend.current.amount
  end

  # B opens holding 500 units it did not buy that day, buys 1 at 100 and closes
  # at 110: 501 x 110 = 55,110, booked as 55,010 of market. The 500 held at the
  # open arrived; the bought unit's 10 is a return.
  test "period_return_trend keeps the gain on units bought beside an arriving account's opening positions" do
    _held, arriving = opening_positions_accounts
    security = create_portfolio_security
    create_portfolio_trade(account: arriving, security: security, qty: 1, price: 100, date: Date.new(2026, 3, 10))
    arriving.holdings.create!(security: security, date: Date.new(2026, 3, 10), qty: 501, price: 110,
                              amount: 55_110, currency: "USD")
    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 55_110, currency: "USD",
                              start_cash_balance: 100, cash_outflows: 100, non_cash_inflows: 100,
                              net_market_flows: 55_010)

    trend = @statement.period_return_trend(period: opening_positions_period)

    assert_equal 10_210, trend.current.amount
  end

  # B opens holding 10 units, sells 4 at 100 and closes at 100: 600 held and
  # 400 sold, booked as 1,000 of market. All 10 were held at the open.
  test "period_return_trend does not count an arriving account's opening positions as a return beside a sale" do
    _held, arriving = opening_positions_accounts
    security = create_portfolio_security
    create_portfolio_trade(account: arriving, security: security, qty: -4, price: 100, date: Date.new(2026, 3, 10))
    arriving.holdings.create!(security: security, date: Date.new(2026, 3, 10), qty: 6, price: 100,
                              amount: 600, currency: "USD")
    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 1_000, currency: "USD",
                              cash_inflows: 400, non_cash_outflows: 400, net_market_flows: 1_000)

    trend = @statement.period_return_trend(period: opening_positions_period)

    assert_equal 10_200, trend.current.amount
  end

  # A sale of a whole opening position leaves no holdings row, so the sold
  # units are valued at the trade's own price: 10 held, all sold at 100.
  test "period_return_trend does not count the sale of a whole opening position as a return" do
    _held, arriving = opening_positions_accounts
    create_portfolio_trade(account: arriving, qty: -10, price: 100, date: Date.new(2026, 3, 10))
    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 1_000, currency: "USD",
                              cash_inflows: 1_000, non_cash_outflows: 1_000, net_market_flows: 1_000)

    trend = @statement.period_return_trend(period: opening_positions_period)

    assert_equal 10_200, trend.current.amount
  end

  # A buy with no holdings row is in neither the close's holdings nor the
  # traded units: the 500 held at the open arrive whole, and the unpriced
  # unit's 100 is the balance's loss.
  test "period_return_trend leaves the opening positions whole beside a buy with no holdings row" do
    _held, arriving = opening_positions_accounts
    security = create_portfolio_security
    create_portfolio_trade(account: arriving, qty: 1, price: 100, date: Date.new(2026, 3, 10))
    arriving.holdings.create!(security: security, date: Date.new(2026, 3, 10), qty: 500, price: 110,
                              amount: 55_000, currency: "USD")
    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 55_000, currency: "USD",
                              start_cash_balance: 100, cash_outflows: 100, non_cash_inflows: 100,
                              net_market_flows: 54_900)

    trend = @statement.period_return_trend(period: opening_positions_period)

    assert_equal 10_100, trend.current.amount
  end

  # A round trip with no holdings row left: nothing was held at the open, so
  # the 100 it made is a return.
  test "period_return_trend counts a round trip with no holdings row on a first row as a return" do
    _held, arriving = opening_positions_accounts
    security = create_portfolio_security
    create_portfolio_trade(account: arriving, security: security, qty: 10, price: 100, date: Date.new(2026, 3, 10))
    create_portfolio_trade(account: arriving, security: security, qty: -10, price: 110, date: Date.new(2026, 3, 10))
    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 1_100, currency: "USD",
                              start_cash_balance: 1_000, cash_inflows: 1_100, cash_outflows: 1_000,
                              non_cash_inflows: 1_000, non_cash_outflows: 1_100, net_market_flows: 100)

    assert_equal 10_300, @statement.period_return_trend(period: opening_positions_period).current.amount
  end

  # 10 held at the open, 5 bought at 100, all 15 sold at 110: the 10 held
  # arrive at the sale price, and the bought units' 50 is a return.
  test "period_return_trend opens only the net units sold with no holdings row on a first row" do
    _held, arriving = opening_positions_accounts
    security = create_portfolio_security
    create_portfolio_trade(account: arriving, security: security, qty: 5, price: 100, date: Date.new(2026, 3, 10))
    create_portfolio_trade(account: arriving, security: security, qty: -15, price: 110, date: Date.new(2026, 3, 10))
    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 1_650, currency: "USD",
                              start_cash_balance: 500, cash_inflows: 1_650, cash_outflows: 500,
                              non_cash_inflows: 500, non_cash_outflows: 1_650, net_market_flows: 1_150)

    assert_equal 10_250, @statement.period_return_trend(period: opening_positions_period).current.amount
  end

  # More bought than sold with no holdings row: nothing was sold on net, so
  # nothing opens and the balance's -450 stands.
  test "period_return_trend opens nothing for a sale beside a larger buy with no holdings row" do
    _held, arriving = opening_positions_accounts
    security = create_portfolio_security
    create_portfolio_trade(account: arriving, security: security, qty: 10, price: 100, date: Date.new(2026, 3, 10))
    create_portfolio_trade(account: arriving, security: security, qty: -5, price: 110, date: Date.new(2026, 3, 10))
    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 550, currency: "USD",
                              start_cash_balance: 1_000, cash_inflows: 550, cash_outflows: 1_000,
                              non_cash_inflows: 1_000, non_cash_outflows: 550, net_market_flows: -450)

    assert_equal 9_750, @statement.period_return_trend(period: opening_positions_period).current.amount
  end

  # A sale nets only against its own security: the 10 held and sold arrive
  # beside another security's buy with no holdings row, whose 1,000 is a loss.
  test "period_return_trend nets a sale with no holdings row against its own security only" do
    _held, arriving = opening_positions_accounts
    create_portfolio_trade(account: arriving, qty: -10, price: 100, date: Date.new(2026, 3, 10))
    create_portfolio_trade(account: arriving, qty: 10, price: 100, date: Date.new(2026, 3, 10))
    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 1_000, currency: "USD",
                              start_cash_balance: 1_000, cash_inflows: 1_000, cash_outflows: 1_000,
                              non_cash_inflows: 1_000, non_cash_outflows: 1_000, net_market_flows: 0)

    assert_equal 9_200, @statement.period_return_trend(period: opening_positions_period).current.amount
  end

  # A sale with no holdings row is valued in its own currency at the rate the
  # trade carries, as the balance converted it, so a currency with no stored
  # rate does not leave the account out.
  test "period_return_trend values a sale with no holdings row at the trade's own exchange rate" do
    _held, arriving = opening_positions_accounts
    security = create_portfolio_security
    arriving.entries.create!(
      name: "Sell", date: Date.new(2026, 3, 10), amount: -1_000, currency: "EUR",
      entryable: Trade.new(security: security, qty: -10, price: 100, currency: "EUR",
                           investment_activity_label: "Sell", extra: { "exchange_rate" => 2 })
    )
    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 2_000, currency: "USD",
                              cash_inflows: 2_000, non_cash_outflows: 2_000, net_market_flows: 2_000)

    trend = @statement.period_return_trend(period: opening_positions_period)

    assert_equal 0, @statement.period_return_unconvertible_count(period: opening_positions_period)
    assert_equal 10_200, trend.current.amount
  end

  # A rate stored on a trade in the account's own currency is not applied.
  test "period_return_trend ignores an exchange rate on a sale in the account's currency" do
    _held, arriving = opening_positions_accounts
    arriving.entries.create!(
      name: "Sell", date: Date.new(2026, 3, 10), amount: -1_000, currency: "USD",
      entryable: Trade.new(security: create_portfolio_security, qty: -10, price: 100, currency: "USD",
                           investment_activity_label: "Sell", extra: { "exchange_rate" => 2 })
    )
    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 1_000, currency: "USD",
                              cash_inflows: 1_000, non_cash_outflows: 1_000, net_market_flows: 1_000)

    assert_equal 10_200, @statement.period_return_trend(period: opening_positions_period).current.amount
  end

  # A stored rate that is not positive is not used, so the sale needs a rate
  # from the table like any other.
  test "period_return_trend does not apply a non-positive exchange rate on a sale" do
    _held, arriving = opening_positions_accounts
    entry = arriving.entries.create!(
      name: "Sell", date: Date.new(2026, 3, 10), amount: -1_000, currency: "EUR",
      entryable: Trade.new(security: create_portfolio_security, qty: -10, price: 100, currency: "EUR",
                           investment_activity_label: "Sell")
    )
    entry.entryable.update_column(:extra, { "exchange_rate" => 0 })
    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 0, currency: "USD")

    assert_equal 1, @statement.period_return_unconvertible_count(period: opening_positions_period)
  end

  # A sale with no holdings row converts from the entry's currency, as the
  # balance converted it, even where an edit left the trade's currency behind.
  test "period_return_trend converts a sale with no holdings row from the entry's currency" do
    _held, arriving = opening_positions_accounts
    arriving.entries.create!(
      name: "Sell", date: Date.new(2026, 3, 10), amount: -1_000, currency: "EUR",
      entryable: Trade.new(security: create_portfolio_security, qty: -10, price: 100, currency: "USD",
                           investment_activity_label: "Sell")
    )
    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 0, currency: "USD")

    assert_equal 1, @statement.period_return_unconvertible_count(period: opening_positions_period)
  end

  # The two readers of a first-row sale with no holdings row decide alike
  # whether it converts: Portfolio::DailyReturns marks the opening's
  # contribution short, and period_return_trend leaves the account out.
  test "period_return_trend and the daily returns agree on whether a sale with no holdings row converts" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.new(2026, 3, 1), rate: 3)
    cases = {
      "entry EUR, trade USD, no rate" => [ { entry: "EUR", trade: "USD", rate: nil, table: false }, true ],
      "a stored rate written as the string 2" => [ { entry: "EUR", trade: "EUR", rate: "2", table: false }, false ],
      "a stored rate of 0 beside a table rate" => [ { entry: "EUR", trade: "EUR", rate: 0, table: true }, true ]
    }

    cases.each do |name, (shape, unconvertible)|
      ExchangeRate.where(from_currency: "EUR", to_currency: "USD").delete_all unless shape[:table]
      ExchangeRate.find_or_create_by!(from_currency: "EUR", to_currency: "USD", date: Date.new(2026, 3, 1)) { |r| r.rate = 3 } if shape[:table]
      account = create_investment_account(balance: 0)
      entry = account.entries.create!(
        name: "Sell", date: Date.new(2026, 3, 10), amount: -1_000, currency: shape[:entry],
        entryable: Trade.new(security: create_portfolio_security, qty: -10, price: 100, currency: shape[:trade],
                             investment_activity_label: "Sell")
      )
      entry.entryable.update_column(:extra, { "exchange_rate" => shape[:rate] }) unless shape[:rate].nil?
      account.balances.create!(date: Date.new(2026, 3, 10), balance: 2_000, currency: "USD",
                               cash_inflows: 2_000, non_cash_outflows: 2_000, net_market_flows: 2_000)

      statement = InvestmentStatement.new(@family, user: nil)
      left_out = statement.send(:period_return_unconvertible_account_ids, opening_positions_period).include?(account.id)
      daily = Portfolio::DailyReturns.new(account_ids: [ account.id ], currency: "USD", period: opening_positions_period)
      short = daily.rows.find { |row| row.date == Date.new(2026, 3, 10) }.contribution_rate_missing

      assert_equal unconvertible, left_out, "period_return_trend, #{name}"
      assert_equal unconvertible, short, "daily returns, #{name}"
      account.destroy!
    end
  end

  # A first-row sale with no holdings row or stored rate converts at a table
  # rate the balance could have used: on its date or up to
  # NEAREST_RATE_LOOKBACK_DAYS before, never later. Outside that the balance
  # dropped it, so both readers leave the opening unknown.
  test "period_return_trend and the daily returns convert a sale with no holdings row within the lookback only" do
    cases = {
      "a rate 3 days before" => [ Date.new(2026, 3, 7), false ],
      "a rate 10 days before" => [ Date.new(2026, 2, 28), true ],
      "a rate only after" => [ Date.new(2026, 3, 12), true ]
    }

    cases.each do |name, (rate_date, unconvertible)|
      ExchangeRate.where(from_currency: "EUR", to_currency: "USD").delete_all
      ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: rate_date, rate: 2)
      account = create_investment_account(balance: 0)
      account.entries.create!(
        name: "Sell", date: Date.new(2026, 3, 10), amount: -1_000, currency: "EUR",
        entryable: Trade.new(security: create_portfolio_security, qty: -10, price: 100, currency: "EUR",
                             investment_activity_label: "Sell")
      )
      account.balances.create!(date: Date.new(2026, 3, 10), balance: 2_000, currency: "USD",
                               cash_inflows: 2_000, non_cash_outflows: 2_000, net_market_flows: 2_000)

      statement = InvestmentStatement.new(@family, user: nil)
      left_out = statement.send(:period_return_unconvertible_account_ids, opening_positions_period).include?(account.id)
      daily = Portfolio::DailyReturns.new(account_ids: [ account.id ], currency: "USD", period: opening_positions_period)
      short = daily.rows.find { |row| row.date == Date.new(2026, 3, 10) }.contribution_rate_missing

      assert_equal unconvertible, left_out, "period_return_trend, #{name}"
      assert_equal unconvertible, short, "daily returns, #{name}"
      account.destroy!
    end
  end

  # A unit priced at zero is worth nothing at any rate.
  test "period_return_trend keeps an account whose first-row traded units are worth nothing" do
    _held, arriving = opening_positions_accounts
    security = create_portfolio_security
    create_portfolio_trade(account: arriving, security: security, qty: 5, price: 0, label: "Transfer", date: Date.new(2026, 3, 10))
    arriving.holdings.create!(security: security, date: Date.new(2026, 3, 10), qty: 5, price: 0,
                              amount: 0, currency: "EUR")
    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 0, currency: "USD")

    assert_equal 0, @statement.period_return_unconvertible_count(period: opening_positions_period)
    assert_equal 0, @statement.period_return_unpriced_count(period: opening_positions_period)
  end

  # B opens holding 10 units, sells 5 at 110 and journals 5 out at price 0,
  # leaving the row Holding::ForwardCalculator writes when the journal's zero
  # is the day's only price: qty 0 at 0. What B opened holding is unknown, so
  # B is left out and counted, and A's 200 stands alone.
  test "period_return_trend leaves out an account whose first row journals out units at a zero-priced holding" do
    _held, arriving = opening_positions_accounts
    security = create_portfolio_security
    create_portfolio_trade(account: arriving, security: security, qty: -5, price: 110, date: Date.new(2026, 3, 10))
    create_portfolio_trade(account: arriving, security: security, qty: -5, price: 0, label: "Transfer", date: Date.new(2026, 3, 10))
    arriving.holdings.create!(security: security, date: Date.new(2026, 3, 10), qty: 0, price: 0, amount: 0, currency: "USD")
    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 550, currency: "USD",
                              cash_inflows: 550, non_cash_outflows: 550, net_market_flows: 550)

    assert_equal 10_200, @statement.period_return_trend(period: opening_positions_period).current.amount
    assert_equal 1, @statement.period_return_unpriced_count(period: opening_positions_period)
    assert_equal 0, @statement.period_return_unconvertible_count(period: opening_positions_period)
  end

  # As above with no holdings row left, beside a buy of another security that
  # gains 50. B is left out, so its 50 is not counted and A's 200 stands alone.
  test "period_return_trend leaves out an account whose first row journals out unpriced units with no holdings row" do
    _held, arriving = opening_positions_accounts
    security = create_portfolio_security
    bought = create_portfolio_security
    create_portfolio_trade(account: arriving, security: security, qty: -5, price: 110, date: Date.new(2026, 3, 10))
    create_portfolio_trade(account: arriving, security: security, qty: -5, price: 0, label: "Transfer", date: Date.new(2026, 3, 10))
    create_portfolio_trade(account: arriving, security: bought, qty: 10, price: 100, date: Date.new(2026, 3, 10))
    arriving.holdings.create!(security: bought, date: Date.new(2026, 3, 10), qty: 10, price: 105, amount: 1_050, currency: "USD")
    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 1_600, currency: "USD",
                              start_cash_balance: 1_000, cash_inflows: 550, cash_outflows: 1_000,
                              non_cash_inflows: 1_000, non_cash_outflows: 550, net_market_flows: 600)

    assert_equal 10_200, @statement.period_return_trend(period: opening_positions_period).current.amount
    assert_equal 1, @statement.period_return_unpriced_count(period: opening_positions_period)
    assert_equal 0, @statement.period_return_unconvertible_count(period: opening_positions_period)
  end

  # A journal out priced on the trade, on a holdings row priced at 0: the row's
  # zero values it, not the trade's price, so what B opened holding is unknown.
  test "period_return_trend leaves out an account whose first row journals out priced units at a zero-priced holding" do
    _held, arriving = opening_positions_accounts
    security = create_portfolio_security
    create_portfolio_trade(account: arriving, security: security, qty: -5, price: 110, date: Date.new(2026, 3, 10))
    arriving.entries.create!(
      name: "Journal", date: Date.new(2026, 3, 10), amount: 0, currency: "USD",
      entryable: Trade.new(security: security, qty: -5, price: 110, currency: "USD", investment_activity_label: "Transfer")
    )
    arriving.holdings.create!(security: security, date: Date.new(2026, 3, 10), qty: 0, price: 0, amount: 0, currency: "USD")
    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 550, currency: "USD",
                              cash_inflows: 550, non_cash_outflows: 550, net_market_flows: 550)

    assert_equal 10_200, @statement.period_return_trend(period: opening_positions_period).current.amount
    assert_equal 1, @statement.period_return_unpriced_count(period: opening_positions_period)
  end

  # An account left out for want of a rate is counted there only, so the hint
  # names it once even when its opening is unknown as well.
  test "period_return_unpriced_count leaves out an account already counted as unconvertible" do
    _held, arriving = opening_positions_accounts
    security = create_portfolio_security
    priced_in_euros = create_portfolio_security
    create_portfolio_trade(account: arriving, security: security, qty: -5, price: 110, date: Date.new(2026, 3, 10))
    create_portfolio_trade(account: arriving, security: security, qty: -5, price: 0, label: "Transfer", date: Date.new(2026, 3, 10))
    arriving.holdings.create!(security: security, date: Date.new(2026, 3, 10), qty: 0, price: 0, amount: 0, currency: "USD")
    create_portfolio_trade(account: arriving, security: priced_in_euros, qty: 1, price: 100, date: Date.new(2026, 3, 10))
    arriving.holdings.create!(security: priced_in_euros, date: Date.new(2026, 3, 10), qty: 1, price: 110,
                              amount: 110, currency: "EUR")
    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 660, currency: "USD",
                              start_cash_balance: 100, cash_inflows: 550, cash_outflows: 100,
                              non_cash_inflows: 100, non_cash_outflows: 550, net_market_flows: 560)

    assert_equal 1, @statement.period_return_unconvertible_count(period: opening_positions_period)
    assert_equal 0, @statement.period_return_unpriced_count(period: opening_positions_period)
    assert_equal 10_200, @statement.period_return_trend(period: opening_positions_period).current.amount
  end

  # Each shape a journal out on a first row can take that leaves what opened
  # known: priced by its holdings row, priced on the trade, beside a larger
  # buy, a journal in, and a zero-priced sale that is no journal.
  test "period_return_trend keeps an account whose first-row journal out is valued or nets to a buy" do
    cases = {
      "priced by its holdings row" => lambda { |account, security|
        create_portfolio_trade(account: account, security: security, qty: -5, price: 110, date: Date.new(2026, 3, 10))
        create_portfolio_trade(account: account, security: security, qty: -5, price: 0, label: "Transfer", date: Date.new(2026, 3, 10))
        account.holdings.create!(security: security, date: Date.new(2026, 3, 10), qty: 0, price: 110, amount: 0, currency: "USD")
      },
      "priced on the trade" => lambda { |account, security|
        create_portfolio_trade(account: account, security: security, qty: -5, price: 110, date: Date.new(2026, 3, 10))
        account.entries.create!(
          name: "Journal", date: Date.new(2026, 3, 10), amount: 0, currency: "USD",
          entryable: Trade.new(security: security, qty: -5, price: 110, currency: "USD", investment_activity_label: "Transfer")
        )
      },
      "beside a larger buy" => lambda { |account, security|
        create_portfolio_trade(account: account, security: security, qty: 10, price: 100, date: Date.new(2026, 3, 10))
        create_portfolio_trade(account: account, security: security, qty: -5, price: 0, label: "Transfer", date: Date.new(2026, 3, 10))
      },
      "a journal in at a zero-priced holding" => lambda { |account, security|
        create_portfolio_trade(account: account, security: security, qty: 5, price: 0, label: "Transfer", date: Date.new(2026, 3, 10))
        account.holdings.create!(security: security, date: Date.new(2026, 3, 10), qty: 5, price: 0, amount: 0, currency: "USD")
      },
      "a zero-priced sale" => lambda { |account, security|
        create_portfolio_trade(account: account, security: security, qty: -5, price: 0, date: Date.new(2026, 3, 10))
      }
    }

    cases.each do |name, build|
      account = create_investment_account(balance: 0)
      build.call(account, create_portfolio_security)
      account.balances.create!(date: Date.new(2026, 3, 10), balance: 0, currency: "USD")

      statement = InvestmentStatement.new(@family, user: nil)

      assert_equal 0, statement.period_return_unpriced_count(period: opening_positions_period), name
      account.destroy!
    end
  end

  # The two readers of a first-row journal out at price 0 decide alike whether
  # what opened is known: Portfolio::DailyReturns marks the opening's
  # contribution incomplete, and period_return_trend leaves the account out.
  # The journal is internal, so DailyReturns has no other reason to flag it.
  test "period_return_trend and the daily returns agree on whether a zero-priced journal out leaves an opening unknown" do
    cases = {
      "no holdings row" => [ nil, -5, 0, true ],
      "a holdings row at price 0" => [ 0, -5, 0, true ],
      "a holdings row at price 110" => [ 110, -5, 0, false ],
      "net units bought" => [ nil, 10, 0, false ],
      "a buy netting the journal to zero" => [ nil, 5, 0, false ],
      "priced on the trade with no holdings row" => [ nil, -5, 110, false ],
      "priced on the trade, a holdings row at price 0" => [ 0, -5, 110, true ],
      # Not a journal: a Transfer-labelled trade carrying cash, and one moving no units.
      "a holdings row at price 0, the transfer carrying cash" => [ 0, -5, 0, false, -550 ],
      "a holdings row at price 0, the transfer moving no units" => [ 0, -5, 0, false, 0, 0 ]
    }

    cases.each do |name, (holding_price, other_qty, journal_price, unknown, journal_amount, journal_qty)|
      security = create_portfolio_security
      arriving = create_investment_account(balance: 0)
      held = create_investment_account(balance: 1_550)
      held.balances.create!(date: Date.new(2026, 2, 28), balance: 1_000, currency: "USD", start_non_cash_balance: 1_000)
      held.balances.create!(date: Date.new(2026, 3, 10), balance: 1_550, currency: "USD",
                            start_non_cash_balance: 1_000, net_market_flows: 550)
      create_portfolio_trade(account: held, security: security, qty: 5, price: 0, label: "Transfer", date: Date.new(2026, 3, 10))
      held.holdings.create!(security: security, date: Date.new(2026, 3, 10), qty: 5, price: 110, amount: 550, currency: "USD")

      create_portfolio_trade(account: arriving, security: security, qty: other_qty, price: 110, date: Date.new(2026, 3, 10))
      arriving.entries.create!(
        name: "Journal", date: Date.new(2026, 3, 10), amount: journal_amount || 0, currency: "USD",
        entryable: Trade.new(security: security, qty: journal_qty || -5, price: journal_price, currency: "USD", investment_activity_label: "Transfer")
      )
      unless holding_price.nil?
        arriving.holdings.create!(security: security, date: Date.new(2026, 3, 10), qty: 0, price: holding_price,
                                  amount: 0, currency: "USD")
      end
      arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 0, currency: "USD")

      statement = InvestmentStatement.new(@family, user: nil)
      left_out = statement.period_return_unpriced_count(period: opening_positions_period) == 1
      daily = Portfolio::DailyReturns.new(account_ids: [ arriving.id, held.id ], currency: "USD", period: opening_positions_period)
      short = daily.rows.find { |row| row.date == Date.new(2026, 3, 10) }.contribution_journal_unpriced

      assert_equal unknown, left_out, "period_return_trend, #{name}"
      assert_equal unknown, short, "daily returns, #{name}"
      arriving.destroy!
      held.destroy!
    end
  end

  # The traded units are priced in the holding's currency; with no rate from
  # it into the account's, the account is left out and counted, as one whose
  # balances have no rate is.
  test "period_return_trend leaves out an account whose first-row traded units have no rate" do
    _held, arriving = opening_positions_accounts
    security = create_portfolio_security
    create_portfolio_trade(account: arriving, security: security, qty: 1, price: 100, date: Date.new(2026, 3, 10))
    arriving.holdings.create!(security: security, date: Date.new(2026, 3, 10), qty: 501, price: 110,
                              amount: 55_110, currency: "EUR")
    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 55_110, currency: "USD",
                              start_cash_balance: 100, cash_outflows: 100, non_cash_inflows: 100,
                              net_market_flows: 55_010)

    trend = @statement.period_return_trend(period: opening_positions_period)

    assert_equal 10_200, trend.current.amount
    assert_equal 1, @statement.period_return_unconvertible_count(period: opening_positions_period)
  end

  # Only a first row's traded units are read, so a later trade priced in a
  # currency with no rate leaves the account in.
  test "period_return_trend keeps an account whose later traded units have no rate" do
    held, _arriving = opening_positions_accounts
    security = create_portfolio_security
    create_portfolio_trade(account: held, security: security, qty: 1, price: 100, date: Date.new(2026, 3, 28))
    held.holdings.create!(security: security, date: Date.new(2026, 3, 28), qty: 1, price: 100,
                          amount: 100, currency: "EUR")

    assert_equal 0, @statement.period_return_unconvertible_count(period: opening_positions_period)
  end

  test "period_return_trend keeps a first row's market move on positions it opened holding" do
    _held, arriving = opening_positions_accounts
    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 1_050, currency: "USD",
                              start_non_cash_balance: 1_000, net_market_flows: 50)

    trend = @statement.period_return_trend(period: opening_positions_period)

    assert_equal 10_250, trend.current.amount
  end

  # Only an account's first row is read for opening positions.
  test "period_return_trend counts a later row opening with nothing held" do
    _held, arriving = opening_positions_accounts
    arriving.balances.create!(date: Date.new(2026, 3, 5), balance: 0, currency: "USD")
    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 40, currency: "USD", net_market_flows: 40)

    trend = @statement.period_return_trend(period: opening_positions_period)

    assert_equal 10_240, trend.current.amount
  end

  # Opening positions are read from the account's own currency, as the daily
  # returns read them; a row left in an earlier currency keeps its market move.
  test "period_return_trend counts a first row in a currency other than the account's" do
    _held, arriving = opening_positions_accounts
    arriving.balances.create!(date: Date.new(2026, 3, 10), balance: 40, currency: "EUR", net_market_flows: 40)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.new(2026, 3, 1), rate: 2)

    trend = @statement.period_return_trend(period: opening_positions_period)

    assert_equal 10_280, trend.current.amount
  end

  test "period_return_trend returns Trend with correct absolute and percent return" do
    account = create_investment_account(balance: 10_500)
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current)

    # Pre-period row: start_non_cash_balance drives end_balance (virtual stored column)
    account.balances.create!(
      date: period.date_range.begin - 1.day,
      balance: 10_000,
      currency: @family.currency,
      start_non_cash_balance: 10_000,
      net_market_flows: 0
    )
    # In-period row: 500 of market gains
    account.balances.create!(
      date: period.date_range.begin,
      balance: 10_500,
      currency: @family.currency,
      start_non_cash_balance: 10_000,
      net_market_flows: 500
    )

    trend = @statement.period_return_trend(period: period)
    assert_not_nil trend
    assert_in_delta 500, trend.value.amount, 1
    assert_in_delta 5.0, trend.percent, 0.1
  end

  test "totals skips cache when there are no investment accounts" do
    Rails.cache.expects(:fetch).never

    totals = @statement.totals(period: Period.current_month)

    assert_equal Money.new(0, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals
    assert_equal Money.new(0, "USD"), totals.dividends
    assert_equal Money.new(0, "USD"), totals.interest
    assert_equal 0, totals.trades_count
  end

  # A buy in a currency with no rate is not a $1-per-unit buy (#3640).
  test "totals leave out a trade in a currency with no rate at all" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    usd_account = create_investment_account(balance: 500)
    krw_account = create_investment_account(balance: 500_000, currency: "KRW")

    create_trade(account: usd_account, qty: 2, amount: 120, date: period.start_date)
    create_trade(account: krw_account, qty: 1, amount: 500_000, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(120, "USD"), totals.buys
    assert_equal 2, totals.trades_count
  end

  test "totals aggregate directly from trade entries" do
    # Use the full current month: a month-to-date period collapses to a single
    # day on the 1st, which would drop the start_date + 1.day trade below.
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    shared_user = users(:new_email)
    investment_account = create_investment_account(balance: 500)
    hidden_account = create_investment_account(balance: 500)
    investment_account.share_with!(shared_user, permission: "read_only", include_in_finances: true)

    create_trade(account: investment_account, qty: 2, amount: 120, date: period.start_date)
    create_trade(account: investment_account, qty: -1, amount: -40, date: period.start_date + 1.day)
    create_trade(account: investment_account, qty: 1, amount: 999, date: period.start_date - 1.day)
    create_trade(account: hidden_account, qty: 1, amount: 9999, date: period.start_date)

    statement = InvestmentStatement.new(@family, user: shared_user)
    totals = nil
    queries = capture_sql_queries { totals = statement.totals(period: period) }

    assert_equal Money.new(120, "USD"), totals.buys
    assert_equal Money.new(40, "USD"), totals.sells
    assert_equal Money.new(0, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals
    assert_equal 2, totals.trades_count

    aggregate_queries = queries.grep(/SUM\(CASE WHEN trades\.qty > 0/)
    assert_equal 1, aggregate_queries.size
    assert_includes aggregate_queries.first, "FROM entries LEFT JOIN trades"
    assert_includes aggregate_queries.first, "entries.entryable_type = 'Trade'"
    assert_includes aggregate_queries.first, "entries.account_id IN"
    assert_includes aggregate_queries.first, "entries.excluded = false"
    assert_no_match(/FROM \(SELECT "trades"\.\*/, aggregate_queries.first)
    # account_ids is pre-scoped to the family's visible accounts, so the
    # aggregate trusts that input and no longer joins back to accounts.
    assert_no_match(/JOIN accounts/, aggregate_queries.first)
  end

  test "totals aggregate dividend and interest income from income trades" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)

    create_income_trade(account: account, label: "Dividend", amount: 50, date: period.start_date)
    create_income_trade(account: account, label: "Dividend", amount: 25, date: period.start_date + 1.day)
    create_income_trade(account: account, label: "Interest", amount: 10, date: period.start_date)
    # Outside the period, must not be counted
    create_income_trade(account: account, label: "Dividend", amount: 999, date: period.start_date - 1.day)

    totals = @statement.totals(period: period)

    assert_equal Money.new(75, "USD"), totals.dividends
    assert_equal Money.new(10, "USD"), totals.interest
    assert_equal Money.new(85, "USD"), totals.total_income
  end

  test "income trades are not counted as contributions or withdrawals" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)

    create_trade(account: account, qty: 2, amount: 120, date: period.start_date)
    create_income_trade(account: account, label: "Dividend", amount: 50, date: period.start_date)

    totals = @statement.totals(period: period)

    # qty: 0 keeps income out of both direction branches
    assert_equal Money.new(120, "USD"), totals.buys
    assert_equal Money.new(0, "USD"), totals.sells
    assert_equal Money.new(0, "USD"), totals.contributions
    assert_equal Money.new(50, "USD"), totals.dividends
  end

  test "a buy relabeled to Dividend is counted as income only, not also as a contribution" do
    # The activity-label quick editor permits changing the label on its own and
    # leaves qty untouched, so an income-labeled trade can carry qty > 0. It must
    # not land in both the direction bucket and the income bucket.
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)

    trade_entry = create_trade(account: account, qty: 2, amount: 120, date: period.start_date)
    trade_entry.trade.update!(investment_activity_label: "Dividend")

    totals = @statement.totals(period: period)

    assert_equal Money.new(0, "USD"), totals.contributions
    # Income is signed (Portfolio::FlowClassifier): the 120 left the account,
    # so the relabeled row nets against income rather than adding to it.
    assert_equal Money.new(-120, "USD"), totals.dividends
    assert_equal Money.new(-120, "USD"), totals.total_income
  end

  test "a sell relabeled to Interest is counted as income only, not also as a withdrawal" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)

    trade_entry = create_trade(account: account, qty: -1, amount: -40, date: period.start_date)
    trade_entry.trade.update!(investment_activity_label: "Interest")

    totals = @statement.totals(period: period)

    assert_equal Money.new(0, "USD"), totals.withdrawals
    assert_equal Money.new(40, "USD"), totals.interest
  end

  test "labeled non-income trades still count by direction" do
    # Only Dividend/Interest are excluded from the direction buckets; Buy, Sell
    # and Reinvestment keep their existing buy/sell treatment.
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)

    buy = create_trade(account: account, qty: 2, amount: 120, date: period.start_date)
    buy.trade.update!(investment_activity_label: "Buy")
    reinvest = create_trade(account: account, qty: 1, amount: 30, date: period.start_date)
    reinvest.trade.update!(investment_activity_label: "Reinvestment")

    totals = @statement.totals(period: period)

    assert_equal Money.new(150, "USD"), totals.buys
    # Neither is money added to the account.
    assert_equal Money.new(0, "USD"), totals.contributions
    # Reinvestment is deliberately not folded into dividend income.
    assert_equal Money.new(0, "USD"), totals.dividends
  end

  test "totals convert foreign-currency dividends into family currency" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500, currency: "EUR")

    ExchangeRate.create!(
      from_currency: "EUR",
      to_currency: "USD",
      date: period.start_date,
      rate: 1.1
    )

    create_income_trade(account: account, label: "Dividend", amount: 100, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(110, "USD"), totals.dividends
  end

  # Income follows the same rule as contributions (#3640): no rate at all
  # leaves the amount out rather than counting it at 1.
  test "a dividend in a currency with no rate is left out of investment income, not counted at 1" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    usd_account = create_investment_account(balance: 500)
    krw_account = create_investment_account(balance: 500_000, currency: "KRW")

    create_income_trade(account: usd_account, label: "Dividend", amount: 50, date: period.start_date)
    create_income_trade(account: usd_account, label: "Interest", amount: 5, date: period.start_date)
    create_income_trade(account: krw_account, label: "Dividend", amount: 100_000, date: period.start_date)
    create_income_transaction(account: krw_account, label: "Interest", amount: 20_000, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(50, "USD"), totals.dividends
    assert_equal Money.new(5, "USD"), totals.interest
  end

  test "a dividend with no rate on its day uses the nearest stored rate" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: period.start_date - 60.days, rate: 1.2)

    create_income_trade(account: account, label: "Dividend", amount: 100, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(120, "USD"), totals.dividends
  end

  test "total_dividends and total_interest expose all-time income" do
    account = create_investment_account(balance: 500)

    create_income_trade(account: account, label: "Dividend", amount: 40, date: 2.years.ago.to_date)
    create_income_trade(account: account, label: "Interest", amount: 5, date: Date.current)

    assert_equal 40, @statement.total_dividends
    assert_equal 5, @statement.total_interest
  end

  test "dividends and interest count the transaction shapes providers write" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)

    create_income_trade(account: account, label: "Dividend", amount: 50, date: period.start_date)
    create_income_transaction(account: account, label: "Dividend", amount: 12.5, date: period.start_date, extra_shape: :flat)
    create_income_transaction(account: account, label: "Interest", amount: 4, date: period.start_date, extra_shape: :none)
    # PlaidAccount::Investments::TransactionsProcessor writes a dividend as
    # a qty-0 trade with amount 0 * price, so its cash is not recoverable
    # here (its `price` is a per-share figure, not the payment). It is
    # income with amount 0 until the processor is fixed; the 62.5 below
    # deliberately excludes it.
    create_plaid_dividend_trade(account: account, date: period.start_date)
    # Pending income is not counted until it posts
    create_labelled_transaction(account: account, label: "Dividend", amount: -99, date: period.start_date, extra: { "plaid" => { "pending" => true } })
    # A labelled transaction outside the period is not counted
    create_income_transaction(account: account, label: "Dividend", amount: 999, date: period.start_date - 1.day, extra_shape: :flat)

    totals = @statement.totals(period: period)

    assert_equal Money.new(62.5, "USD"), totals.dividends
    assert_equal Money.new(4, "USD"), totals.interest
    assert_equal Money.new(66.5, "USD"), totals.total_income
    assert_equal Money.new(0, "USD"), totals.contributions
  end

  test "income nets by sign, so a charge or reversal labelled as income reduces it" do
    # Portfolio::FlowClassifier decides income by label, not sign, and says to
    # sum signed amounts: a margin-interest charge labelled "Interest" is money
    # out and must lower interest, not add to it.
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)

    create_income_trade(account: account, label: "Dividend", amount: 100, date: period.start_date)
    create_income_trade(account: account, label: "Interest", amount: 50, date: period.start_date)
    reversal = create_income_trade(account: account, label: "Dividend", amount: 30, date: period.start_date)
    reversal.update_columns(amount: 30)
    create_labelled_transaction(account: account, label: "Interest", amount: 10, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(70, "USD"), totals.dividends
    assert_equal Money.new(40, "USD"), totals.interest
    assert_equal Money.new(110, "USD"), totals.total_income
  end

  test "a split Dividend transaction still counts in dividends" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)
    dividend = create_labelled_transaction(account: account, label: "Dividend", amount: -100, date: period.start_date)

    before = InvestmentStatement.new(@family, user: nil).totals(period: period).dividends
    dividend.split!([ { name: "Part 1", amount: -60 }, { name: "Part 2", amount: -40 } ])
    after = InvestmentStatement.new(@family, user: nil).totals(period: period).dividends

    assert_equal Money.new(100, "USD"), before
    assert_equal before, after
  end

  test "a split Interest transaction still counts in interest" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)
    interest = create_labelled_transaction(account: account, label: "Interest", amount: -30, date: period.start_date)

    before = InvestmentStatement.new(@family, user: nil).totals(period: period).interest
    interest.split!([ { name: "Part 1", amount: -20 }, { name: "Part 2", amount: -10 } ])
    after = InvestmentStatement.new(@family, user: nil).totals(period: period).interest

    assert_equal Money.new(30, "USD"), before
    assert_equal before, after
  end

  test "a split unlabelled transaction stays out of investment income" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)
    create_income_trade(account: account, label: "Dividend", amount: 10, date: period.start_date)
    plain = create_labelled_transaction(account: account, label: nil, amount: -100, date: period.start_date)

    before = InvestmentStatement.new(@family, user: nil).totals(period: period).total_income
    plain.split!([ { name: "Part 1", amount: -60 }, { name: "Part 2", amount: -40 } ])
    after = InvestmentStatement.new(@family, user: nil).totals(period: period).total_income

    assert_equal Money.new(10, "USD"), before
    assert_equal before, after
  end

  test "a split part relabelled away from Dividend leaves dividends" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)
    dividend = create_labelled_transaction(account: account, label: "Dividend", amount: -100, date: period.start_date)

    _kept, withheld = dividend.split!([ { name: "Net dividend", amount: -60 }, { name: "Withholding", amount: -40 } ])
    withheld.transaction.update!(investment_activity_label: "Fee")

    assert_equal Money.new(60, "USD"), InvestmentStatement.new(@family, user: nil).totals(period: period).dividends
  end

  test "trades_count counts trades, not the income transactions read beside them" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)

    create_trade(account: account, qty: 2, amount: 120, date: period.start_date)
    create_income_transaction(account: account, label: "Dividend", amount: 10, date: period.start_date)
    create_income_transaction(account: account, label: "Interest", amount: 3, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(13, "USD"), totals.total_income
    assert_equal 1, totals.trades_count
  end

  test "contributions and withdrawals count external flows, and buys and sells count trades" do
    # None of the non-trade entries below is income, so reading transactions
    # for flows must not move the income buckets, and the trades must not
    # move the flow buckets: counting the 800 deposit and the 1 000 buy it
    # funded would count that money twice.
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500)
    checking = @family.accounts.create!(name: "Checking", balance: 5000, currency: "USD", accountable: Depository.new)

    create_portfolio_trade(account: account, qty: 10, price: 100, fee: 0, date: period.start_date)
    create_portfolio_trade(account: account, qty: -2, price: 100, fee: 0, date: period.start_date)
    create_labelled_transaction(account: account, label: "Contribution", amount: -300, date: period.start_date)
    create_labelled_transaction(account: account, label: "Withdrawal", amount: 50, date: period.start_date)
    create_labelled_transaction(account: account, label: nil, kind: "investment_contribution", amount: -200, date: period.start_date)
    create_linked_transfer(family: @family, from: checking, to: account, amount: 800, date: period.start_date)
    # Pending and excluded flows wait, as pending income does
    create_labelled_transaction(account: account, label: "Contribution", amount: -70, date: period.start_date, extra: { "plaid" => { "pending" => true } })
    create_labelled_transaction(account: account, label: "Contribution", amount: -90, date: period.start_date, excluded: true)
    # Outside the period
    create_labelled_transaction(account: account, label: "Contribution", amount: -999, date: period.start_date - 1.day)

    totals = @statement.totals(period: period)

    assert_equal Money.new(1300, "USD"), totals.contributions
    assert_equal Money.new(50, "USD"), totals.withdrawals
    assert_equal Money.new(1000, "USD"), totals.buys, "only the buy is a buy"
    assert_equal Money.new(200, "USD"), totals.sells, "only the sale is a sell"
    assert_equal Money.new(0, "USD"), totals.total_income
    assert_equal 2, totals.trades_count
  end

  test "contributions convert foreign-currency flows into family currency" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: period.start_date, rate: 1.1)

    create_labelled_transaction(account: account, label: "Contribution", amount: -100, date: period.start_date)

    assert_equal Money.new(110, "USD"), @statement.totals(period: period).contributions
  end

  # A deposit follows the same rule as a trade (#3640): no rate at all leaves
  # it out rather than counting it at 1.
  test "a contribution in a currency with no rate at all is left out, not counted at 1" do
    ExchangeRate.stubs(:provider).returns(nil)
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    usd_account = create_investment_account(balance: 500)
    krw_account = create_investment_account(balance: 500_000, currency: "KRW")

    create_labelled_transaction(account: usd_account, label: "Contribution", amount: -100, date: period.start_date)
    create_labelled_transaction(account: krw_account, label: "Contribution", amount: -500_000, date: period.start_date)
    create_labelled_transaction(account: krw_account, label: "Withdrawal", amount: 200_000, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(100, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals
  end

  test "a contribution with no rate on its day uses the nearest stored rate" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 500, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: period.start_date - 60.days, rate: 1.2)

    create_labelled_transaction(account: account, label: "Contribution", amount: -100, date: period.start_date)
    create_labelled_transaction(account: account, label: "Withdrawal", amount: 50, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(120, "USD"), totals.contributions
    assert_equal Money.new(60, "USD"), totals.withdrawals
  end

  test "a deposit and the buy it funds count once, as a contribution" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 1000)

    # The deposit is the money added; the buy only turns part of it into shares.
    create_labelled_transaction(account: account, label: "Contribution", amount: -1000, date: period.start_date)
    create_portfolio_trade(account: account, qty: 8, price: 100, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(1000, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals
    assert_equal Money.new(800, "USD"), totals.buys
  end

  test "a buy paid for with cash already in the account is not a contribution" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 1000, cash_balance: 1000)

    create_portfolio_trade(account: account, qty: 5, price: 100, date: period.start_date)
    # A rebalance: selling one position to buy another moves no money in or out.
    create_portfolio_trade(account: account, qty: -2, price: 100, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(0, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals
    assert_equal Money.new(500, "USD"), totals.buys
    assert_equal Money.new(200, "USD"), totals.sells
    assert_equal 2, totals.trades_count
  end

  test "a withdrawal counts, whether labelled or a transfer to an account outside the card" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 1000)
    checking = @family.accounts.create!(name: "Checking", balance: 5000, currency: "USD", accountable: Depository.new)

    create_labelled_transaction(account: account, label: "Withdrawal", amount: 150, date: period.start_date)
    create_linked_transfer(family: @family, from: account, to: checking, amount: 250, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(400, "USD"), totals.withdrawals
    assert_equal Money.new(0, "USD"), totals.contributions
  end

  test "a transfer between two investment accounts on the card is neither a contribution nor a withdrawal" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    from = create_investment_account(balance: 1000)
    to = create_investment_account(balance: 1000)

    create_linked_transfer(family: @family, from: from, to: to, amount: 600, date: period.start_date)
    # The same move booked by the broker on both sides, with each leg labelled
    # as if the money came from outside, then linked and confirmed: the link
    # wins.
    out_leg = create_labelled_transaction(account: from, label: "Withdrawal", amount: 40, date: period.start_date)
    in_leg = create_labelled_transaction(account: to, label: "Contribution", amount: -40, date: period.start_date)
    Transfer.create!(outflow_transaction: out_leg.entryable, inflow_transaction: in_leg.entryable).confirm!

    totals = @statement.totals(period: period)

    assert_equal Money.new(0, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals
  end

  # Auto-matching creates pending transfers, and Transfer#confirm! promises an
  # unconfirmed suggestion never moves reports. Until it is confirmed, each
  # leg is what its label says.
  test "an unconfirmed transfer suggestion does not change contributions or withdrawals" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    from = create_investment_account(balance: 1000)
    to = create_investment_account(balance: 1000)

    out_leg = create_labelled_transaction(account: from, label: "Withdrawal", amount: 40, date: period.start_date)
    in_leg = create_labelled_transaction(account: to, label: "Contribution", amount: -40, date: period.start_date)
    transfer = Transfer.create!(outflow_transaction: out_leg.entryable, inflow_transaction: in_leg.entryable)
    assert transfer.pending?

    totals = @statement.totals(period: period)

    assert_equal Money.new(40, "USD"), totals.contributions
    assert_equal Money.new(40, "USD"), totals.withdrawals
  end

  # The totals depend on transfers, and linking or unlinking two existing
  # transactions does not always write to their entries.
  test "creating, confirming and removing a transfer each refresh the cached totals" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    from = create_investment_account(balance: 1000)
    to = create_investment_account(balance: 1000)
    out_leg = create_labelled_transaction(account: from, label: "Withdrawal", amount: 40, date: period.start_date)
    in_leg = create_labelled_transaction(account: to, label: "Contribution", amount: -40, date: period.start_date)
    contributions = -> { InvestmentStatement.new(@family.reload, user: nil).totals(period: period).contributions }

    assert_equal Money.new(40, "USD"), contributions.call

    transfer = Transfer.create!(outflow_transaction: out_leg.entryable, inflow_transaction: in_leg.entryable, status: "confirmed")
    assert_equal Money.new(0, "USD"), contributions.call, "after a confirmed link"

    transfer.destroy!
    assert_equal Money.new(40, "USD"), contributions.call, "after the link is removed"

    suggestion = Transfer.create!(outflow_transaction: out_leg.entryable, inflow_transaction: in_leg.entryable)
    assert_equal Money.new(40, "USD"), contributions.call, "a suggestion changes nothing"

    suggestion.confirm!
    assert_equal Money.new(0, "USD"), contributions.call, "after the suggestion is confirmed"
  end

  # PlaidAccount maps Plaid's investment type "cash", the type of its
  # dividend and interest rows, to the "Other" label.
  test "an Other cash row is neither a contribution nor a withdrawal" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 1000)

    create_labelled_transaction(account: account, label: "Other", amount: -25, date: period.start_date)
    create_labelled_transaction(account: account, label: "Other", amount: 10, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(0, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals
  end

  # SimpleFIN writes every investment-account activity, buys and sales
  # included, as an unlabelled standard Transaction.
  test "an unlabelled cash row is neither a contribution nor a withdrawal" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 1000)

    create_labelled_transaction(account: account, label: nil, amount: 500, date: period.start_date)
    create_labelled_transaction(account: account, label: nil, amount: -300, date: period.start_date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(0, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals
  end

  # A link written without Transfer::Creator or #confirm! (an import, an
  # older row) can leave both legs standard and unlabelled. Between two
  # accounts on the card such a pair counts on neither side; from a bank
  # account outside it, the investment leg is still a contribution.
  test "a confirmed transfer with unlabelled standard legs counts only when its other leg is off the card" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    from = create_investment_account(balance: 1000)
    to = create_investment_account(balance: 1000)
    checking = @family.accounts.create!(name: "Checking", balance: 5000, currency: "USD", accountable: Depository.new)

    link = lambda do |out_account, in_account, label, amount|
      out_leg = create_labelled_transaction(account: out_account, label: label, amount: amount, date: period.start_date)
      in_leg = create_labelled_transaction(account: in_account, label: label, amount: -amount, date: period.start_date)
      Transfer.create!(outflow_transaction: out_leg.entryable, inflow_transaction: in_leg.entryable, status: "confirmed")
      assert_equal "standard", in_leg.entryable.reload.kind, "precondition: the link did not change the leg's kind"
    end

    link.call(from, to, nil, 40)
    link.call(from, to, "Other", 41)

    totals = @statement.totals(period: period)

    assert_equal Money.new(0, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals

    link.call(checking, to, nil, 300)

    totals = InvestmentStatement.new(@family).totals(period: period)

    assert_equal Money.new(300, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals
  end

  # A security moved in from another account is internal to a scope holding
  # both legs. Two opposite legs in two other accounts still make one
  # counterpart: the lookup is grouped, so the moved-in leg is read once and
  # neither the buys nor the trade count grow.
  #
  # Withdrawals is not asserted: it reads 0 here although ten shares left the
  # scope net. The classifier asks whether an opposite leg exists, not how
  # many legs pair up, so the second source leg is internal too. That is a
  # known limit of the classifier, not the intended answer.
  test "a security transfer with two opposite legs in scope is read once" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    target = create_investment_account(balance: 1000)
    source_a = create_investment_account(balance: 1000)
    source_b = create_investment_account(balance: 1000)
    security = create_portfolio_security
    date = period.start_date

    create_portfolio_trade(account: target, security: security, qty: 10, price: 50, label: "Transfer", date: date)
    create_portfolio_trade(account: source_a, security: security, qty: -10, price: 50, label: "Transfer", date: date)
    create_portfolio_trade(account: source_b, security: security, qty: -10, price: 50, label: "Transfer", date: date)

    totals = @statement.totals(period: period)

    assert_equal Money.new(0, "USD"), totals.contributions
    assert_equal Money.new(500, "USD"), totals.buys
    assert_equal Money.new(1000, "USD"), totals.sells
    assert_equal 3, totals.trades_count
  end

  # With its Cash account linked, Trade Republic books each trade's cash on
  # that account and links it to the Portfolio account as a confirmed
  # transfer. The Cash account is part of the broker, so these are trade
  # settlements, not money added or taken out.
  test "Trade Republic buys and sales settled on its Cash account are neither contributions nor withdrawals" do
    portfolio, cash = create_split_trade_republic_connection
    sync_trade_republic(portfolio, [
      trade_republic_order(id: "evt_buy", quantity: "2.0", signed_amount: -1024.92, date: "2026-07-15"),
      trade_republic_order(id: "evt_sell", quantity: "-1.0", signed_amount: 529.0, date: "2026-07-20")
    ])
    sync_trade_republic(cash, [])
    assert_equal 2, Transfer.confirmed.count, "precondition: both settlements are linked to the portfolio"

    totals = InvestmentStatement.new(@family.reload).totals(period: july_2026)

    assert_equal Money.new(0, "EUR"), totals.contributions
    assert_equal Money.new(0, "EUR"), totals.withdrawals
    assert_equal 2, totals.trades_count
    assert_equal Money.new(1024.92, "EUR"), totals.buys
  end

  # The money enters the broker once, when it reaches the Cash account from
  # the user's bank. The buy it then funds moves it within the broker. Income
  # Trade Republic books on the Cash account is the portfolio's income, and
  # spending from it is not read as a withdrawal, as on any other cash row.
  test "a bank deposit into Trade Republic Cash counts once, not again when it buys shares" do
    portfolio, cash = create_split_trade_republic_connection
    bank = @family.accounts.create!(name: "Bank", balance: 5000, currency: "EUR", accountable: Depository.new)
    bank_leg = create_labelled_transaction(account: bank, label: nil, amount: 2000, date: Date.new(2026, 7, 10))

    sync_trade_republic(portfolio, [ trade_republic_order(id: "evt_buy", quantity: "2.0", signed_amount: -800, date: "2026-07-15") ])
    sync_trade_republic(cash, [
      { id: "evt_deposit", timestamp: "2026-07-10T10:00:00Z", category: "PAYMENT_RECEIVED", detail: { amount: "2000.00", currency: "EUR" } },
      { id: "evt_dividend", timestamp: "2026-07-18T10:00:00Z", category: "DIVIDEND", detail: { amount: "12.50", currency: "EUR" } },
      { id: "evt_card", timestamp: "2026-07-19T10:00:00Z", category: "POC_CREATED", eventType: "CARD_TRANSACTION", title: "Bakery", detail: { amount: "4.20", currency: "EUR" } }
    ])
    cash_account = cash.current_account
    deposit = cash_account.entries.find_by!(external_id: "trade_republic_event_evt_deposit")
    # As auto-matching suggests it and the user then confirms it.
    Transfer.create!(inflow_transaction: deposit.entryable, outflow_transaction: bank_leg.entryable).confirm!

    totals = InvestmentStatement.new(@family.reload).totals(period: july_2026)

    assert_equal Money.new(2000, "EUR"), totals.contributions
    assert_equal Money.new(0, "EUR"), totals.withdrawals
    assert_equal Money.new(800, "EUR"), totals.buys
    assert_equal Money.new(12.5, "EUR"), totals.dividends
  end

  # Narrowed to one account, the Cash account goes with the Portfolio account,
  # which owns its deposits and income. The Crypto account alone receives its
  # buys from the Cash account, so each is a contribution.
  test "narrowed by account, a Trade Republic Cash account is read with the Portfolio account, not the Crypto one" do
    portfolio, cash, crypto = create_split_trade_republic_connection(%w[portfolio cash crypto])
    bank = @family.accounts.create!(name: "Bank", balance: 5000, currency: "EUR", accountable: Depository.new)
    bank_leg = create_labelled_transaction(account: bank, label: nil, amount: 2000, date: Date.new(2026, 7, 10))
    sync_trade_republic(portfolio, [
      trade_republic_order(id: "evt_buy", quantity: "2.0", signed_amount: -800, date: "2026-07-15"),
      trade_republic_order(id: "evt_crypto", quantity: "0.01", signed_amount: -300, date: "2026-07-16", isin: "XF000BTC0017")
    ])
    sync_trade_republic(crypto, [])
    sync_trade_republic(cash, [
      { id: "evt_deposit", timestamp: "2026-07-10T10:00:00Z", category: "PAYMENT_RECEIVED", detail: { amount: "2000.00", currency: "EUR" } },
      { id: "evt_dividend", timestamp: "2026-07-18T10:00:00Z", category: "DIVIDEND", detail: { amount: "12.50", currency: "EUR" } }
    ])
    assert_equal 2, Transfer.confirmed.count, "precondition: both settlements are linked"
    deposit = cash.current_account.entries.find_by!(external_id: "trade_republic_event_evt_deposit")
    Transfer.create!(inflow_transaction: deposit.entryable, outflow_transaction: bank_leg.entryable).confirm!

    # [account picked, contributions, dividends]
    [ [ nil, 2000, 12.5 ], [ portfolio, 2000, 12.5 ], [ crypto, 300, 0 ] ].each do |picked, contributions, dividends|
      account_ids = picked && [ picked.current_account.id ]
      totals = InvestmentStatement.new(@family.reload, account_ids: account_ids).totals(period: july_2026)

      assert_equal Money.new(contributions, "EUR"), totals.contributions, "contributions, #{picked&.kind || "all"}"
      assert_equal Money.new(dividends, "EUR"), totals.dividends, "dividends, #{picked&.kind || "all"}"
    end
  end

  # Only a broker that settles trades on a cash account of its own is read
  # with it. A bank connection holding both a checking and a brokerage
  # account keeps them apart, so a deposit from that checking account is
  # still a contribution.
  test "a checking account on the same connection as a brokerage account stays off the card" do
    item = PlaidItem.create!(family: @family, plaid_id: "item_#{SecureRandom.hex(4)}", access_token: "token", name: "Bank")
    brokerage = create_investment_account(balance: 1000)
    checking = @family.accounts.create!(name: "Checking", balance: 5000, currency: "USD", accountable: Depository.new)
    { brokerage => "investment", checking => "depository" }.each do |account, type|
      plaid_account = item.plaid_accounts.create!(name: account.name, plaid_id: SecureRandom.hex(4), plaid_type: type, currency: "USD", current_balance: account.balance)
      AccountProvider.create!(account: account, provider: plaid_account)
    end
    create_linked_transfer(family: @family, from: checking, to: brokerage, amount: 500, date: Date.current)

    totals = @statement.totals(period: Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month))

    assert_equal Money.new(500, "USD"), totals.contributions
  end

  # Transfer checks the signs of its legs only when it is saved, so a leg
  # whose amount later changes sign (a provider re-sync writes it again) can
  # become another transfer's leg on the other side. The leg is still one
  # withdrawal.
  test "a transaction that became another transfer's leg after a sign change counts once" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 1000)
    checking = @family.accounts.create!(name: "Checking", balance: 5000, currency: "USD", accountable: Depository.new)
    savings = @family.accounts.create!(name: "Savings", balance: 5000, currency: "USD", accountable: Depository.new)

    leg = create_linked_transfer(family: @family, from: checking, to: account, amount: 100, date: period.start_date).inflow_transaction.entry
    leg.update!(amount: 100)
    savings_leg = create_labelled_transaction(account: savings, label: nil, amount: -100, kind: "funds_movement", date: period.start_date)
    Transfer.create!(outflow_transaction: leg.entryable, inflow_transaction: savings_leg.entryable, status: "confirmed")

    totals = @statement.totals(period: period)

    assert_equal Money.new(100, "USD"), totals.withdrawals
    assert_equal Money.new(0, "USD"), totals.contributions
  end

  # A leg whose sign flips with no second transfer to take its place keeps
  # its link: the sign only chooses between transfers, it never drops one.
  test "a transfer between two investment accounts stays internal when a leg changes sign" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    from = create_investment_account(balance: 1000)
    to = create_investment_account(balance: 1000)
    transfer = create_linked_transfer(family: @family, from: from, to: to, amount: 200, date: period.start_date)

    transfer.inflow_transaction.entry.update!(amount: 200)
    totals = @statement.totals(period: period)
    assert_equal Money.new(0, "USD"), totals.contributions
    assert_equal Money.new(0, "USD"), totals.withdrawals, "one leg flipped"

    # A provider whose sign convention inverts both legs.
    transfer.outflow_transaction.entry.update!(amount: -200)
    totals = @statement.totals(period: period)
    assert_equal Money.new(0, "USD"), totals.contributions, "both legs flipped"
    assert_equal Money.new(0, "USD"), totals.withdrawals, "both legs flipped"
  end

  # A re-sync that inverts a settlement's sign writes the Cash leg and its
  # Portfolio counterpart (always the Cash leg's negation) together, and
  # #link_settlement_counterpart! leaves an existing link as it is.
  test "a Trade Republic settlement whose amounts were negated together is still internal" do
    portfolio, cash = create_split_trade_republic_connection
    sync_trade_republic(portfolio, [ trade_republic_order(id: "evt_buy", quantity: "2.0", signed_amount: -500, date: "2026-07-15") ])
    sync_trade_republic(cash, [])
    transfer = Transfer.confirmed.sole
    [ transfer.inflow_transaction.entry, transfer.outflow_transaction.entry ].each { |entry| entry.update!(amount: -entry.amount) }

    totals = InvestmentStatement.new(@family.reload).totals(period: july_2026)

    assert_equal Money.new(0, "EUR"), totals.contributions
    assert_equal Money.new(0, "EUR"), totals.withdrawals
  end

  # Trade Republic Cash has an IBAN and a card, and many users run it as
  # their current account. A card bill or a loan instalment paid from it is
  # spending, as the card purchases on it are; a transfer to the user's bank
  # still takes money out of the broker.
  test "credit card and loan payments from Trade Republic Cash are not withdrawals" do
    portfolio, cash = create_split_trade_republic_connection
    sync_trade_republic(portfolio, [])
    sync_trade_republic(cash, [])
    cash_account = cash.current_account
    card = @family.accounts.create!(name: "Card", balance: 1000, currency: "EUR", accountable: CreditCard.new)
    loan = @family.accounts.create!(name: "Loan", balance: 10000, currency: "EUR", accountable: Loan.new)
    bank = @family.accounts.create!(name: "Bank", balance: 1000, currency: "EUR", accountable: Depository.new)
    date = Date.new(2026, 7, 20)
    create_linked_transfer(family: @family, from: cash_account, to: card, amount: 800, date: date)
    create_linked_transfer(family: @family, from: cash_account, to: loan, amount: 400, date: date)
    create_linked_transfer(family: @family, from: cash_account, to: bank, amount: 300, date: date)
    assert_equal %w[cc_payment funds_movement loan_payment],
      cash_account.entries.where(entryable_type: "Transaction").map { |entry| entry.entryable.kind }.sort, "precondition: the kinds Transfer::Creator gives"

    totals = InvestmentStatement.new(@family.reload).totals(period: july_2026)

    assert_equal Money.new(300, "EUR"), totals.withdrawals
    assert_equal Money.new(0, "EUR"), totals.contributions

    # A label the user sets still decides.
    cash_account.entries.joins("JOIN transactions ON transactions.id = entries.entryable_id")
      .find_by!(transactions: { kind: "cc_payment" }).entryable.update!(investment_activity_label: "Withdrawal")
    assert_equal Money.new(1100, "EUR"), InvestmentStatement.new(@family.reload).totals(period: july_2026).withdrawals
  end

  # Only the settlement account is read as a current account. A credit card
  # paid from a brokerage account still takes money out of it.
  test "a credit card payment from an investment account is a withdrawal" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 1000)
    card = @family.accounts.create!(name: "Card", balance: 1000, currency: "USD", accountable: CreditCard.new)
    create_linked_transfer(family: @family, from: account, to: card, amount: 250, date: period.start_date)

    assert_equal Money.new(250, "USD"), @statement.totals(period: period).withdrawals
  end

  # Totals used to turn JIT off with SET LOCAL inside a savepoint. RELEASE
  # does not undo SET LOCAL, so a caller already in a transaction ran the
  # rest of it with JIT off.
  test "totals leave the jit setting of the caller's transaction as it was" do
    period = Period.custom(start_date: Date.current.beginning_of_month, end_date: Date.current.end_of_month)
    account = create_investment_account(balance: 1000)
    create_labelled_transaction(account: account, label: "Contribution", amount: -100, date: period.start_date)
    connection = ActiveRecord::Base.connection

    ActiveRecord::Base.transaction do
      before = connection.select_value("SHOW jit")
      assert_equal Money.new(100, "USD"), @statement.totals(period: period).contributions
      assert_equal before, connection.select_value("SHOW jit")
    end
  end

  # The classifier's security-transfer check used to be a correlated EXISTS
  # the planner priced per row against every other row, so its estimate grew
  # with the square of the entries: these 4,500 trades put it near 300,000,
  # past jit_above_cost, and JIT compilation then took longer than the
  # query. The grouped join keeps it in the low thousands.
  test "the totals query is planned below jit_above_cost" do
    accounts = Array.new(3) { create_investment_account(balance: 1000) }
    security = create_portfolio_security
    now = Time.current
    trades = Array.new(4500) do |n|
      { id: SecureRandom.uuid, security_id: security.id, qty: n.even? ? 2 : -1, price: 10, currency: "USD",
        investment_activity_label: n % 3 == 0 ? "Transfer" : "Buy", created_at: now, updated_at: now }
    end
    Trade.insert_all!(trades)
    Entry.insert_all!(trades.each_with_index.map do |trade, n|
      { account_id: accounts[n % 3].id, entryable_type: "Trade", entryable_id: trade[:id], amount: trade[:qty] * 10,
        currency: "USD", date: Date.current - (n / 3) % 360, name: "Trade", created_at: now, updated_at: now }
    end)
    connection = ActiveRecord::Base.connection
    connection.execute("ANALYZE entries, trades, transactions, transfers")

    sql = InvestmentStatement::Totals.new(@family, account_ids: accounts.map(&:id), date_range: 1.year.ago.to_date..Date.current).send(:query_sql)
    cost = JSON.parse(connection.select_value("EXPLAIN (FORMAT JSON) #{sql}")).first.dig("Plan", "Total Cost")

    assert_operator cost, :<, connection.select_value("SHOW jit_above_cost").to_f
  end

  test "current_holdings memoizes so repeated dashboard-style calls issue a single query" do
    account = create_investment_account(balance: 2100, currency: "USD")
    security = Security.create!(ticker: "AAPL", name: "Apple")

    Holding.create!(
      account: account, security: security, date: Date.current,
      qty: 10, price: 210, amount: 2100, currency: "USD"
    )

    queries = capture_sql_queries do
      @statement.current_holdings
      @statement.top_holdings(limit: 5)
      @statement.allocation
      @statement.day_change
    end

    holdings_queries = queries.grep(/MAX\(provider_holdings\.updated_at::date\)/)
    assert_equal 1, holdings_queries.size,
      "current_holdings should only run its holdings query once per instance, not once per caller"
  end

  test "current_holdings memoizes the empty (no investment accounts) case too" do
    queries = capture_sql_queries do
      @statement.current_holdings
      @statement.current_holdings
    end

    account_queries = queries.grep(/FROM "accounts"/)
    assert_equal 1, account_queries.size,
      "the investment_accounts lookup backing current_holdings should only run once, even for the empty case"
  end

  # A family whose month starts on the 15th: on 20 March its month runs from
  # 15 March, not 1 March. The two portfolio entry points must default to that
  # month, as the period picker does.
  test "performance and return_scopes default to the family's custom month" do
    @family.update!(month_start_day: 15)
    account = create_investment_account(balance: 1000)

    travel_to Date.new(2026, 3, 20) do
      expected = Period.current_month_for(@family)
      assert_equal Date.new(2026, 3, 15), expected.start_date, "the fixture must use a custom month, or this proves nothing"

      assert_equal expected.start_date, @statement.performance.period.start_date
      assert_equal expected.start_date, @statement.return_scopes.fetch(account.id).period.start_date
    end
  end

  # Documented as keyed by account id; callers look scopes up by id.
  test "return_scopes is keyed by account id" do
    account = create_investment_account(balance: 1000)

    scopes = @statement.return_scopes(period: Period.last_30_days)

    assert_equal [ account.id ], scopes.keys
    assert_instance_of Portfolio::ReturnScope, scopes.fetch(account.id)
  end

  # The per-account scopes must be resolved over the same days as the
  # aggregate, which stops reading a disabled account at its cut-off. Without
  # the cut-off the scope would count the rows after it too.
  test "return_scopes counts a disabled account's balance days only up to its cut-off" do
    account = create_investment_account(balance: 1000)
    (1..6).each { |days_ago| create_balance(account, date: days_ago.days.ago.to_date, amount: 1000) }
    account.update!(status: "disabled", disabled_at: 3.days.ago)
    period = Period.last_30_days
    cutoff = 4.days.ago.to_date

    uncut = Portfolio::ReturnScope.new(account: account, period: period).balance_days
    scope = @statement.return_scopes(period: period).fetch(account.id)

    assert_equal 6, uncut, "the fixture must hold rows on both sides of the cut-off"
    assert_equal account.balances.where(date: period.start_date..cutoff).count, scope.balance_days
    assert_operator scope.balance_days, :<, uncut
  end

  # The aggregate return reads the same cut-off: a disabled account's value
  # after its cut-off date is not part of the series the return chains, and
  # its value up to that date still is.
  test "performance reads a disabled account up to its cut-off and no further" do
    account = create_investment_account(balance: 1000)
    (1..6).each { |days_ago| create_balance(account, date: days_ago.days.ago.to_date, amount: 1000) }
    account.update!(status: "disabled", disabled_at: 3.days.ago)
    period = Period.custom(start_date: 6.days.ago.to_date, end_date: 1.day.ago.to_date)
    cutoff = 4.days.ago.to_date
    value = ->(performance, after:) { performance.daily_returns.rows.select { |row| (row.date > cutoff) == after }.sum(&:value_close) }

    uncut = Portfolio::Performance.new(family: @family, account_ids: [ account.id ], period: period)
    performance = @statement.performance(period: period)

    assert_operator value.call(uncut, after: true), :>, 0, "the fixture must hold value after the cut-off"
    assert_equal 0, value.call(performance, after: true)
    assert_equal value.call(uncut, after: false), value.call(performance, after: false)
    assert_operator value.call(performance, after: false), :>, 0
  end

  # A disabled account keeps the sales it made before its cut-off, and only
  # those, as #return_scopes keeps its balance days.
  test "realized_gains counts a disabled account's sales only up to its cut-off" do
    account = create_investment_account(balance: 1000)
    security = create_portfolio_security
    [ 10, 2 ].each do |days_ago|
      date = days_ago.days.ago.to_date
      account.holdings.create!(security: security, date: date, qty: 5, price: 150, amount: 750, currency: "USD", cost_basis: 100)
      create_portfolio_trade(account: account, security: security, qty: -2, price: 150, date: date, label: "Sell")
    end
    account.update!(status: "disabled", disabled_at: 5.days.ago)
    period = Period.last_30_days

    uncut = Portfolio::RealizedGains.new(accounts: [ account ], period: period, currency: @family.currency)
    realized = @statement.realized_gains(period: period)

    assert_equal 2, uncut.trade_count, "the fixture must hold sales on both sides of the cut-off"
    assert_equal 1, realized.trade_count
    assert_equal 100, realized.net
  end

  test "realized_gains defaults to the family's custom month" do
    @family.update!(month_start_day: 15)

    travel_to Date.new(2026, 3, 20) do
      assert_equal Date.new(2026, 3, 15), @statement.realized_gains.period.start_date
    end
  end

  test "value_series sums the per-account balance series on every date of the period" do
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: 5.days.ago.to_date)

    usd = create_investment_account(balance: 1000, currency: "USD")
    eur = create_investment_account(balance: 500, currency: "EUR")
    closed = create_investment_account(balance: 300, currency: "USD")

    create_balance(usd, date: 12.days.ago.to_date, amount: 1000)
    create_balance(usd, date: 7.days.ago.to_date, amount: 1200)
    create_balance(eur, date: 12.days.ago.to_date, amount: 500, currency: "EUR")
    create_balance(closed, date: 12.days.ago.to_date, amount: 300)

    closed.update!(status: "disabled", disabled_at: 7.days.ago)

    (12.days.ago.to_date..Date.current).each do |date|
      ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: date, rate: 1.2)
    end

    scope = @statement.historical_scope
    assert_equal 3, scope.account_ids.size

    # Expected windows are derived here, independently of HistoricalScope, so
    # this asserts the cut-off as well as the summation.
    expected_windows = { closed.id => closed.disabled_at.to_date - 1.day }

    expected = Hash.new(0)
    [ usd.id, eur.id, closed.id ].each do |account_id|
      series = Balance::ChartSeriesBuilder.new(
        account_ids: [ account_id ],
        account_active_until_dates: expected_windows.slice(account_id),
        currency: "USD",
        period: period,
        favorable_direction: "up"
      ).balance_series

      series.values.each { |v| expected[v.date] += v.value.amount }
    end

    actual = @statement.value_series(period: period)

    assert_equal expected.keys.sort, actual.values.map(&:date).sort
    actual.values.each do |value|
      assert_in_delta expected[value.date], value.value.amount, 0.001,
        "portfolio value on #{value.date} should equal the sum of the per-account series"
    end

    # The comparison above shares Balance::ChartSeriesBuilder with the code
    # under test, so pin the totals by hand as well: 1000 USD + 500 EUR at 1.2
    # + 300 USD until the disabled account's cut-off, then 1200 USD + 600.
    by_date = actual.values.index_by(&:date)
    { 10 => 1900, 9 => 1900, 8 => 1900, 7 => 1800, 6 => 1800, 5 => 1800 }.each do |days_ago, total|
      assert_in_delta total, by_date.fetch(days_ago.days.ago.to_date).value.amount, 0.001,
        "portfolio value #{days_ago} days ago"
    end
  end

  test "a disabled account stops contributing to value_series after its cut-off date" do
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: Date.current)

    open_account = create_investment_account(balance: 1000, currency: "USD")
    closed = create_investment_account(balance: 300, currency: "USD")

    create_balance(open_account, date: 12.days.ago.to_date, amount: 1000)
    create_balance(closed, date: 12.days.ago.to_date, amount: 300)

    closed.update!(status: "disabled", disabled_at: 7.days.ago)
    cutoff = 8.days.ago.to_date

    by_date = @statement.value_series(period: period).values.index_by(&:date)

    assert_in_delta 1300, by_date[cutoff].value.amount, 0.001,
      "on the cut-off date the disabled account still counts"
    assert_in_delta 1000, by_date[cutoff + 1.day].value.amount, 0.001,
      "after the cut-off date the disabled account no longer counts"
    assert_in_delta 1000, by_date[Date.current].value.amount, 0.001
  end

  test "value_series memoizes the builder per period on the instance" do
    create_investment_account(balance: 1000, currency: "USD")
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: Date.current)

    series = Series.new(
      start_date: period.start_date, end_date: period.end_date,
      interval: period.interval, values: [], favorable_direction: "up"
    )
    builder = stub(balance_series: series)
    Balance::ChartSeriesBuilder.expects(:new).once.returns(builder)

    assert_same series, @statement.value_series(period: period)
    assert_same series, @statement.value_series(period: period)
  end

  test "holdings_value_series delegates to the builder's holdings balance series" do
    create_investment_account(balance: 1000, currency: "USD")
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: Date.current)

    series = Series.new(
      start_date: period.start_date, end_date: period.end_date,
      interval: period.interval, values: [], favorable_direction: "up"
    )
    builder = mock
    builder.expects(:holdings_balance_series).once.returns(series)
    Balance::ChartSeriesBuilder.expects(:new).once.returns(builder)

    assert_same series, @statement.holdings_value_series(period: period)
  end

  test "gains_series delegates to the builder's gains series" do
    create_investment_account(balance: 1000, currency: "USD")
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: Date.current)

    series = Series.new(
      start_date: period.start_date, end_date: period.end_date,
      interval: period.interval, values: [], favorable_direction: "up"
    )
    builder = mock
    builder.expects(:gains_series).once.returns(series)
    Balance::ChartSeriesBuilder.expects(:new).once.returns(builder)

    assert_same series, @statement.gains_series(period: period)
  end

  test "value_series is historical where portfolio_value is live, so a closed account diverges" do
    # The series is charted from the historical scope, so a disabled broker
    # keeps its balance up to its cut-off; portfolio_value only sees visible
    # accounts and drops it immediately.
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: 5.days.ago.to_date)

    open_account = create_investment_account(balance: 1000, currency: "USD")
    closed = create_investment_account(balance: 300, currency: "USD")

    create_balance(open_account, date: 12.days.ago.to_date, amount: 1000)
    create_balance(closed, date: 12.days.ago.to_date, amount: 300)

    closed.update!(status: "disabled", disabled_at: 2.days.ago)

    assert_equal 1000, @statement.portfolio_value
    assert_in_delta 1300, @statement.value_series(period: period).values.last.value.amount, 0.001
  end

  test "value_series returns a zero series when there are no investment accounts" do
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: Date.current)

    series = @statement.value_series(period: period)

    assert_predicate series.values, :any?
    assert series.values.all? { |v| v.value.amount.zero? }
  end

  test "value_series does not chart leading zeros before a linked account's first supported history" do
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: Date.current)
    account = create_investment_account(balance: 1000)
    first_synced = 4.days.ago.to_date

    # Balance rows exist for every day (zeros before the connection), and the
    # first provider-sourced entry dates the real history.
    (0..10).each { |offset| create_balance(account, date: 10.days.ago.to_date + offset, amount: offset >= 6 ? 1000 : 0) }
    account.entries.create!(date: first_synced, name: "Deposit", amount: -1000, currency: "USD", source: "plaid", entryable: Transaction.new)

    series = @statement.value_series(period: period)

    assert_equal first_synced, series.values.first.date
    assert series.values.none? { |v| v.date < first_synced }
    assert_equal 1000, series.values.first.value.amount
  end

  # A period that ends before any account's history has nothing to chart. The
  # builder still emits the balance rows' zeros for it, and charting those
  # would show a portfolio worth $0.
  test "every series is empty for a period that ends before any supported history" do
    account = create_investment_account(balance: 1000)
    first_synced = 4.days.ago.to_date
    (0..20).each { |offset| create_balance(account, date: 20.days.ago.to_date + offset, amount: offset >= 16 ? 1000 : 0) }
    account.entries.create!(date: first_synced, name: "Deposit", amount: -1000, currency: "USD", source: "plaid", entryable: Transaction.new)

    before_history = Period.custom(start_date: 20.days.ago.to_date, end_date: 10.days.ago.to_date)
    built = Balance::ChartSeriesBuilder.new(account_ids: [ account.id ], currency: "USD", period: before_history, favorable_direction: "up").balance_series
    assert_predicate built.values, :any?, "the builder charts the period's zero balances"

    [ :value_series, :holdings_value_series, :gains_series ].each do |kind|
      series = InvestmentStatement.new(@family).public_send(kind, period: before_history)

      assert_empty series.values, "#{kind} charts nothing before history"
      assert_nil series.trend, kind
    end

    # The boundary: a period ending on the first day of history keeps that day.
    to_start = Period.custom(start_date: 20.days.ago.to_date, end_date: first_synced)
    assert_equal [ first_synced ], InvestmentStatement.new(@family).value_series(period: to_start).values.map(&:date)
    # And a one-day period on that first day, which the trim leaves untouched.
    first_day = Period.custom(start_date: first_synced, end_date: first_synced)
    assert_equal [ first_synced ], InvestmentStatement.new(@family).value_series(period: first_day).values.map(&:date)
  end

  # The family series start where the earliest broker's history starts, not
  # where the latest one's does: linking a new broker must not erase the
  # history of one the family already had, open or closed.
  test "a closed broker keeps its history before a newer broker's first activity" do
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: Date.current)
    older_start = 8.days.ago.to_date
    newer_start = 2.days.ago.to_date

    older = create_investment_account(balance: 500)
    newer = create_investment_account(balance: 1000)
    (0..10).each do |offset|
      date = 10.days.ago.to_date + offset
      create_balance(older, date: date, amount: date >= older_start ? 500 : 0)
      create_balance(newer, date: date, amount: date >= newer_start ? 1000 : 0)
    end
    older.entries.create!(date: older_start, name: "Deposit", amount: -500, currency: "USD", source: "plaid", entryable: Transaction.new)
    newer.entries.create!(date: newer_start, name: "Deposit", amount: -1000, currency: "USD", source: "plaid", entryable: Transaction.new)

    # Closed before the newer broker's first activity: its cut-off is 4 days ago.
    older.update!(status: "disabled", disabled_at: 3.days.ago)

    [ :value_series, :holdings_value_series ].each do |kind|
      series = InvestmentStatement.new(@family).public_send(kind, period: period)
      by_date = series.values.index_by(&:date)

      assert_equal older_start, series.values.first.date, "#{kind} starts at the closed broker's first history"
      (older_start..4.days.ago.to_date).each do |date|
        assert_in_delta 500, by_date.fetch(date).value.amount, 0.001, "#{kind} on #{date} keeps the closed broker"
      end
      assert_in_delta 0, by_date.fetch(3.days.ago.to_date).value.amount, 0.001, "#{kind} after the cut-off"
      assert_in_delta 1000, by_date.fetch(Date.current).value.amount, 0.001
      # Dates before any broker's history are still trimmed.
      assert series.values.none? { |v| v.date < older_start }, "#{kind} charts no leading zeros"
    end
  end

  # A manual account's balances are real history, not a broker's zeros before
  # its first snapshot, so the trim to the linked broker's start must not
  # cut a manual account's earlier points out of the family series.
  test "a manual account keeps its history before a linked broker's first activity" do
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: Date.current)
    manual_start = 8.days.ago.to_date
    linked_start = 3.days.ago.to_date

    manual = create_investment_account(balance: 300)
    linked = create_investment_account(balance: 1000)
    (manual_start..Date.current).each { |date| create_balance(manual, date: date, amount: 300) }
    (0..10).each do |offset|
      date = 10.days.ago.to_date + offset
      create_balance(linked, date: date, amount: date >= linked_start ? 1000 : 0)
    end
    linked.entries.create!(date: linked_start, name: "Deposit", amount: -1000, currency: "USD", source: "plaid", entryable: Transaction.new)

    series = @statement.value_series(period: period)
    by_date = series.values.index_by(&:date)

    assert_equal manual_start, series.values.first.date, "the series starts with the manual account's history"
    assert_in_delta 300, by_date.fetch(5.days.ago.to_date).value.amount, 0.001, "before the broker linked"
    assert_in_delta 1300, by_date.fetch(Date.current).value.amount, 0.001
    assert series.values.none? { |v| v.date < manual_start }, "dates before any history are still trimmed"
  end

  # An account whose provider sends only valuations has no provider activity
  # or holdings to start from, so its own balances are its history, as a
  # manual account's are. Counted as linked, it added no start of its own
  # and the trim to the broker's start cut it out.
  test "an account with only provider valuations keeps its history before a broker's first activity" do
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: Date.current)
    valued_start = 8.days.ago.to_date
    broker_start = 3.days.ago.to_date

    valued = create_investment_account(balance: 300)
    broker = create_investment_account(balance: 1000)
    (valued_start..Date.current).each { |date| create_balance(valued, date: date, amount: 300) }
    valued.entries.create!(date: valued_start, name: "Valuation", amount: 300, currency: "USD", source: "plaid",
                           entryable: Valuation.new(kind: "reconciliation"))
    (0..10).each do |offset|
      date = 10.days.ago.to_date + offset
      create_balance(broker, date: date, amount: date >= broker_start ? 1000 : 0)
    end
    broker.entries.create!(date: broker_start, name: "Deposit", amount: -1000, currency: "USD", source: "plaid", entryable: Transaction.new)

    series = @statement.value_series(period: period)

    assert_equal valued_start, series.values.first.date, "the series starts with the valued account's history"
  end

  # A rate stored after a series was cached (the exchange-rate job backfills
  # without a sync or an account write) changes every converted figure, so
  # the cached series must not be served again.
  test "the series cache key moves when an exchange rate is stored" do
    period = Period.custom(start_date: 5.days.ago.to_date, end_date: Date.current)
    before = @statement.send(:series_cache_key, :value, period)

    travel 1.second do
      ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: 2.days.ago.to_date, rate: 1.1)
      assert_not_equal before, InvestmentStatement.new(@family, user: nil).send(:series_cache_key, :value, period)
    end
  end

  test "an open older broker keeps its history when a newer broker links" do
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: Date.current)
    older_start = 6.days.ago.to_date
    newer_start = 2.days.ago.to_date

    older = create_investment_account(balance: 500)
    newer = create_investment_account(balance: 1000)
    (0..10).each do |offset|
      date = 10.days.ago.to_date + offset
      create_balance(older, date: date, amount: date >= older_start ? 500 : 0)
      create_balance(newer, date: date, amount: date >= newer_start ? 1000 : 0)
    end
    older.entries.create!(date: older_start, name: "Deposit", amount: -500, currency: "USD", source: "plaid", entryable: Transaction.new)
    newer.entries.create!(date: newer_start, name: "Deposit", amount: -1000, currency: "USD", source: "plaid", entryable: Transaction.new)

    series = @statement.value_series(period: period)
    by_date = series.values.index_by(&:date)

    assert_equal older_start, series.values.first.date
    assert_in_delta 500, by_date.fetch(3.days.ago.to_date).value.amount, 0.001, "before the newer broker linked"
    assert_in_delta 1500, by_date.fetch(Date.current).value.amount, 0.001
    assert series.values.none? { |v| v.date < older_start }
  end

  # Every family series goes through the same trim, so assert the rule on
  # each kind, with the builder's output fixed so only the trim decides.
  test "value, holdings value and gains series all trim at the earliest supported start" do
    period = Period.custom(start_date: 10.days.ago.to_date, end_date: Date.current)
    older = create_investment_account(balance: 0)
    newer = create_investment_account(balance: 0)
    older.entries.create!(date: 6.days.ago.to_date, name: "Deposit", amount: -1, currency: "USD", source: "plaid", entryable: Transaction.new)
    newer.entries.create!(date: 2.days.ago.to_date, name: "Deposit", amount: -1, currency: "USD", source: "plaid", entryable: Transaction.new)

    values = (0..10).map do |offset|
      date = 10.days.ago.to_date + offset
      Series::Value.new(date: date, date_formatted: date.to_s, value: Money.new(offset, "USD"),
        trend: Trend.new(current: Money.new(offset, "USD"), previous: Money.new(offset, "USD"), favorable_direction: "up"))
    end
    built = Series.new(start_date: values.first.date, end_date: values.last.date, interval: "1 day", values: values, favorable_direction: "up")
    Balance::ChartSeriesBuilder.stubs(:new).returns(stub(balance_series: built, holdings_balance_series: built, gains_series: built))

    [ :value_series, :holdings_value_series, :gains_series ].each do |kind|
      series = InvestmentStatement.new(@family).public_send(kind, period: period)

      assert_equal 6.days.ago.to_date, series.start_date, kind
      assert_equal (6.days.ago.to_date..Date.current).to_a, series.values.map(&:date), kind
    end
  end

  # Members of one family see different accounts, and two members with no
  # shares have the same shares version, so the user is what keeps their
  # cached series apart.
  test "two members of one family get different series cache keys" do
    period = Period.last_30_days
    first, second = 2.times.map do |i|
      @family.users.create!(email: "member-#{i}-#{SecureRandom.hex(4)}@example.com", password: "password123!A",
        first_name: "Member", last_name: i.to_s, role: "member")
    end

    first_key = InvestmentStatement.new(@family, user: first).send(:series_cache_key, :value, period)
    second_key = InvestmentStatement.new(@family, user: second).send(:series_cache_key, :value, period)

    assert_not_equal first_key, second_key, "two members with no shares shared one cached series"
  end

  # A cached series holds its formatted date strings, so a change of date
  # format or locale must not serve the old strings.
  test "the series cache key moves with the family date format and the locale" do
    period = Period.last_30_days
    before = @statement.send(:series_cache_key, :value, period)

    @family.update_columns(date_format: "%d.%m.%Y")
    after_format = InvestmentStatement.new(@family, user: nil).send(:series_cache_key, :value, period)
    assert_not_equal before, after_format, "a new date format kept the cached series"

    after_locale = I18n.with_locale(:fr) { InvestmentStatement.new(@family, user: nil).send(:series_cache_key, :value, period) }
    assert_not_equal after_format, after_locale, "a new locale kept the cached series"
  end

  test "series cache key changes when a share is revoked" do
    shared_user = users(:new_email)
    account = create_investment_account(balance: 1000)
    share = account.share_with!(shared_user, permission: "read_only", include_in_finances: true)
    period = Period.last_30_days

    before = InvestmentStatement.new(@family, user: shared_user).send(:series_cache_key, :value, period)
    share.destroy!
    after = InvestmentStatement.new(@family, user: shared_user).send(:series_cache_key, :value, period)

    assert_not_equal before, after, "a revoked share must not keep serving the series it was part of"
  end

  test "gains series cache key changes when a holding's cost basis is edited by hand" do
    account = create_investment_account(balance: 1000)
    security = Security.create!(ticker: "AAPL", name: "Apple")
    holding = Holding.create!(
      account: account, security: security, date: Date.current,
      qty: 10, price: 100, amount: 1000, currency: "USD"
    )
    period = Period.last_30_days

    gains_before = InvestmentStatement.new(@family).send(:series_cache_key, :gains, period)

    # HoldingsController#update writes the holding alone: no sync completes
    # and the account row is untouched, so the family key does not move.
    travel 1.second do
      holding.set_manual_cost_basis!(90)
    end

    gains_after = InvestmentStatement.new(@family).send(:series_cache_key, :gains, period)

    # The value series reads balances, but every series is trimmed by
    # provider holdings, so every key carries the holdings version, and a
    # manual cost-basis edit, rare and made by hand, costs the value charts
    # one cache miss.
    assert_not_equal gains_before, gains_after, "a cost-basis edit must not keep serving the gains built before it"
  end

  test "gains series cache key changes when a holding is deleted" do
    account = create_investment_account(balance: 1000)
    security = Security.create!(ticker: "AAPL", name: "Apple")
    holding = Holding.create!(
      account: account, security: security, date: Date.current,
      qty: 10, price: 100, amount: 1000, currency: "USD"
    )
    period = Period.last_30_days

    before = InvestmentStatement.new(@family).send(:series_cache_key, :gains, period)
    holding.destroy!
    after = InvestmentStatement.new(@family).send(:series_cache_key, :gains, period)

    assert_not_equal before, after
  end

  # A series cached under one history trim must not be served under another:
  # the trim decides the series' first point, and nothing else in the key
  # moves when only the trim does.
  test "every series cache key changes with the history trim, and the series is trimmed by it" do
    create_investment_account(balance: 1000)
    period = Period.last_30_days
    kinds = %i[value holdings_value gains]

    earliest = kinds.index_with { |kind| InvestmentStatement.new(@family).send(:series_cache_key, kind, period) }
    common_statement = InvestmentStatement.new(@family)
    common_statement.stubs(:series_history_start).returns(:common)
    common = kinds.index_with { |kind| common_statement.send(:series_cache_key, kind, period) }

    kinds.each { |kind| assert_not_equal earliest[kind], common[kind], "#{kind} key must carry the trim" }

    Balance::LinkedInvestmentSeriesNormalizer.expects(:trim_to_supported_history)
      .with(anything, has_entries(history_start: :common)).returns(:trimmed)
    Rails.cache.stubs(:fetch).yields
    common_statement.send(:fetch_series, :value, period) { |builder| builder.balance_series }
  end

  # Unlinking clears holdings.account_provider_id with update_all, which leaves
  # updated_at alone. The supported-history trim reads that column, so the
  # cached series must not outlive the link.
  test "every series cache key changes when a provider link is removed" do
    account = create_investment_account(balance: 1000)
    provider = AccountProvider.create!(account: account, provider: plaid_accounts(:one))
    security = Security.create!(ticker: "NVDA", name: "Nvidia")
    Holding.create!(
      account: account, security: security, date: Date.current,
      qty: 10, price: 100, amount: 1000, currency: "USD", account_provider_id: provider.id
    )
    period = Period.last_30_days
    kinds = %i[value holdings_value gains]

    before = kinds.index_with { |kind| InvestmentStatement.new(@family).send(:series_cache_key, kind, period) }
    account.holdings.where(account_provider_id: provider.id).update_all(account_provider_id: nil)
    after = kinds.index_with { |kind| InvestmentStatement.new(@family).send(:series_cache_key, kind, period) }

    kinds.each do |kind|
      assert_not_equal before[kind], after[kind], "#{kind} series key survived the unlink"
    end
  end

  test "every series cache key changes when a holding is deleted" do
    # Every series is trimmed to the supported-history start, which provider
    # holdings decide, so the value and holdings-value charts depend on
    # holding rows too, not only the gains series.
    account = create_investment_account(balance: 1000)
    security = Security.create!(ticker: "MSFT", name: "Microsoft")
    holding = Holding.create!(
      account: account, security: security, date: Date.current,
      qty: 10, price: 100, amount: 1000, currency: "USD"
    )
    period = Period.last_30_days
    kinds = %i[value holdings_value gains]

    before = kinds.index_with { |kind| InvestmentStatement.new(@family).send(:series_cache_key, kind, period) }
    holding.destroy!
    after = kinds.index_with { |kind| InvestmentStatement.new(@family).send(:series_cache_key, kind, period) }

    kinds.each do |kind|
      assert_not_equal before[kind], after[kind], "the #{kind} series must not keep its pre-deletion start date"
    end
  end

  # The negative case for the key tests below: a key that moved on every
  # request would pass all of them and never hit the cache.
  test "every series cache key is reused while nothing it reads changes" do
    create_investment_account(balance: 1000)
    period = Period.last_30_days
    kinds = %i[value holdings_value gains]

    first = kinds.index_with { |kind| InvestmentStatement.new(@family).send(:series_cache_key, kind, period) }
    second = kinds.index_with { |kind| InvestmentStatement.new(@family.reload).send(:series_cache_key, kind, period) }

    assert_equal first, second
  end

  # Every series is built in family.currency. A profile currency change
  # neither syncs nor writes an account, so nothing else in the key moves.
  test "every series cache key changes when the family currency changes" do
    create_investment_account(balance: 1000)
    period = Period.last_30_days
    kinds = %i[value holdings_value gains]

    before = kinds.index_with { |kind| InvestmentStatement.new(@family).send(:series_cache_key, kind, period) }
    @family.update!(currency: "EUR")
    after = kinds.index_with { |kind| InvestmentStatement.new(@family.reload).send(:series_cache_key, kind, period) }

    kinds.each do |kind|
      assert_not_equal before[kind], after[kind], "the #{kind} series must not keep serving amounts in the old currency"
    end
  end

  # An account with no holdings that is not the most recently updated one
  # leaves the holdings version, the sync time and accounts.maximum(:updated_at)
  # where they were before it existed in the cache, so only the account count
  # can tell the post-deletion key from the one that still includes it.
  test "every series cache key changes when an account without holdings is deleted" do
    create_investment_account(balance: 1000)
    cash_only = create_investment_account(balance: 500)
    cash_only.update_column(:updated_at, 1.year.ago)
    period = Period.last_30_days
    kinds = %i[value holdings_value gains]

    before = kinds.index_with { |kind| InvestmentStatement.new(@family).send(:series_cache_key, kind, period) }
    cash_only.destroy!
    after = kinds.index_with { |kind| InvestmentStatement.new(@family).send(:series_cache_key, kind, period) }

    kinds.each do |kind|
      assert_not_equal before[kind], after[kind], "the #{kind} series must not keep counting the deleted account"
    end
  end

  test "totals cache invalidates when family currency changes" do
    create_investment_account(balance: 500)
    period = Period.last_30_days

    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    dummy_result = { contributions: 0, withdrawals: 0, buys: 0, sells: 0, dividends: 0, interest: 0, trades_count: 0 }
    InvestmentStatement::Totals.expects(:new).twice.returns(stub(call: dummy_result))

    statement = InvestmentStatement.new(@family)
    statement.totals(period: period)

    @family.update!(currency: "EUR")
    InvestmentStatement.new(@family.reload).totals(period: period)
  end

  test "totals cache invalidates when an exchange rate is stored" do
    create_investment_account(balance: 500)
    period = Period.last_30_days

    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    dummy_result = { contributions: 0, withdrawals: 0, buys: 0, sells: 0, dividends: 0, interest: 0, trades_count: 0 }
    InvestmentStatement::Totals.expects(:new).twice.returns(stub(call: dummy_result))

    InvestmentStatement.new(@family).totals(period: period)

    ExchangeRate.create!(from_currency: "KRW", to_currency: "USD", date: Date.current, rate: 0.00075)
    InvestmentStatement.new(@family.reload).totals(period: period)
  end

  # Two parcels of one security, materialised the way a sync does: 60 bought on
  # 2024-01-10 at $12 and 40 on 2024-03-05 at $20 (blended $15.20), then 40 sold
  # on 2024-06-01 at $25 and priced at $30 the day after. Average cost relieves
  # the sale at the blend, so every figure below follows from $15.20, not from
  # either parcel's own price.
  test "investment statement figures on the two-parcel fixture" do
    travel_to Time.zone.local(2024, 6, 2, 12) do
      account, security, sale = materialize_two_parcel_example(first_parcel_label: "Buy")

      assert_equal 12, cost_basis_on(account, security, Date.new(2024, 3, 4)), "the first parcel alone"
      assert_equal BigDecimal("15.2"), cost_basis_on(account, security, Date.new(2024, 5, 31)), "both parcels, before the sale"
      assert_equal BigDecimal("15.2"), cost_basis_on(account, security, Date.new(2024, 6, 1)), "the sale relieves at the blend"

      holding = @statement.current_holdings.first
      assert_equal 60, holding.qty
      assert_equal Money.new(BigDecimal("15.2"), "USD"), holding.avg_cost
      # 60 x $30 = $1,800 against 60 x $15.20 = $912.
      assert_equal Money.new(1800, "USD"), holding.trend.current
      assert_equal Money.new(912, "USD"), holding.trend.previous
      assert_equal 888, @statement.unrealized_gains

      # 40 x $25 = $1,000 against 40 x $15.20 = $608.
      gain = sale.realized_gain_loss
      assert_equal Money.new(1000, "USD"), gain.current
      assert_equal Money.new(608, "USD"), gain.previous
      assert_equal Money.new(392, "USD"), gain.value
    end
  end

  # The same fixture with the first parcel transferred in rather than bought.
  # Its cost is unknown, and today that makes the whole position unknown on
  # every date it is held: the $20 parcel's own price is not applied to the
  # transferred units, and the sale has no realized gain.
  test "investment statement figures on the two-parcel fixture with the first parcel transferred in" do
    travel_to Time.zone.local(2024, 6, 2, 12) do
      account, security, sale = materialize_two_parcel_example(first_parcel_label: Trade::TRANSFER_LABEL)

      assert_nil cost_basis_on(account, security, Date.new(2024, 3, 4))
      assert_nil cost_basis_on(account, security, Date.new(2024, 5, 31)), "not the $20 parcel's price"
      assert_nil cost_basis_on(account, security, Date.new(2024, 6, 2))

      holding = @statement.current_holdings.first
      assert_equal 60, holding.qty
      assert_nil holding.avg_cost
      assert_nil holding.trend
      assert_equal 0, @statement.unrealized_gains

      assert_nil sale.realized_gain_loss
    end
  end

  # ---------------------------------------------- unconvertible currencies

  test "unconvertible_currencies names an account currency with no rate" do
    ExchangeRate.stubs(:provider).returns(nil)
    create_investment_account(balance: 1000, currency: "USD")
    create_investment_account(balance: 1000, currency: "EUR")
    create_investment_account(balance: 1000, currency: "ZAR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)

    assert_equal [ "ZAR" ], @statement.unconvertible_currencies
  end

  # An unrated account counts only when the allocation would have taken value
  # from it: a positive balance, or positive holdings, as positive_account_cash.
  test "unconvertible_currencies names an unrated account only when it adds value" do
    ExchangeRate.stubs(:provider).returns(nil)
    create_investment_account(balance: 0, currency: "ZAR")
    create_investment_account(balance: -50, currency: "GBP")
    assert_empty @statement.unconvertible_currencies, "an empty or negative account with no holdings leaves nothing out"

    create_investment_account(balance: 50, currency: "CHF")
    assert_equal [ "CHF" ], InvestmentStatement.new(@family, user: nil).unconvertible_currencies
  end

  # A provider position in a rated currency, in an account whose own currency
  # has no rate: the position counts, but the account's balance cannot convert.
  test "unconvertible_currencies names an unrated account that holds a positive position" do
    ExchangeRate.stubs(:provider).returns(nil)
    account = create_investment_account(balance: 0, currency: "ZAR")
    provider = synced_provider_for(account)
    Holding.create!(account: account, security: create_classified_security(asset_class: "equity"),
                    date: Date.current, qty: 1, price: 500, amount: 500, currency: "USD",
                    account_provider_id: provider.id)

    assert_equal [ "ZAR" ], @statement.unconvertible_currencies
  end

  # A provider can report a position in a currency other than its account's.
  test "unconvertible_currencies names a held position's currency with no rate" do
    ExchangeRate.stubs(:provider).returns(nil)
    account = create_investment_account(balance: 1000, currency: "USD")
    provider = synced_provider_for(account)
    holding = Holding.create!(account: account, security: create_classified_security(asset_class: "equity"),
                              date: Date.current, qty: 1, price: 500, amount: 500, currency: "ZAR",
                              account_provider_id: provider.id)

    assert_equal [ "ZAR" ], @statement.unconvertible_currencies

    holding.update_columns(amount: 0)
    assert_empty InvestmentStatement.new(@family, user: nil).unconvertible_currencies,
                 "a position worth nothing leaves nothing out"
  end

  # ---------------------------------------------- allocation by classification

  test "allocation groups by asset class, and cash counts as liquidity" do
    account = create_investment_account(balance: 3000, cash_balance: 1000)
    equity = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
    bond = create_classified_security(asset_class: "fixed_income", asset_sub_class: "bond")
    Holding.create!(account: account, security: equity, date: Date.current, qty: 1, price: 1200, amount: 1200, currency: "USD")
    Holding.create!(account: account, security: bond, date: Date.current, qty: 1, price: 800, amount: 800, currency: "USD")

    segments = @statement.allocation_by("asset_class").index_by(&:id)

    assert_equal %w[equity fixed_income liquidity], segments.keys.sort
    assert_equal 1200, segments["equity"].amount.amount
    assert_equal 800, segments["fixed_income"].amount.amount
    assert_equal 1000, segments["liquidity"].amount.amount, "the account's cash is liquidity"
  end

  # The bucket has to be a real segment: a portfolio of unclassified
  # securities is told it has nothing classified yet rather than handed an
  # empty list a caller would read as "nothing to show".
  test "an entirely unclassified portfolio gets one Unclassified segment, not an empty list" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    security = create_classified_security(asset_class: nil, asset_sub_class: nil)
    Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    segments = @statement.allocation_by("asset_class")

    assert_equal 1, segments.length
    assert_equal InvestmentStatement::UNCLASSIFIED, segments.first.id
    assert_equal 1000, segments.first.amount.amount
    assert_in_delta 100, segments.first.weight, 0.01
  end

  # A cash balance is liquidity, and it is cash as a sub-class -- but it has
  # no sector and no region, and putting it in one would invent an exposure
  # the family does not have.
  test "cash lands in liquidity by asset class and in Unclassified by sector" do
    account = create_investment_account(balance: 1000, cash_balance: 1000)

    by_class = @statement.allocation_by("asset_class").index_by(&:id)
    by_sector = @statement.allocation_by("sector").index_by(&:id)
    by_sub_class = @statement.allocation_by("asset_sub_class").index_by(&:id)
    by_region = @statement.allocation_by("region").index_by(&:id)

    assert_equal 1000, by_class["liquidity"].amount.amount
    assert_equal 1000, by_sub_class["cash"].amount.amount
    assert_equal 1000, by_sector[InvestmentStatement::UNCLASSIFIED].amount.amount,
                 "cash was given a sector it does not have"
    assert_equal 1000, by_region[InvestmentStatement::UNCLASSIFIED].amount.amount,
                 "cash was given a region it does not have"
  end

  # A non-primary-currency cash POSITION is a real holding -- Security.cash_for
  # creates one per currency -- and its classification columns may be empty.
  # Reading the column alone would file the family's euros under Unclassified
  # while the account's own cash balance sits under Liquidity: two answers for
  # the same money on one chart.
  #
  # The columns are emptied with `update_columns` so the test exercises the
  # `cash?` rule whatever a callback or default would otherwise put there.
  test "a cash holding is liquidity, whatever its classification columns say" do
    account = create_investment_account(balance: 2000, cash_balance: 0)
    cash_security = Security.create!(ticker: "CASH-EUR-#{SecureRandom.hex(3)}", kind: "cash", offline: true)
    cash_security.update_columns(asset_class: nil, asset_sub_class: nil, classification_source: nil)
    assert_nil cash_security.reload.asset_class, "precondition: the taxonomy is empty here"
    Holding.create!(account: account, security: cash_security, date: Date.current,
                    qty: 1, price: 2000, amount: 2000, currency: "USD")

    by_class = @statement.allocation_by("asset_class").index_by(&:id)
    by_sub = @statement.allocation_by("asset_sub_class").index_by(&:id)

    assert_equal 2000, by_class["liquidity"]&.amount&.amount,
                 "a cash holding was filed as Unclassified"
    assert_equal 2000, by_sub["cash"]&.amount&.amount

    # And the drill-down agrees, or the parent row and its children disagree.
    children = @statement.allocation_children("asset_class", "liquidity").index_by(&:id)
    assert_equal 2000, children["cash"]&.amount&.amount
  end

  test "allocation groups by sector and region from the security's own columns" do
    account = create_investment_account(balance: 2000, cash_balance: 0)
    tech = create_classified_security(sector: "Technology", region: "north_america")
    bank = create_classified_security(sector: "Financials", region: "europe")
    Holding.create!(account: account, security: tech, date: Date.current, qty: 1, price: 1500, amount: 1500, currency: "USD")
    Holding.create!(account: account, security: bank, date: Date.current, qty: 1, price: 500, amount: 500, currency: "USD")

    by_sector = @statement.allocation_by("sector").index_by(&:id)
    by_region = @statement.allocation_by("region").index_by(&:id)

    assert_equal 1500, by_sector["Technology"].amount.amount
    assert_equal 500, by_sector["Financials"].amount.amount
    assert_equal 1500, by_region["north_america"].amount.amount
    assert_equal 500, by_region["europe"].amount.amount
  end

  test "a partly classified portfolio reports both the classified and the rest" do
    account = create_investment_account(balance: 2000, cash_balance: 0)
    known = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
    unknown = create_classified_security(asset_class: nil)
    Holding.create!(account: account, security: known, date: Date.current, qty: 1, price: 1500, amount: 1500, currency: "USD")
    Holding.create!(account: account, security: unknown, date: Date.current, qty: 1, price: 500, amount: 500, currency: "USD")

    segments = @statement.allocation_by("asset_class").index_by(&:id)

    assert_equal 1500, segments["equity"].amount.amount
    assert_equal 500, segments[InvestmentStatement::UNCLASSIFIED].amount.amount
    assert_in_delta 100, segments.values.sum(&:weight), 0.02, "weights must still sum to 100"
  end

  # The drill-down: asset class -> sub-class -> holdings.
  test "an asset class expands to its sub-classes, and a sub-class to its holdings" do
    account = create_investment_account(balance: 3000, cash_balance: 0)
    stock = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
    etf = create_classified_security(asset_class: "equity", asset_sub_class: "etf")
    Holding.create!(account: account, security: stock, date: Date.current, qty: 1, price: 2000, amount: 2000, currency: "USD")
    Holding.create!(account: account, security: etf, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    sub_classes = @statement.allocation_children("asset_class", "equity").index_by(&:id)

    assert_equal %w[etf stock], sub_classes.keys.sort
    assert_equal 2000, sub_classes["stock"].amount.amount
    assert_equal 1000, sub_classes["etf"].amount.amount

    holdings = @statement.allocation_children("asset_sub_class", "stock")

    assert_equal 1, holdings.length
    assert_equal 2000, holdings.first.amount.amount
  end

  # Expanding Liquidity has to show the cash, or the children contradict the
  # parent row's amount.
  test "Liquidity expands to the account cash it is made of" do
    create_investment_account(balance: 1000, cash_balance: 1000)

    children = @statement.allocation_children("asset_class", "liquidity").index_by(&:id)

    assert_equal 1000, children["cash"].amount.amount
  end

  # The bottom level under Cash lists the account cash its parent counts, as ONE
  # position: two accounts' cash is one exposure, not two rows at half weight.
  # Asked with and without a parent, because Cash is reached both from
  # Liquidity (asset class first) and directly (sub-class first).
  test "two accounts' cash is one position under Cash" do
    create_investment_account(balance: 1000, cash_balance: 1000)
    create_investment_account(balance: 500, cash_balance: 500)

    [ nil, "liquidity" ].each do |parent|
      rows = @statement.allocation_children("asset_sub_class", "cash", parent: parent)

      assert_equal [ "cash" ], rows.map(&:id), "parent=#{parent.inspect}: account cash was not one position"
      assert_equal 1500, rows.first.amount.amount, "parent=#{parent.inspect}: the position was not both accounts' cash"
      assert_equal I18n.t("models.investment_statement.cash"), rows.first.name
    end
  end

  # Cash held in another currency converts into the family currency at every
  # level that counts it: 1,000 EUR at 1.1 is 1,100 USD in Liquidity and in the
  # Cash position below it, not 1,000.
  test "account cash in another currency converts at every level" do
    create_investment_account(balance: 1000, cash_balance: 1000, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)

    liquidity = @statement.allocation_by("asset_class").find { |s| s.id == "liquidity" }
    cash_sub = @statement.allocation_children("asset_class", "liquidity").find { |s| s.id == "cash" }
    position = @statement.allocation_children("asset_sub_class", "cash", parent: "liquidity").sole

    [ liquidity, cash_sub, position ].each_with_index do |segment, level|
      assert_equal 1100, segment.amount.amount, "level #{level}: EUR cash was not converted"
    end
  end

  # The parent counts each account's cash only where it is positive, so the
  # child does too: +1,000 and -500 is 1,000 at both levels, not a netted 500.
  # The second account's balance is 500 below the position it holds, which is
  # what makes its cash negative.
  test "negative account cash is left out below as above" do
    create_investment_account(balance: 1000, cash_balance: 1000)
    margin = create_investment_account(balance: 0, cash_balance: -500)
    Holding.create!(account: margin, security: create_classified_security(asset_class: "equity", asset_sub_class: "stock"),
                    date: Date.current, qty: 1, price: 500, amount: 500, currency: "USD")

    parent = @statement.allocation_children("asset_class", "liquidity").find { |r| r.id == "cash" }
    rows = @statement.allocation_children("asset_sub_class", "cash", parent: "liquidity")

    assert_equal 1000, parent.amount.amount, "precondition: the parent counts positive cash only"
    assert_equal [ 1000 ], rows.map { |r| r.amount.amount }, "the child cash row disagreed with its parent"
  end

  # Account cash sits on Liquidity/Cash only.
  test "account cash is not listed under a cash sub-class reached from another asset class" do
    create_investment_account(balance: 1000, cash_balance: 1000)
    assert_not_empty @statement.allocation_children("asset_sub_class", "cash", parent: "liquidity"),
                     "precondition: the cash is listed under Liquidity/Cash"

    assert_empty @statement.allocation_children("asset_sub_class", "cash", parent: "equity"),
                 "account cash was filed under equity"
    assert_empty @statement.allocation_children("asset_sub_class", "stock", parent: "liquidity"),
                 "account cash was listed outside the cash sub-class"
  end

  # One security held in a USD and a EUR account is one position of its whole
  # family-currency value, as `allocation` and `top_holdings` already report it.
  test "a security held in two accounts and two currencies is one row of the summed value" do
    usd = create_investment_account(balance: 1000, cash_balance: 0, currency: "USD")
    eur = create_investment_account(balance: 1000, cash_balance: 0, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)
    etf = create_classified_security(asset_class: "equity", asset_sub_class: "etf")
    Holding.create!(account: usd, security: etf, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")
    Holding.create!(account: eur, security: etf, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "EUR")

    rows = @statement.allocation_children("asset_sub_class", "etf", parent: "equity")

    assert_equal [ etf.id ], rows.map(&:id), "the security was listed once per account"
    assert_in_delta 2100, rows.first.amount.amount, 0.0001, "1,000 USD plus 1,000 EUR at 1.1 is 2,100"
    assert_in_delta 100, rows.first.weight, 0.01
  end

  # At every level, each bucket's children add up to the bucket, from both
  # entry points of the ladder, on a portfolio with every kind of row the
  # bottom level can hold: account cash in several accounts (one negative), a
  # cash security, and one security across two accounts.
  test "every allocation level sums to the bucket above it" do
    first = create_investment_account(balance: 3000, cash_balance: 700)
    second = create_investment_account(balance: 1000, cash_balance: 300)
    create_investment_account(balance: 0, cash_balance: -200)
    stock = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
    bond = create_classified_security(asset_class: "fixed_income", asset_sub_class: "bond")
    cash_security = Security.create!(ticker: "CASH-EUR-#{SecureRandom.hex(3)}", kind: "cash", offline: true)
    Holding.create!(account: first, security: stock, date: Date.current, qty: 1, price: 1200, amount: 1200, currency: "USD")
    Holding.create!(account: second, security: stock, date: Date.current, qty: 1, price: 400, amount: 400, currency: "USD")
    Holding.create!(account: first, security: bond, date: Date.current, qty: 1, price: 800, amount: 800, currency: "USD")
    Holding.create!(account: first, security: cash_security, date: Date.current, qty: 1, price: 300, amount: 300, currency: "USD")

    @statement.allocation_by("asset_class").each do |klass|
      subs = @statement.allocation_children("asset_class", klass.id)
      assert_in_delta klass.amount.amount, subs.sum { |s| s.amount.amount }, 0.0001, "#{klass.id}'s sub-classes did not sum to it"

      subs.each do |sub|
        positions = @statement.allocation_children("asset_sub_class", sub.id, parent: klass.id)
        assert_in_delta sub.amount.amount, positions.sum { |p| p.amount.amount }, 0.0001,
                        "#{klass.id}/#{sub.id}'s positions did not sum to it"
        assert_equal positions.map(&:id).uniq, positions.map(&:id), "#{klass.id}/#{sub.id} listed a position twice"
      end
    end

    @statement.allocation_by("asset_sub_class").each do |sub|
      positions = @statement.allocation_children("asset_sub_class", sub.id)
      assert_in_delta sub.amount.amount, positions.sum { |p| p.amount.amount }, 0.0001,
                      "#{sub.id}'s positions did not sum to it from the sub-class grouping"
    end
  end

  # Negative control: with no account cash and each security in one account,
  # the bottom level is the holdings as they are, row for row.
  test "a portfolio with no account cash and one holding per security lists its holdings unchanged" do
    account = create_investment_account(balance: 3000, cash_balance: 0)
    big = create_classified_security(name: "Big", asset_class: "equity", asset_sub_class: "stock")
    small = create_classified_security(name: "Small", asset_class: "equity", asset_sub_class: "stock")
    Holding.create!(account: account, security: big, date: Date.current, qty: 1, price: 2000, amount: 2000, currency: "USD")
    Holding.create!(account: account, security: small, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    rows = @statement.allocation_children("asset_sub_class", "stock", parent: "equity")

    assert_equal [ [ big.id, "Big", 2000, BigDecimal("66.67") ], [ small.id, "Small", 1000, BigDecimal("33.33") ] ],
                 rows.map { |r| [ r.id, r.name, r.amount.amount, r.weight ] }
    assert_empty @statement.allocation_children("asset_sub_class", "cash", parent: "liquidity"),
                 "a cash position appeared with no cash to show"
  end

  # A sector has no sub-sector here, and inventing one would be a different
  # chart. These render flat.
  test "the groupings that do not nest return no children" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    security = create_classified_security(sector: "Technology", region: "north_america")
    Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    %w[sector region currency account security].each do |grouping|
      assert_empty @statement.allocation_children(grouping, "Technology"), "#{grouping} invented a child level"
    end
  end

  # A sub-class name is not unique across asset classes, so the bottom level is
  # scoped to the branch it hangs from. Without it, opening equity's
  # `unclassified` also lists fixed income's, and the level reports more money
  # than the child above it.
  test "an unclassified sub-class opens onto its own asset class only" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    # asset_class set, asset_sub_class left blank -> UNCLASSIFIED in both classes.
    share = create_classified_security(ticker: "UEQ1", asset_class: "equity")
    bond = create_classified_security(ticker: "UFI1", asset_class: "fixed_income")
    Holding.create!(account: account, security: share, date: Date.current, qty: 1, price: 600, amount: 600, currency: "USD")
    Holding.create!(account: account, security: bond, date: Date.current, qty: 1, price: 400, amount: 400, currency: "USD")

    rows = @statement.allocation_children("asset_sub_class", InvestmentStatement::UNCLASSIFIED, parent: "equity")

    assert_equal [ share.id ], rows.map(&:id),
                 "fixed income's unclassified position leaked into equity's"
    assert_equal 600, rows.sum { |r| r.amount.amount }.to_i,
                 "the bottom level reported more than its parent holds"
  end

  # `build_segments` drops a non-positive ROW, which is right for a row but
  # makes the levels disagree: a sub-class holding +1,000 and -500 nets to 500
  # one level up, while the bottom level -- where they are two rows -- drops the
  # negative and reports 1,000. A negative amount is corrupt data (upsert_all
  # bypasses Holding's validations), so it is excluded before anything sums.
  test "a corrupt negative holding is excluded at every level, not just the bottom" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    good = create_classified_security(ticker: "POS1", asset_class: "equity", asset_sub_class: "stock")
    bad = create_classified_security(ticker: "NEG1", asset_class: "equity", asset_sub_class: "stock")
    Holding.create!(account: account, security: good, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")
    corrupt = Holding.create!(account: account, security: bad, date: Date.current, qty: 1, price: 500, amount: 500, currency: "USD")
    # Holding validates a non-negative amount, so reproduce the only way one
    # lands in production: a write that skips validation.
    corrupt.update_columns(amount: -500)

    top = @statement.allocation_by("asset_class")
    equity = top.find { |r| r.id == "equity" }
    parent = @statement.allocation_children("asset_class", "equity")
    stock = parent.find { |r| r.id == "stock" }
    bottom = @statement.allocation_children("asset_sub_class", "stock", parent: "equity")

    assert_equal 1000, equity.amount.amount.to_i, "the top-level segment netted the corrupt row in"
    assert_equal 1000, stock.amount.amount.to_i, "the negative row netted against the good one a level up"
    assert_equal 1000, bottom.sum { |r| r.amount.amount }.to_i, "the bottom level disagreed with its parent"
    assert_equal [ good.id ], bottom.map(&:id), "the corrupt position was still listed"
  end

  test "every allocation grouping measures the same portfolio" do
    # One account holding securities plus cash, one all-cash: the shape the
    # groupings could disagree on, since each reads the holdings plus each
    # account's cash.
    mixed = create_investment_account(balance: 10_000, cash_balance: 2_000)
    create_investment_account(balance: 3_000, cash_balance: 3_000)
    security = create_portfolio_security
    Holding.create!(account: mixed, security: security, date: Date.current, qty: 80, price: 100, amount: 8_000, currency: "USD")

    totals = InvestmentStatement::ALLOCATION_GROUPINGS.to_h do |by|
      segments = @statement.allocation_by(by)
      assert_in_delta 100.0, segments.sum(&:weight), 0.01, "#{by} weights must sum to 100"
      [ by, segments.sum { |segment| segment.amount.amount } ]
    end

    assert_equal [ @statement.portfolio_value ], totals.values.uniq,
      "every grouping must add up to the portfolio value: #{totals.inspect}"
  end

  # ------------------------------------------ one cash rule for every grouping
  #
  # Account cash is each account's balance less its allocatable holdings, in
  # the family currency, positive only. Every grouping, and every level of the
  # asset-class drill-down, files that one figure, so all of them sum to
  # T = sum over accounts of max(balance, holdings).

  # A balance no holding accounts for and no cash_balance explains -- a manual
  # crypto account, an account never synced -- is cash in every grouping.
  test "every grouping sums to the same total when an account has a balance and no holdings" do
    coherent = create_investment_account(balance: 3000, cash_balance: 1000)
    create_crypto_account(balance: 10_000, cash_balance: 0)
    stock = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
    Holding.create!(account: coherent, security: stock, date: Date.current, qty: 1, price: 2000, amount: 2000, currency: "USD")

    assert_every_grouping_and_level_sums_to 13_000
  end

  # The adapter default writes cash_balance = balance for a provider that sends
  # no cash figure. The holdings must not then be counted a second time.
  test "a cash_balance that is the whole balance is not counted twice" do
    account = create_investment_account(balance: 1500, cash_balance: 0)
    account.update_columns(cash_balance: 1500)
    stock = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
    Holding.create!(account: account, security: stock, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    assert_every_grouping_and_level_sums_to 1500
  end

  # 1,000 EUR at 1.1 is 1,100 USD, less a 550 USD position: 550 USD of cash.
  # Subtracting before converting gives 495; reading cash_balance gives 0. The
  # position is provider-held, since a manual holding in another currency than
  # its account's is not a current holding.
  test "account cash is the residual, converted per account" do
    account = create_investment_account(balance: 1000, cash_balance: 0, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)
    item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    provider = AccountProvider.create!(account: account, provider: item.coinstats_accounts.create!(name: "Brokerage", currency: "EUR"))
    stock = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
    Holding.create!(account: account, security: stock, date: Date.current, qty: 1, price: 550, amount: 550, currency: "USD",
                    account_provider: provider)

    liquidity = @statement.allocation_by("asset_class").find { |s| s.id == "liquidity" }
    cash_sub = @statement.allocation_children("asset_class", "liquidity").find { |s| s.id == "cash" }
    position = @statement.allocation_children("asset_sub_class", "cash", parent: "liquidity").find { |s| s.id == "cash" }

    [ liquidity, cash_sub, position ].each_with_index do |segment, level|
      assert_in_delta 550, segment&.amount&.amount.to_f, 0.0001, "level #{level}"
    end

    assert_in_delta 1100, @statement.allocation_by("account").sole.amount.amount, 0.0001
  end

  # The security grouping's Cash row, the kind grouping's cash and the Cash
  # sub-class are one figure. The third account sits below its holdings, so a
  # global residual (1,300) would disagree with the per-account rule (1,500).
  test "the security grouping's cash row is the same cash every grouping files" do
    first = create_investment_account(balance: 3000, cash_balance: 1000)
    create_investment_account(balance: 500, cash_balance: 500)
    margin = create_investment_account(balance: 800, cash_balance: -200)
    stock = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
    Holding.create!(account: first, security: stock, date: Date.current, qty: 1, price: 2000, amount: 2000, currency: "USD")
    Holding.create!(account: margin, security: stock, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    security_cash = @statement.allocation_by("security").find { |s| s.id == "cash" }
    kind_cash = @statement.allocation_by("kind").find { |s| s.id == "cash" }
    sub_class_cash = @statement.allocation_by("asset_sub_class").find { |s| s.id == "cash" }

    assert_equal 1500, @statement.send(:account_cash_total)
    [ security_cash, kind_cash, sub_class_cash ].each_with_index do |segment, index|
      assert_equal 1500, segment&.amount&.amount, "segment #{index} did not file the account cash"
    end
  end

  # Margin in one account cannot net against cash in another: A is 200 below
  # its holdings, B is 500 above, so the cash is 500, not 300, and T is 2,500.
  test "an account below its holdings contributes no cash and offsets no other account's cash" do
    margin_case_accounts

    assert_equal 500, @statement.allocation_by("asset_sub_class").find { |s| s.id == "cash" }&.amount&.amount
    assert_equal 500, @statement.allocation_by("security").find { |s| s.id == "cash" }&.amount&.amount
    assert_every_grouping_and_level_sums_to 2500

    InvestmentStatement::ALLOCATION_GROUPINGS.each do |by|
      assert @statement.allocation_by(by).all? { |s| s.amount.amount.positive? }, "#{by} has a non-positive segment"
    end
  end

  # The control: balances equal holdings plus cash_balance everywhere, so
  # balance less holdings and cash_balance are the same figure and every
  # grouping, weight and top_holdings weight is what either source gives.
  test "a coherent portfolio is unchanged" do
    first = create_investment_account(balance: 3000, cash_balance: 1000)
    second = create_investment_account(balance: 500, cash_balance: 500)
    stock = create_classified_security(ticker: "STK646", name: "Stock", asset_class: "equity", asset_sub_class: "stock", sector: "Technology", region: "north_america")
    bond = create_classified_security(ticker: "BND646", name: "Bond", asset_class: "fixed_income", asset_sub_class: "bond")
    Holding.create!(account: first, security: stock, date: Date.current, qty: 1, price: 1200, amount: 1200, currency: "USD")
    Holding.create!(account: first, security: bond, date: Date.current, qty: 1, price: 800, amount: 800, currency: "USD")

    figures = ->(by) { @statement.allocation_by(by).map { |s| [ s.id, s.amount.amount.to_i, s.weight.to_f ] } }

    # The security grouping ranks its Cash row by value with the securities.
    assert_equal [ [ "cash", 1500, 42.86 ], [ stock.id, 1200, 34.29 ], [ bond.id, 800, 22.86 ] ], figures.("security")
    assert_equal [ [ "liquidity", 1500, 42.86 ], [ "equity", 1200, 34.29 ], [ "fixed_income", 800, 22.86 ] ], figures.("asset_class")
    assert_equal [ [ "unclassified", 2300, 65.71 ], [ "Technology", 1200, 34.29 ] ], figures.("sector")
    assert_equal [ [ first.id, 3000, 85.71 ], [ second.id, 500, 14.29 ] ], figures.("account")
    assert_equal [ [ "standard", 2000, 57.14 ], [ "cash", 1500, 42.86 ] ], figures.("kind")
    assert_equal [ [ "USD", 3500, 100.0 ] ], figures.("currency")
    assert_equal [ [ "STK646", 34.29 ], [ "BND646", 22.86 ] ], @statement.top_holdings.map { |h| [ h.ticker, h.weight.to_f ] }
    assert_every_grouping_and_level_sums_to 3500
  end

  # A stale zero balance beside real holdings: the account shows its holdings
  # rather than dropping out of the account grouping, and there is no cash.
  test "a stale zero balance keeps the account in the account grouping" do
    account = create_investment_account(balance: 0, cash_balance: 0)
    stock = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
    Holding.create!(account: account, security: stock, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    assert_equal [ [ account.id.to_s, 1000 ] ], @statement.allocation_by("account").map { |s| [ s.id, s.amount.amount ] }
    assert_nil @statement.allocation_by("kind").find { |s| s.id == "cash" }
    assert_nil @statement.allocation_by("security").find { |s| s.id == "cash" }
    assert_every_grouping_and_level_sums_to 1000
  end

  # The mixed case again: a security's weight is its share of T, in
  # top_holdings and in the allocation alike -- 1,000 of 2,500 is 40%.
  test "top_holdings and allocation share the denominator in the mixed case" do
    first, = margin_case_accounts

    top = @statement.top_holdings.find { |h| h.ticker == first.ticker }
    allocated = @statement.allocation_by("security").find { |s| s.id == first.id }

    assert_in_delta 40.0, top.weight, 0.001
    assert_equal top.weight, allocated.weight
  end

  # Each grouping must answer from its own column. One security with all four
  # columns set, and a different value in each, so a grouping that is missing
  # (and returns []) or that reads another grouping's column fails here.
  test "every classification grouping is reachable through allocation_by" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    security = create_classified_security(asset_class: "equity", asset_sub_class: "stock",
                                          sector: "Technology", region: "north_america")
    Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    expected = { "asset_class" => "equity", "asset_sub_class" => "stock", "sector" => "Technology", "region" => "north_america" }
    assert_empty expected.keys - InvestmentStatement::ALLOCATION_GROUPINGS

    expected.each do |grouping, bucket|
      assert_equal [ bucket ], @statement.allocation_by(grouping).map(&:id), "#{grouping} did not group by its own column"
    end
  end

  test "allocation_by groups the portfolio by account, currency and kind with weights summing to 100" do
    usd = create_investment_account(balance: 3000, cash_balance: 1000, currency: "USD")
    eur = create_investment_account(balance: 2000, cash_balance: -50, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)
    stock = Security.create!(ticker: "AAPL", name: "Apple")
    coin = Security.create!(ticker: "BTCUSD", name: "Bitcoin", exchange_operating_mic: Provider::BinancePublic::BINANCE_MIC)
    cash_security = Security.cash_for(eur)

    Holding.create!(account: usd, security: stock, date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD")
    Holding.create!(account: usd, security: coin, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")
    Holding.create!(account: eur, security: stock, date: Date.current, qty: 5, price: 200, amount: 1000, currency: "EUR")
    Holding.create!(account: eur, security: cash_security, date: Date.current, qty: 500, price: 1, amount: 500, currency: "EUR")

    by_account = @statement.allocation_by(:account)
    assert_equal [ usd.id, eur.id ].map(&:to_s), by_account.map(&:id)
    assert_equal Money.new(3000, "USD"), by_account.first.amount
    assert_in_delta 100.0, by_account.sum(&:weight), 0.01

    by_currency = @statement.allocation_by("currency")
    # Account cash is balance less holdings, not cash_balance: the EUR account's
    # 2,000 balance less its 1,500 of holdings is 500 EUR of cash, whatever its
    # cash_balance of -50 says. USD: 1000 + 1000 holdings + 1000 cash = 3000;
    # EUR: (1000 + 500 + 500) * 1.1 = 2200.
    assert_equal %w[USD EUR], by_currency.map(&:id)
    assert_equal Money.new(3000, "USD"), by_currency.first.amount
    assert_in_delta 2200, by_currency.last.amount.amount, 0.001
    assert_in_delta 100.0, by_currency.sum(&:weight), 0.01

    by_kind = @statement.allocation_by(:kind).index_by(&:id)
    # standard: 1000 + 1100; cash: 1000 USD account cash + 550 EUR cash
    # security + 550 EUR account cash; crypto: 1000
    assert_equal %w[cash crypto standard], by_kind.keys.sort
    assert_in_delta 2100, by_kind["standard"].amount.amount, 0.001
    assert_in_delta 2100, by_kind["cash"].amount.amount, 0.001
    assert_in_delta 1000, by_kind["crypto"].amount.amount, 0.001
    assert_in_delta 100.0, by_kind.values.sum(&:weight), 0.01
  end

  # The position groupings cut one portfolio three ways, so each must add up to
  # the same money as the classification groupings. The shape they could
  # disagree on: one security in two accounts and two currencies, account cash
  # in both currencies, a negative cash account, a cash security and a coin.
  # Cash goes where each grouping files it: inside its account, under its
  # account's currency, and under the cash kind.
  test "account, currency and kind each sum to the portfolio, with cash where each files it" do
    usd = create_investment_account(balance: 2500, cash_balance: 500, currency: "USD")
    eur = create_investment_account(balance: 1200, cash_balance: 200, currency: "EUR")
    create_investment_account(balance: 0, cash_balance: -100, currency: "USD")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)
    stock = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
    coin = Security.create!(ticker: "BTCUSD", name: "Bitcoin", exchange_operating_mic: Provider::BinancePublic::BINANCE_MIC)
    euro_cash = Security.cash_for(eur)
    Holding.create!(account: usd, security: stock, date: Date.current, qty: 1, price: 1500, amount: 1500, currency: "USD")
    Holding.create!(account: usd, security: coin, date: Date.current, qty: 1, price: 500, amount: 500, currency: "USD")
    Holding.create!(account: eur, security: stock, date: Date.current, qty: 1, price: 800, amount: 800, currency: "EUR")
    Holding.create!(account: eur, security: euro_cash, date: Date.current, qty: 200, price: 1, amount: 200, currency: "EUR")

    assert_equal %w[security asset_class asset_sub_class sector region account currency kind], InvestmentStatement::ALLOCATION_GROUPINGS

    figures = ->(by) { @statement.allocation_by(by).map { |s| [ s.id, s.amount.amount.to_f.round(2) ] } }

    # Each account at its balance: USD 1500 + 500 + 500 cash; EUR (800 + 200 + 200) * 1.1.
    assert_equal [ [ usd.id.to_s, 2500.0 ], [ eur.id.to_s, 1320.0 ] ], figures.call("account")
    # The two-account stock splits by the currency each position is priced in;
    # each account's cash joins its own currency, and the negative one is left out.
    assert_equal [ [ "USD", 2500.0 ], [ "EUR", 1320.0 ] ], figures.call("currency")
    # The two-account stock is one standard figure (1500 + 880); cash is the euro
    # cash security (220) plus both accounts' positive cash (500 + 220).
    assert_equal [ [ "standard", 2380.0 ], [ "cash", 940.0 ], [ "crypto", 500.0 ] ], figures.call("kind")

    portfolio = @statement.allocation_by("asset_class").sum { |s| s.amount.amount }
    assert_in_delta 3820, portfolio, 0.001, "precondition: the classification grouping measures the whole portfolio"
    assert_in_delta @statement.portfolio_value, portfolio, 0.001

    %w[security account currency kind].each do |by|
      segments = @statement.allocation_by(by)
      assert_in_delta portfolio, segments.sum { |s| s.amount.amount }, 0.001, "#{by} did not add up to the portfolio"
      assert_in_delta 100.0, segments.sum(&:weight), 0.01, "#{by} weights must sum to 100"
      assert_empty @statement.allocation_children(by, segments.first.id), "#{by} invented a child level"
    end
  end

  # The currency grouping is the currency a position is priced in, not the
  # currency of the account holding it; account cash is the account's currency.
  # Only a provider's import keeps a row priced in another currency current, so
  # the account is provider-linked.
  test "a position priced in another currency than its account groups under its own currency" do
    account = create_investment_account(balance: 1600, cash_balance: 500, currency: "USD")
    item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    provider = AccountProvider.create!(account: account, provider: item.coinstats_accounts.create!(name: "Brokerage", currency: "USD"))
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.1)
    asml = create_classified_security(ticker: "ASML1")
    Holding.create!(account: account, security: asml, date: Date.current, qty: 2, price: 500, amount: 1000, currency: "EUR",
                    account_provider: provider)

    assert_equal [ [ "EUR", 1100.0 ], [ "USD", 500.0 ] ],
                 @statement.allocation_by("currency").map { |s| [ s.id, s.amount.amount.to_f.round(2) ] }
  end

  # Same per-row rule as the classification ladder: a negative amount is corrupt
  # data (upsert_all skips Holding's validations) and must not net against a good
  # row before the grouping sums.
  test "a corrupt negative holding nets into neither the currency nor the kind grouping" do
    account = create_investment_account(balance: 1000, cash_balance: 0)
    good = create_classified_security(ticker: "POS2")
    bad = create_classified_security(ticker: "NEG2")
    Holding.create!(account: account, security: good, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")
    corrupt = Holding.create!(account: account, security: bad, date: Date.current, qty: 1, price: 500, amount: 500, currency: "USD")
    corrupt.update_columns(amount: -500)

    assert_equal [ [ "USD", 1000 ] ], @statement.allocation_by("currency").map { |s| [ s.id, s.amount.amount.to_i ] }
    assert_equal [ [ "standard", 1000 ] ], @statement.allocation_by("kind").map { |s| [ s.id, s.amount.amount.to_i ] }
  end

  # The security grouping is #allocation as segments: one per security, keyed
  # by its id, and the cash row keyed `cash`.
  test "allocation_by security is the allocation roll-up, cash row included" do
    account = create_investment_account(balance: 1500, cash_balance: 500)
    security = create_classified_security(name: "Held", asset_class: "equity")
    Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    segments = @statement.allocation_by("security")

    assert_equal [ [ security.id, "Held", 1000, BigDecimal("66.67") ], [ "cash", I18n.t("models.investment_statement.cash"), 500, BigDecimal("33.33") ] ],
                 segments.map { |s| [ s.id, s.name, s.amount.amount.to_i, s.weight ] }
  end

  # Segments are sorted largest first in every grouping, so cash larger than a
  # holding ranks above it here as it does under kind or account. #allocation
  # itself still lists cash last.
  test "the security grouping ranks the cash row by size" do
    account = create_investment_account(balance: 4000, cash_balance: 3000)
    security = create_classified_security(name: "Held", asset_class: "equity")
    Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    assert_equal [ security.id, "cash" ], @statement.allocation.map { |row| row.cash? ? "cash" : row.security.id }, "precondition: allocation lists cash last"
    assert_equal [ [ "cash", 3000 ], [ security.id, 1000 ] ],
                 @statement.allocation_by("security").map { |s| [ s.id, s.amount.amount.to_i ] }
  end

  # A segment carries no trend, so building one must not pay for the cost-basis
  # lookups behind it.
  test "the security grouping computes no trends" do
    account = create_investment_account(balance: 1500, cash_balance: 500)
    security = create_classified_security(asset_class: "equity")
    Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")

    Holding.any_instance.expects(:trend).never

    assert_equal [ security.id, "cash" ], @statement.allocation_by("security").map(&:id)
  end

  # A grouping name comes from a query string, and a request without one shows
  # the default, so anything that is not a grouping is the security roll-up
  # rather than an error.
  test "an unknown or missing grouping is the security roll-up" do
    account = create_investment_account(balance: 1500, cash_balance: 500)
    security = create_classified_security(asset_class: "equity")
    Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")
    by_security = @statement.allocation_by("security")
    assert_not_equal by_security.map(&:id), @statement.allocation_by("asset_class").map(&:id), "precondition: the groupings differ"

    [ "nonsense", nil, "" ].each do |by|
      assert_equal by_security, @statement.allocation_by(by), "#{by.inspect} did not fall back to the security roll-up"
    end
    assert_equal "cash", by_security.last.id
  end

  test "previous_holdings loads the prior snapshot of every holding in one query" do
    ira = create_investment_account(balance: 5000)
    taxable = create_investment_account(balance: 3000)
    aapl = Security.create!(ticker: "AAPL", name: "Apple")
    msft = Security.create!(ticker: "MSFT", name: "Microsoft")

    [ [ ira, aapl, 10 ], [ ira, msft, 5 ], [ taxable, aapl, 4 ] ].each do |account, security, qty|
      Holding.create!(account: account, security: security, date: 2.days.ago.to_date, qty: qty, price: 100, amount: qty * 100, currency: "USD")
      Holding.create!(account: account, security: security, date: 1.day.ago.to_date, qty: qty, price: 110, amount: qty * 110, currency: "USD")
      Holding.create!(account: account, security: security, date: Date.current, qty: qty, price: 120, amount: qty * 120, currency: "USD")
    end
    # A holding with no prior snapshot has no day change.
    only_today = Security.create!(ticker: "NEW", name: "New")
    Holding.create!(account: taxable, security: only_today, date: Date.current, qty: 1, price: 50, amount: 50, currency: "USD")

    @statement.current_holdings.to_a
    queries = capture_sql_queries { @statement.previous_holdings; @statement.day_change }
    holdings_queries = queries.grep(/FROM "?holdings"?\b/)

    assert_equal 1, holdings_queries.size, "previous snapshots must come from one query, not one per holding"

    previous = @statement.previous_holdings
    current = @statement.current_holdings.index_by { |holding| [ holding.account_id, holding.security_id ] }
    assert_equal 3, previous.size
    assert_equal 1.day.ago.to_date, previous[current[[ ira.id, aapl.id ]].id].date
    assert_nil previous[current[[ taxable.id, only_today.id ]].id]

    # Same answer as the per-holding lookup, summed in family currency:
    # today 19 * 120 = 2280 vs yesterday 19 * 110 = 2090.
    day_change = @statement.day_change
    assert_equal Money.new(2280, "USD"), day_change.current
    assert_equal Money.new(2090, "USD"), day_change.previous
    per_holding = @statement.current_holdings.filter_map { |h| h.day_change }
    assert_equal per_holding.sum { |t| t.current.amount }, day_change.current.amount
  end

  test "holdings_table_rows measures a row's return over the positions whose cost basis is known" do
    ira = create_investment_account(balance: 5000, cash_balance: 500)
    taxable = create_investment_account(balance: 3000)
    aapl = Security.create!(ticker: "AAPL", name: "Apple")
    msft = Security.create!(ticker: "MSFT", name: "Microsoft")

    Holding.create!(account: ira, security: aapl, date: 1.day.ago.to_date, qty: 10, price: 190, amount: 1900, currency: "USD", cost_basis: 150, cost_basis_locked: true)
    Holding.create!(account: ira, security: aapl, date: Date.current, qty: 10, price: 200, amount: 2000, currency: "USD", cost_basis: 150, cost_basis_locked: true)
    # No stored basis and no trades in the second account, so Holding#avg_cost
    # is nil there and that position is outside the row's return.
    Holding.create!(account: taxable, security: aapl, date: Date.current, qty: 5, price: 200, amount: 1000, currency: "USD")
    Holding.create!(account: ira, security: msft, date: Date.current, qty: 4, price: 500, amount: 2000, currency: "USD", cost_basis: 400, cost_basis_locked: true)

    rows = @statement.holdings_table_rows

    assert_equal %w[AAPL MSFT], rows.map(&:ticker)
    aapl_row, msft_row = rows

    assert_equal 2, aapl_row.accounts_count
    assert_equal 15, aapl_row.qty
    assert_equal Money.new(3000, "USD"), aapl_row.amount_money
    assert aapl_row.missing_cost_basis, "one position has no known basis, so the row still warns"
    # Partial credit, the rule unrealized_gains and combined_holding_trend
    # already use: cost and return cover the 10 shares whose basis is known
    # (2000 now against 1500 cost), not the 5 that have none.
    assert_equal Money.new(150, "USD"), aapl_row.avg_cost
    assert_equal Money.new(2000, "USD"), aapl_row.unrealized.current
    assert_equal Money.new(1500, "USD"), aapl_row.unrealized.previous
    assert_equal Money.new(500, "USD"), aapl_row.unrealized.value
    # Day change from the one position with a prior snapshot: 2000 vs 1900.
    assert_equal Money.new(100, "USD"), aapl_row.day_change.value

    assert_not msft_row.missing_cost_basis
    assert_equal Money.new(400, "USD"), msft_row.avg_cost
    assert_equal Money.new(400, "USD"), msft_row.unrealized.value
    assert_nil msft_row.day_change
    # Weights use the same denominator as top_holdings: max(8000, 5000).
    assert_in_delta 37.5, aapl_row.weight, 0.01
    assert_in_delta 25.0, msft_row.weight, 0.01
  end

  test "holdings_table_rows sorts by a whitelisted key and puts rows without the figure last" do
    account = create_investment_account(balance: 6000)
    with_basis = Security.create!(ticker: "BBB", name: "Beta")
    without_basis = Security.create!(ticker: "AAA", name: "Alpha")
    big = Security.create!(ticker: "CCC", name: "Gamma")

    Holding.create!(account: account, security: with_basis, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD", cost_basis: 800, cost_basis_locked: true)
    Holding.create!(account: account, security: without_basis, date: Date.current, qty: 1, price: 2000, amount: 2000, currency: "USD")
    Holding.create!(account: account, security: big, date: Date.current, qty: 1, price: 3000, amount: 3000, currency: "USD", cost_basis: 3500, cost_basis_locked: true)

    assert_equal %w[CCC AAA BBB], @statement.holdings_table_rows.map(&:ticker), "default is value desc"
    assert_equal %w[BBB AAA CCC], @statement.holdings_table_rows(sort: "value", dir: "asc").map(&:ticker)
    assert_equal %w[AAA BBB CCC], @statement.holdings_table_rows(sort: "name", dir: "asc").map(&:ticker)
    assert_equal %w[CCC BBB AAA], @statement.holdings_table_rows(sort: "name", dir: "desc").map(&:ticker)
    # Return: BBB +200, CCC -500, AAA unknown and therefore last both ways.
    assert_equal %w[BBB CCC AAA], @statement.holdings_table_rows(sort: "return", dir: "desc").map(&:ticker)
    assert_equal %w[CCC BBB AAA], @statement.holdings_table_rows(sort: "return", dir: "asc").map(&:ticker)
    assert_equal %w[CCC AAA BBB], @statement.holdings_table_rows(sort: "drop table", dir: "sideways").map(&:ticker), "unknown keys fall back to the default"
    assert_equal %w[BBB AAA CCC], @statement.holdings_table_rows(sort: "drop table", dir: "asc").map(&:ticker), "an unknown sort keeps a valid dir"
    assert_equal %w[CCC BBB AAA], @statement.holdings_table_rows(sort: "name", dir: "sideways").map(&:ticker), "an unknown dir keeps a valid sort"
  end

  test "holdings_table_rows lists a position with no exchange rate, without a family value or weight" do
    ExchangeRate.stubs(:provider).returns(nil)
    usd = create_investment_account(balance: 1000, currency: "USD")
    gbp = create_investment_account(balance: 500, currency: "GBP")
    aapl = Security.create!(ticker: "AAPL", name: "Apple")
    vod = Security.create!(ticker: "VOD", name: "Vodafone")
    short = Security.create!(ticker: "SHRT", name: "Short")
    Holding.create!(account: usd, security: aapl, date: Date.current, qty: 5, price: 200, amount: 1000, currency: "USD")
    Holding.create!(account: gbp, security: vod, date: Date.current, qty: 10, price: 50, amount: 500, currency: "GBP", cost_basis: 40, cost_basis_locked: true)
    Holding.create!(account: gbp, security: vod, date: 1.day.ago.to_date, qty: 10, price: 45, amount: 450, currency: "GBP")
    Holding.new(account: gbp, security: short, date: Date.current, qty: 2, price: 50, amount: -100, currency: "GBP").save!(validate: false)

    rows = @statement.holdings_table_rows

    assert_equal [ [ "AAPL", 1000, 100.0 ], [ "VOD", nil, nil ] ], rows.map { |r| [ r.ticker, r.amount&.amount, r.weight ] },
      "the position is listed, left out of the denominator, and the negative row stays out"
    vod_row = rows.last
    assert_equal [ 10, Money.new(40, "GBP"), nil, nil, 1, false ],
      [ vod_row.qty, vod_row.avg_cost, vod_row.unrealized, vod_row.day_change, vod_row.unvalued_positions, vod_row.missing_cost_basis ],
      "the cost is still known, in the position's own currency"
    %w[value weight].each do |sort|
      assert_equal %w[AAPL VOD], @statement.holdings_table_rows(sort: sort, dir: "asc").map(&:ticker), "#{sort}: the row without one goes last"
    end
    assert_equal %w[AAPL], @statement.top_holdings(limit: 1).map(&:ticker), "ranked after every valued position"
  end

  # AAPL is held in USD and in an unrated GBP account. Valued at its USD
  # position, it weighs the same as MSFT.
  test "a security held partly in a currency with no rate is valued at its rated positions" do
    ExchangeRate.stubs(:provider).returns(nil)
    usd = create_investment_account(balance: 2000, currency: "USD")
    gbp = create_investment_account(balance: 500, currency: "GBP")
    aapl = Security.create!(ticker: "AAPL", name: "Apple")
    msft = Security.create!(ticker: "MSFT", name: "Microsoft")
    Holding.create!(account: usd, security: aapl, date: Date.current, qty: 5, price: 200, amount: 1000, currency: "USD", cost_basis: 100, cost_basis_locked: true)
    Holding.create!(account: usd, security: msft, date: Date.current, qty: 5, price: 200, amount: 1000, currency: "USD")
    Holding.create!(account: gbp, security: aapl, date: Date.current, qty: 5, price: 100, amount: 500, currency: "GBP", cost_basis: 80, cost_basis_locked: true)

    assert_equal [ [ "AAPL", 1000, 50.0, 1 ], [ "MSFT", 1000, 50.0, 0 ] ],
      @statement.top_holdings.map { |h| [ h.ticker, h.amount.amount, h.weight, h.unvalued_positions ] }.sort
    row = @statement.holdings_table_rows.find { |r| r.ticker == "AAPL" }
    assert_equal [ 1, 10, nil, false, 1000, 500 ],
      [ row.unvalued_positions, row.qty, row.avg_cost, row.missing_cost_basis, row.unrealized.current.amount, row.unrealized.previous.amount ],
      "the costs are in two currencies that do not convert, so no average; the return covers the USD position"
  end

  # A zero amount on a held position is usually a missing price.
  test "a position with no value is left out of the return, here and in the same security elsewhere" do
    a = create_investment_account(balance: 0, currency: "USD")
    b = create_investment_account(balance: 1000, currency: "USD")
    aapl = Security.create!(ticker: "AAPL", name: "Apple")
    zero = Security.create!(ticker: "ZERO", name: "Unpriced")
    Holding.create!(account: a, security: aapl, date: Date.current, qty: 10, price: 0, amount: 0, currency: "USD", cost_basis: 100, cost_basis_locked: true)
    Holding.create!(account: b, security: aapl, date: Date.current, qty: 5, price: 200, amount: 1000, currency: "USD", cost_basis: 150, cost_basis_locked: true)
    Holding.create!(account: a, security: zero, date: Date.current, qty: 10, price: 0, amount: 0, currency: "USD", cost_basis: 100, cost_basis_locked: true)

    rows = @statement.holdings_table_rows.to_h { |r| [ r.ticker, r ] }
    assert_equal [ 1000, 750 ], [ rows["AAPL"].unrealized.current.amount, rows["AAPL"].unrealized.previous.amount ]
    assert_nil rows["ZERO"].unrealized
    trends = @statement.top_holdings.to_h { |h| [ h.ticker, h.trend ] }
    assert_equal [ 1000, 750 ], [ trends["AAPL"].current.amount, trends["AAPL"].previous.amount ]
    assert_nil trends["ZERO"]
  end

  test "a corrupt negative row with no rate leaves its account's cash" do
    ExchangeRate.stubs(:provider).returns(nil)
    account = create_investment_account(balance: 1500, currency: "USD")
    provider = synced_provider_for(account)
    Holding.create!(account: account, account_provider: provider, security: Security.create!(ticker: "AAPL", name: "Apple"), date: Date.current, qty: 5, price: 200, amount: 1000, currency: "USD")
    Holding.new(account: account, account_provider: provider, security: Security.create!(ticker: "BAD", name: "Bad"), date: Date.current, qty: 1, price: -5, amount: -5, currency: "GBP").save!(validate: false)

    assert_equal [ [ "AAPL", 1000 ], [ "CASH", 500 ] ], @statement.allocation.map { |h| [ h.ticker, h.amount.amount ] }
  end

  test "a day change is partial only against the positions that have a price" do
    ExchangeRate.stubs(:provider).returns(nil)
    usd = create_investment_account(balance: 1000, currency: "USD")
    gbp = create_investment_account(balance: 500, currency: "GBP")
    aapl = Security.create!(ticker: "AAPL", name: "Apple")
    Holding.create!(account: usd, security: aapl, date: 1.day.ago.to_date, qty: 5, price: 190, amount: 950, currency: "USD")
    Holding.create!(account: usd, security: aapl, date: Date.current, qty: 5, price: 200, amount: 1000, currency: "USD")
    Holding.create!(account: gbp, security: aapl, date: Date.current, qty: 5, price: 100, amount: 500, currency: "GBP")

    row = @statement.holdings_table_rows.first
    assert_equal 1, row.day_change_positions
    assert_not row.day_change_partial?
  end

  # A USD account's balance holds a GBP position with no rate. Its residual
  # would list that position again as cash beside its own unvalued row.
  test "an account holding a position with no rate has no cash row" do
    ExchangeRate.stubs(:provider).returns(nil)
    account = create_investment_account(balance: 1500, currency: "USD")
    provider = synced_provider_for(account)
    Holding.create!(account: account, account_provider: provider, security: Security.create!(ticker: "AAPL", name: "Apple"), date: Date.current, qty: 5, price: 200, amount: 1000, currency: "USD")
    Holding.create!(account: account, account_provider: provider, security: Security.create!(ticker: "VOD", name: "Vodafone"), date: Date.current, qty: 10, price: 50, amount: 500, currency: "GBP")

    assert_equal [ [ "AAPL", 1000, 100.0 ], [ "VOD", nil, nil ] ],
      @statement.allocation.map { |h| [ h.ticker, h.amount&.amount, h.weight ] }
  end

  test "every allocation grouping and the drill-down sum to the same total when a rate is missing" do
    ExchangeRate.stubs(:provider).returns(nil)
    aapl = Security.create!(ticker: "AAPL", name: "Apple")
    synced = create_investment_account(balance: 1500, currency: "USD")
    provider = synced_provider_for(synced)
    Holding.create!(account: synced, account_provider: provider, security: aapl, date: Date.current, qty: 5, price: 200, amount: 1000, currency: "USD")
    Holding.create!(account: synced, account_provider: provider, security: Security.create!(ticker: "VOD", name: "Vodafone"), date: Date.current, qty: 10, price: 50, amount: 500, currency: "GBP")
    manual = create_investment_account(balance: 800, currency: "USD")
    Holding.create!(account: manual, security: Security.create!(ticker: "MSFT", name: "Microsoft"), date: Date.current, qty: 5, price: 100, amount: 500, currency: "USD")
    gbp = create_investment_account(balance: 200, currency: "GBP")
    Holding.create!(account: gbp, security: aapl, date: Date.current, qty: 2, price: 100, amount: 200, currency: "GBP")

    # AAPL's USD position, MSFT, and the manual account's 300 of cash.
    expected = 1800
    InvestmentStatement::ALLOCATION_GROUPINGS.each do |by|
      assert_equal expected, @statement.allocation_by(by).sum { |s| s.amount.amount }, by
    end
    assert_equal expected, @statement.allocation.sum { |h| h.amount&.amount.to_d }
    @statement.allocation_by("asset_class").each do |segment|
      assert_equal segment.amount.amount, @statement.allocation_children("asset_class", segment.id).sum { |s| s.amount.amount }, segment.id
    end
  end

  test "holdings_table_rows lists a position with a quantity and no value" do
    account = create_investment_account(balance: 100, currency: "USD")
    security = Security.create!(ticker: "ZERO", name: "Worthless")
    Holding.create!(account: account, security: security, date: Date.current, qty: 10, price: 0, amount: 0, currency: "USD")

    assert_equal [ [ "ZERO", 0, 0.0 ] ], @statement.holdings_table_rows.map { |r| [ r.ticker, r.amount.amount, r.weight ] }

    account.update!(balance: 0)
    assert_equal [ [ "ZERO", 0, nil ] ], InvestmentStatement.new(@family, user: nil).holdings_table_rows.map { |r| [ r.ticker, r.amount.amount, r.weight ] },
      "with nothing to weigh it against it has no weight"
  end

  test "top_holdings and allocation list a family's only position when it has no exchange rate" do
    ExchangeRate.stubs(:provider).returns(nil)
    account = create_investment_account(balance: 500, currency: "GBP")
    vod = Security.create!(ticker: "VOD", name: "Vodafone")
    Holding.create!(account: account, security: vod, date: Date.current, qty: 10, price: 50, amount: 500, currency: "GBP", cost_basis: 40, cost_basis_locked: true)

    expected = [ [ "VOD", nil, nil, nil ] ]
    assert_equal expected, @statement.top_holdings.map { |h| [ h.ticker, h.amount, h.weight, h.trend ] }
    assert_equal expected, @statement.allocation.map { |h| [ h.ticker, h.amount, h.weight, h.trend ] }
  end

  test "a position with no exchange rate stays out of the allocation segments" do
    ExchangeRate.stubs(:provider).returns(nil)
    usd = create_investment_account(balance: 1000, currency: "USD")
    gbp = create_investment_account(balance: 500, currency: "GBP")
    Holding.create!(account: usd, security: Security.create!(ticker: "AAPL", name: "Apple"), date: Date.current, qty: 5, price: 200, amount: 1000, currency: "USD")
    Holding.create!(account: gbp, security: Security.create!(ticker: "VOD", name: "Vodafone"), date: Date.current, qty: 10, price: 50, amount: 500, currency: "GBP")

    assert_equal [ [ "Apple", 100.0 ] ], @statement.allocation_by(:security).map { |s| [ s.name, s.weight ] }
    assert_equal [ [ "USD", 100.0 ] ], @statement.allocation_by(:currency).map { |s| [ s.name, s.weight ] }
  end

  # Weight is value over one total, rounded to two places, so two values that
  # round to the same weight still sort by value.
  test "holdings_table_rows sorts by weight in value order when weights round equal" do
    account = create_investment_account(balance: 10_000_000)
    smaller = Security.create!(ticker: "AAA", name: "Alpha")
    larger = Security.create!(ticker: "ZZZ", name: "Zeta")
    Holding.create!(account: account, security: smaller, date: Date.current, qty: 1, price: 1000.10, amount: 1000.10, currency: "USD")
    Holding.create!(account: account, security: larger, date: Date.current, qty: 1, price: 1000.40, amount: 1000.40, currency: "USD")

    rows = @statement.holdings_table_rows(sort: "weight", dir: "desc")

    assert_equal 1, rows.map(&:weight).uniq.size, "precondition: the weights round to the same figure"
    # Zeta, the larger value, has the later name, so a name tiebreak would put
    # it last when descending and first when ascending: value decides both.
    assert_equal %w[ZZZ AAA], rows.map(&:ticker)
    assert_equal %w[AAA ZZZ], @statement.holdings_table_rows(sort: "weight", dir: "asc").map(&:ticker)
  end

  # Names sort with accents and case set aside, so an accented name sits with
  # its letter, in the Security column and in the tiebreak.
  test "holdings_table_rows sorts an accented name with its letter" do
    account = create_investment_account(balance: 10_000)
    { "ZEB" => "Zebra Corp", "EPA" => "Épargne Fund", "APL" => "apple Inc" }.each do |ticker, name|
      security = Security.create!(ticker: ticker, name: name)
      Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 100, amount: 100, currency: "USD")
    end

    assert_equal %w[APL EPA ZEB], @statement.holdings_table_rows(sort: "name", dir: "asc").map(&:ticker)
    assert_equal %w[APL EPA ZEB], @statement.holdings_table_rows(sort: "value", dir: "desc").map(&:ticker), "equal values tie by name"
  end

  # A row's positions are listed largest first, in the family's currency.
  test "holdings_table_rows lists a row's positions by value, largest first" do
    first = create_investment_account(balance: 10_000)
    second = create_investment_account(balance: 10_000)
    security = Security.create!(ticker: "SPLIT", name: "Held twice")
    # The larger position by value holds fewer units, so ordering by quantity
    # would list it second.
    small = Holding.create!(account: first, security: security, date: Date.current, qty: 5, price: 20, amount: 100, currency: "USD")
    large = Holding.create!(account: second, security: security, date: Date.current, qty: 2, price: 250, amount: 500, currency: "USD")
    # A euro position: 400 is the smallest raw amount, but 800 in the family's
    # dollars, so ordering by raw amount would list it last.
    third = create_investment_account(balance: 10_000, currency: "EUR")
    euro = Holding.create!(account: third, security: security, date: Date.current, qty: 4, price: 100, amount: 400, currency: "EUR")
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 2)

    [ [ small, euro, large ], [ large, euro, small ] ].each do |order|
      statement = InvestmentStatement.new(@family, user: nil)
      statement.stubs(:holdings_with_avg_costs).returns(order)
      row = statement.holdings_table_rows.find { |r| r.security == security }
      assert_equal [ euro.id, large.id, small.id ], row.positions.map(&:id)
    end
  end

  test "holdings_table_rows issues no query per holding" do
    account = create_investment_account(balance: 10_000)
    5.times do |i|
      security = Security.create!(ticker: "S#{i}", name: "Security #{i}")
      Holding.create!(account: account, security: security, date: 1.day.ago.to_date, qty: 1, price: 90, amount: 90, currency: "USD")
      Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 100, amount: 100, currency: "USD", cost_basis: 80)
    end
    @statement.current_holdings.to_a

    queries = capture_sql_queries { @statement.holdings_table_rows(sort: "day_change", dir: "desc") }

    assert_equal 1, queries.grep(/FROM "?holdings"?\b/).size, "only the previous-snapshot query may run"
    assert_empty queries.grep(/FROM "trades"|FROM "security_prices"/), "no cost-basis fallback or price lookups per row"
  end

  # Positions with no stored basis take their cost from the trade history,
  # which the table reads for every holding in one query rather than two per
  # row (Holding.preload_avg_costs).
  test "holdings_table_rows reads the trade-history cost of every holding in one query" do
    account = create_investment_account(balance: 10_000)
    3.times do |i|
      security = Security.create!(ticker: "T#{i}", name: "Traded #{i}")
      Holding.create!(account: account, security: security, date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD")
      create_trade_for(account: account, security: security, qty: 10, price: 60 + i * 10, date: 1.day.ago.to_date)
    end
    @statement.current_holdings.to_a

    rows = nil
    queries = Holding.uncached { capture_sql_queries { rows = @statement.holdings_table_rows } }

    assert_equal 1, queries.grep(/FROM "trades"|JOIN trades/).size, "one batched cost query, not two per holding"
    assert_equal({ "T0" => 60, "T1" => 70, "T2" => 80 }, rows.to_h { |row| [ row.ticker, row.avg_cost.amount.to_i ] })
    assert rows.none?(&:missing_cost_basis)
  end

  # The dashboard and the report read unrealized_gains_trend before
  # top_holdings on one statement, so the gains read the trade-history cost
  # the same batched way, and top_holdings reuses it.
  test "unrealized gains read the trade-history cost of every holding in one query" do
    account = create_investment_account(balance: 10_000)
    3.times do |i|
      security = Security.create!(ticker: "G#{i}", name: "Gain #{i}")
      Holding.create!(account: account, security: security, date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD")
      create_trade_for(account: account, security: security, qty: 10, price: 60 + i * 10, date: 1.day.ago.to_date)
    end
    cost_queries = ->(statement, &read) do
      statement.current_holdings.to_a
      Holding.uncached { capture_sql_queries { read.call(statement) } }.grep(/FROM "trades"|JOIN trades/).size
    end

    counts = %i[unrealized_gains unrealized_gains_trend].to_h do |method|
      [ method, cost_queries.call(InvestmentStatement.new(@family, user: nil)) { |s| s.public_send(method) } ]
    end
    assert_equal({ unrealized_gains: 1, unrealized_gains_trend: 1 }, counts)

    trend = nil
    statement = InvestmentStatement.new(@family, user: nil)
    dashboard = cost_queries.call(statement) { |s| trend = s.unrealized_gains_trend; s.top_holdings(limit: 5) }
    assert_equal 1, dashboard, "top_holdings must reuse the cost the gains read"

    # 3000 held at a cost of 600 + 700 + 800
    assert_equal Money.new(3000), trend.current
    assert_equal Money.new(2100), trend.previous
    assert_in_delta 900, statement.unrealized_gains, 0.001
  end

  # The Value column sums every position, so a Day change built from only the
  # positions with a previous snapshot says so, with how many it covers.
  test "holdings_table_rows marks a day change that covers only some positions" do
    security = Security.create!(ticker: "HALF", name: "Half covered")
    with_snapshot = create_investment_account(balance: 1_000)
    without_snapshot = create_investment_account(balance: 1_000)
    Holding.create!(account: with_snapshot, security: security, date: 1.day.ago.to_date, qty: 1, price: 100, amount: 100, currency: "USD")
    Holding.create!(account: with_snapshot, security: security, date: Date.current, qty: 1, price: 120, amount: 120, currency: "USD")
    Holding.create!(account: without_snapshot, security: security, date: Date.current, qty: 9, price: 100, amount: 900, currency: "USD")

    row = @statement.holdings_table_rows.find { |r| r.ticker == "HALF" }

    assert_equal Money.new(20, "USD"), row.day_change.value
    assert_equal [ 1, 2 ], [ row.day_change_positions, row.positions.size ]
    assert row.day_change_partial?

    Holding.create!(account: without_snapshot, security: security, date: 1.day.ago.to_date, qty: 9, price: 100, amount: 900, currency: "USD")
    full = InvestmentStatement.new(@family, user: nil).holdings_table_rows.find { |r| r.ticker == "HALF" }
    assert_not full.day_change_partial?, "every position has a snapshot"
  end

  # A provider can report one security in two currencies in the same account on
  # the same day, and both rows are current. Each compares against its own
  # currency's previous snapshot, as Holding#day_change does, and the portfolio
  # day change counts both. Read through the real current_holdings, not a stub,
  # so a selection that kept one row per account and security would fail here.
  test "a security held in two currencies in one account keeps a day change per currency" do
    account = create_investment_account(balance: 10_000)
    coinstats_item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    provider = AccountProvider.create!(account: account, provider: coinstats_item.coinstats_accounts.create!(name: "Brokerage", currency: "USD"))
    security = Security.create!(ticker: "DUAL", name: "Dual listed")
    ExchangeRate.create!(from_currency: "CAD", to_currency: "USD", date: Date.current, rate: 0.5)
    # The USD snapshot is older than the CAD one, so a lookup that ignored
    # currency would hand the USD row the newer CAD snapshot.
    { "USD" => [ 100, 130, 2 ], "CAD" => [ 200, 210, 1 ] }.each do |currency, (before, now, days_ago)|
      Holding.create!(account: account, account_provider: provider, security: security, date: days_ago.days.ago.to_date, qty: 1, price: before, amount: before, currency: currency)
        .update_columns(updated_at: days_ago.days.ago) # imported that day, not today
      Holding.create!(account: account, account_provider: provider, security: security, date: Date.current, qty: 1, price: now, amount: now, currency: currency)
    end

    current = @statement.current_holdings.sort_by(&:currency)
    assert_equal %w[CAD USD], current.map(&:currency), "both currencies' rows are current"

    changes = current.to_h { |holding| [ holding.currency, @statement.holding_day_change(holding) ] }

    assert_equal Money.new(100, "USD"), changes["USD"].previous
    assert_equal Money.new(30, "USD"), changes["USD"].value
    assert_equal Money.new(200, "CAD"), changes["CAD"].previous
    assert_equal Money.new(10, "CAD"), changes["CAD"].value
    current.each do |holding|
      assert_equal holding.day_change.value, @statement.holding_day_change(holding).value, "#{holding.currency} must match Holding#day_change"
    end

    # 130 + 210 CAD at 0.5 against 100 + 200 CAD at 0.5
    assert_equal Money.new(235), @statement.day_change.current
    assert_equal Money.new(200), @statement.day_change.previous
  end

  test "day_change_coverage counts the current holdings day_change sums against all of them" do
    account = create_investment_account(balance: 1000)
    covered = Security.create!(ticker: "COV", name: "Covered")
    uncovered = Security.create!(ticker: "UNCOV", name: "Uncovered")
    Holding.create!(account: account, security: covered, date: 1.day.ago.to_date, qty: 1, price: 100, amount: 100, currency: "USD")
    Holding.create!(account: account, security: covered, date: Date.current, qty: 1, price: 110, amount: 110, currency: "USD")
    Holding.create!(account: account, security: uncovered, date: Date.current, qty: 1, price: 50, amount: 50, currency: "USD")

    assert_equal [ 1, 2 ], @statement.day_change_coverage
    assert_equal Money.new(10, "USD"), @statement.day_change.value
  end

  test "unrealized_missing_cost_basis_count counts non-cash holdings with no cost basis" do
    account = create_investment_account(balance: 1000)
    assert_equal 0, @statement.unrealized_missing_cost_basis_count

    Holding.create!(account: account, security: Security.create!(ticker: "KNOWN", name: "Known"), date: Date.current,
                    qty: 1, price: 10, amount: 10, cost_basis: 8, currency: "USD")
    Holding.create!(account: account, security: Security.create!(ticker: "NOBASIS", name: "No basis"), date: Date.current,
                    qty: 1, price: 10, amount: 10, currency: "USD")
    Holding.create!(account: account, security: Security.create!(ticker: "CASHX", name: "Cash", kind: "cash"), date: Date.current,
                    qty: 5, price: 1, amount: 5, currency: "USD")

    assert_equal 1, InvestmentStatement.new(@family, user: nil).unrealized_missing_cost_basis_count
  end

  test "unrealized_gains_trend has no figure when every holding with a cost basis has no rate" do
    usd = create_investment_account(balance: 1000)
    Holding.create!(account: usd, security: Security.create!(ticker: "NOBASIS", name: "No basis"), date: Date.current,
                    qty: 1, price: 10, amount: 10, currency: "USD")
    yen = create_investment_account(balance: 1200, currency: "JPY")
    assert_nil ExchangeRate.find_by(from_currency: "JPY", to_currency: "USD"), "the premise: JPY has no rate into USD"
    Holding.create!(account: yen, security: Security.create!(ticker: "YENX", name: "Yen listed"), date: Date.current,
                    qty: 1, price: 1_200, amount: 1_200, cost_basis: 1_000, currency: "JPY")

    statement = InvestmentStatement.new(@family, user: nil)
    assert_equal 1, statement.unrealized_unconvertible_count
    assert_nil statement.unrealized_gains_trend

    ExchangeRate.create!(from_currency: "JPY", to_currency: "USD", rate: 0.0067, date: Date.current)
    assert_in_delta 1_200 * 0.0067, InvestmentStatement.new(@family, user: nil).unrealized_gains_trend.current.amount, 0.001
  end

  test "portfolio_value_unconvertible_count counts accounts whose currency has no rate" do
    create_investment_account(balance: 1000, currency: "USD")
    assert_equal 0, @statement.portfolio_value_unconvertible_count

    create_investment_account(balance: 500, currency: "EUR")
    statement = InvestmentStatement.new(@family, user: nil)
    assert_equal 1, statement.portfolio_value_unconvertible_count
    assert_equal 1000, statement.portfolio_value

    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", rate: 1.1, date: Date.current)
    assert_equal 0, InvestmentStatement.new(@family, user: nil).portfolio_value_unconvertible_count
  end

  test "holdings table rows with the same figure keep a fixed order in both directions" do
    account = create_investment_account(balance: 10_000)
    %w[Beta Alpha Gamma].each_with_index do |name, i|
      security = Security.create!(ticker: "TIE#{i}", name: name)
      Holding.create!(account: account, security: security, date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD")
    end

    asc = @statement.holdings_table_rows(sort: "value", dir: "asc").map(&:name)
    desc = @statement.holdings_table_rows(sort: "value", dir: "desc").map(&:name)

    assert_equal %w[Alpha Beta Gamma], asc
    assert_equal %w[Alpha Beta Gamma], desc, "ties break by name in both directions"
  end

  # Pins top_holdings and allocation on a portfolio that exercises every path
  # the shared roll-up takes: a stored basis, the trade-history fallback, a
  # position with no basis, an internal movement, a security held in two
  # accounts and a corrupt negative row.
  test "top_holdings and allocation keep their figures on a mixed portfolio" do
    ira = create_investment_account(balance: 6000, cash_balance: 500)
    taxable = create_investment_account(balance: 3000)
    stored = Security.create!(ticker: "STO", name: "Stored")
    traded = Security.create!(ticker: "TRD", name: "Traded")
    moved = Security.create!(ticker: "MOV", name: "Moved")
    corrupt = Security.create!(ticker: "BAD", name: "Corrupt")

    Holding.create!(account: ira, security: stored, date: Date.current, qty: 10, price: 100, amount: 1000, currency: "USD", cost_basis: 50, cost_basis_locked: true)
    Holding.create!(account: taxable, security: stored, date: Date.current, qty: 5, price: 100, amount: 500, currency: "USD")
    Holding.create!(account: ira, security: traded, date: Date.current, qty: 10, price: 120, amount: 1200, currency: "USD")
    create_trade_for(account: ira, security: traded, qty: 10, price: 80, date: 1.day.ago.to_date)
    Holding.create!(account: taxable, security: moved, date: Date.current, qty: 20, price: 100, amount: 2000, currency: "USD")
    create_trade_for(account: taxable, security: moved, qty: 20, price: 90, date: 1.day.ago.to_date)
      .entryable.update!(investment_activity_label: Trade::TRANSFER_LABEL)
    Holding.create!(account: taxable, security: corrupt, date: Date.current, qty: 1, price: 300, amount: 300, currency: "USD")
      .update_columns(amount: -300)

    figures = ->(rows) { rows.map { |r| [ r.ticker, r.amount.amount.to_i, r.weight.to_f, r.trend&.current&.amount&.to_i, r.trend&.previous&.amount&.to_i ] } }

    # Denominator: 4700 of holdings plus 4300 of account cash (IRA 6000 - 2200,
    # taxable 3000 - 2500, the corrupt row excluded) = 9000.
    expected = [
      [ "MOV", 2000, 22.22, nil, nil ],
      [ "STO", 1500, 16.67, 1000, 500 ],
      [ "TRD", 1200, 13.33, 1200, 800 ]
    ]
    assert_equal expected, figures.call(InvestmentStatement.new(@family, user: nil).top_holdings)
    assert_equal expected.first(2), figures.call(InvestmentStatement.new(@family, user: nil).top_holdings(limit: 2))
    assert_equal expected + [ [ "CASH", 4300, 47.78, nil, nil ] ], figures.call(InvestmentStatement.new(@family, user: nil).allocation)
  end

  test "data_quality_issues flags missing cost basis, stale prices and unhealthy providers" do
    Security.stubs(:providers).returns([ mock("securities_provider") ])
    account = create_investment_account(balance: 5000)
    as_of = Date.current
    fresh = Security.create!(ticker: "FRESH", name: "Fresh")
    stale = Security.create!(ticker: "STALE", name: "Stale")
    unpriced = Security.create!(ticker: "NOPX", name: "Unpriced")
    offline = Security.create!(ticker: "OFFL", name: "Offline", offline: true)
    cash = Security.cash_for(account)

    Security::Price.create!(security: fresh, date: as_of - 2.days, price: 10, currency: "USD")
    Security::Price.create!(security: stale, date: as_of - 6.days, price: 10, currency: "USD")
    Security::Price.create!(security: offline, date: as_of, price: 10, currency: "USD")

    # fresh: stored basis. stale: no stored basis but a buy trade computes one.
    # unpriced: nothing. moved: a buy plus a Transfer, which makes the cost
    # unknown by Holding#calculate_avg_cost's rule.
    moved = Security.create!(ticker: "MOVED", name: "Moved in")
    Security::Price.create!(security: moved, date: as_of, price: 10, currency: "USD")
    Holding.create!(account: account, security: fresh, date: as_of, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)
    Holding.create!(account: account, security: stale, date: as_of, qty: 1, price: 10, amount: 10, currency: "USD")
    create_portfolio_trade(account: account, security: stale, qty: 1, price: 9, date: as_of - 10.days)
    Holding.create!(account: account, security: unpriced, date: as_of, qty: 1, price: 10, amount: 10, currency: "USD")
    Holding.create!(account: account, security: moved, date: as_of, qty: 2, price: 10, amount: 20, currency: "USD")
    create_portfolio_trade(account: account, security: moved, qty: 1, price: 9, date: as_of - 10.days)
    create_portfolio_trade(account: account, security: moved, qty: 1, price: 9, date: as_of - 9.days, label: "Transfer")
    Holding.create!(account: account, security: offline, date: as_of, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)
    Holding.create!(account: account, security: cash, date: as_of, qty: 100, price: 1, amount: 100, currency: "USD")

    issues = @statement.data_quality_issues(as_of: as_of)
    by_kind = issues.group_by(&:kind).transform_values { |list| list.map { |i| i.security.ticker } }

    assert_equal %w[MOVED NOPX], by_kind[:missing_cost_basis],
      "a buy trade means the basis is computable (STALE is not flagged); a Transfer makes it unknown (MOVED is)"
    assert_equal %w[NOPX STALE], by_kind[:stale_price]
    assert_includes by_kind[:provider], "OFFL"
    assert_not_includes issues.map { |i| i.security.ticker }, cash.ticker
    assert_equal as_of - 6.days, issues.find { |i| i.kind == :stale_price && i.security == stale }.detail
    assert_equal :offline, issues.find { |i| i.kind == :provider && i.security == offline }.detail
  end

  test "data_quality_issues flags a position that went below zero, with its account" do
    account = create_investment_account(balance: 5000)
    security = create_portfolio_security
    create_portfolio_trade(account: account, security: security, qty: -3, price: 10, date: 3.days.ago.to_date)
    Holding::Materializer.new(account, strategy: :forward).materialize_holdings

    issue = @statement.data_quality_issues.find { |i| i.kind == :negative_position }

    assert_equal [ security, account ], [ issue&.security, issue&.account ]
    assert_equal(-3, issue.detail.lowest_qty)
    assert_equal 3.days.ago.to_date, issue.detail.first_date
  end

  test "data_quality_issues still flags a negative position that later recovered" do
    account = create_investment_account(balance: 5000)
    security = create_portfolio_security
    create_portfolio_trade(account: account, security: security, qty: -3, price: 10, date: 5.days.ago.to_date)
    create_portfolio_trade(account: account, security: security, qty: 5, price: 10, date: 2.days.ago.to_date)
    Holding::Materializer.new(account, strategy: :forward).materialize_holdings
    assert_equal [ 2 ], @statement.current_holdings.where(security: security).pluck(:qty)

    issues = @statement.data_quality_issues.select { |i| i.kind == :negative_position }

    assert_equal [ [ security, -3 ] ], issues.map { |i| [ i.security, i.detail.lowest_qty ] }
  end

  test "data_quality_issues flags a negative position with no holding left today" do
    account = create_investment_account(balance: 5000)
    security = create_portfolio_security
    create_portfolio_trade(account: account, security: security, qty: -3, price: 10, date: 5.days.ago.to_date)
    create_portfolio_trade(account: account, security: security, qty: 3, price: 10, date: 2.days.ago.to_date)
    Holding::Materializer.new(account, strategy: :forward).materialize_holdings
    assert_empty @statement.current_holdings

    assert_equal [ [ :negative_position, security ] ], @statement.data_quality_issues.map { |i| [ i.kind, i.security ] }
  end

  test "data_quality_issues issues a bounded number of queries" do
    account = create_investment_account(balance: 5000)
    6.times do |i|
      security = Security.create!(ticker: "Q#{i}", name: "Q #{i}")
      Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    end
    @statement.current_holdings.to_a

    queries = capture_sql_queries { @statement.data_quality_issues(as_of: Date.current) }
    # Four: the cost-basis preload, the read of which accounts use FIFO (these
    # holdings have no buy on record, so Holding.preload_avg_costs asks), the
    # latest prices, and one settings read for the enabled securities
    # providers, which is cached after the first. Then three for negative
    # positions: the investment accounts, and for this one account whether
    # it is linked and its holdings below zero.
    assert_operator queries.size, :<=, 7, "expected the cost-basis preload, FIFO accounts, latest prices, settings and negative-position queries only, got:\n#{queries.join("\n")}"
  end

  # With a securities provider configured, a healthy link is not flagged, so
  # the provider kind lists exactly the unhealthy ones. A price exactly
  # STALE_PRICE_AFTER_DAYS old is still fresh; one day older is stale.
  test "data_quality_issues flags only unhealthy providers, from the staleness boundary, in kind order" do
    Security.stubs(:providers).returns([ mock("securities_provider") ])
    account = create_investment_account(balance: 5000)
    as_of = Date.current
    edge = Security.create!(ticker: "EDGE", name: "Edge")
    older = Security.create!(ticker: "OLDER", name: "Older")
    failing = Security.create!(ticker: "FAIL", name: "Failing", failed_fetch_count: 2)
    offline = Security.create!(ticker: "OFFL", name: "Offline", offline: true)
    unbased = Security.create!(ticker: "UNB", name: "Unbased")

    Security::Price.create!(security: edge, date: as_of - InvestmentStatement::STALE_PRICE_AFTER_DAYS.days, price: 10, currency: "USD")
    Security::Price.create!(security: older, date: as_of - (InvestmentStatement::STALE_PRICE_AFTER_DAYS + 1).days, price: 10, currency: "USD")
    [ failing, offline, unbased ].each do |security|
      Security::Price.create!(security: security, date: as_of, price: 10, currency: "USD")
    end
    [ edge, older, failing, offline ].each do |security|
      Holding.create!(account: account, security: security, date: as_of, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)
    end
    Holding.create!(account: account, security: unbased, date: as_of, qty: 1, price: 10, amount: 10, currency: "USD")

    issues = @statement.data_quality_issues(as_of: as_of)

    assert_equal [
      [ :missing_cost_basis, "UNB", nil ],
      [ :stale_price, "OLDER", as_of - (InvestmentStatement::STALE_PRICE_AFTER_DAYS + 1).days ],
      [ :provider, "FAIL", :stale ],
      [ :provider, "OFFL", :offline ]
    ], issues.map { |i| [ i.kind, i.security.ticker, i.detail ] }
  end

  # Staleness is measured against as_of, so a price dated after as_of must not
  # make a past check look fresh. The same statement asked about today does
  # see the newer price, so the latest dates are not shared across as_of.
  test "data_quality_issues ignores prices dated after as_of" do
    account = create_investment_account(balance: 5000)
    as_of = Date.current - 20.days
    masked = Security.create!(ticker: "MASK", name: "Masked")
    recent = Security.create!(ticker: "RCNT", name: "Recent")
    later_only = Security.create!(ticker: "LATE", name: "Later only")

    Security::Price.create!(security: masked, date: as_of - 6.days, price: 10, currency: "USD")
    Security::Price.create!(security: masked, date: as_of + 3.days, price: 10, currency: "USD")
    Security::Price.create!(security: recent, date: as_of - 1.day, price: 10, currency: "USD")
    Security::Price.create!(security: recent, date: as_of + 3.days, price: 10, currency: "USD")
    Security::Price.create!(security: later_only, date: Date.current, price: 10, currency: "USD")
    [ masked, recent, later_only ].each do |security|
      Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)
    end

    stale = @statement.data_quality_issues(as_of: as_of).select { |i| i.kind == :stale_price }
    assert_equal [ [ "LATE", nil ], [ "MASK", as_of - 6.days ] ], stale.map { |i| [ i.security.ticker, i.detail ] },
      "the price after as_of is ignored: MASK is stale from its earlier price, LATE has none on or before as_of, RCNT is fresh"

    today = @statement.data_quality_issues(as_of: Date.current).select { |i| i.kind == :stale_price }
    assert_equal [ [ "MASK", as_of + 3.days ], [ "RCNT", as_of + 3.days ] ], today.map { |i| [ i.security.ticker, i.detail ] },
      "asked about today, the same statement reads the newer prices"
  end

  # A provider that syncs holdings writes the position's price on the
  # holding itself (SimpleFIN, Plaid), often for a security with no price
  # rows of its own. That holding's date is a real quote date.
  test "data_quality_issues counts a provider-priced position's own date as a price" do
    Security.stubs(:providers).returns([ mock("securities_provider") ])
    account = create_investment_account(balance: 5000)
    as_of = Date.current
    item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
    provider_account = item.coinstats_accounts.create!(name: "Provider", currency: "USD")
    account_provider = account.account_providers.create!(provider: provider_account)
    synced = Security.create!(ticker: "SYNC", name: "Synced by the provider")
    manual = Security.create!(ticker: "MANU", name: "No price at all")
    Holding.create!(account: account, security: synced, date: as_of, qty: 1, price: 123.45, amount: 123.45, currency: "USD",
                    cost_basis: 8, cost_basis_locked: true, account_provider: account_provider)
    Holding.create!(account: create_investment_account(balance: 5000), security: manual, date: as_of, qty: 1, price: 10,
                    amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)

    stale = @statement.data_quality_issues(as_of: as_of).select { |i| i.kind == :stale_price }.map { |i| i.security.ticker }

    assert_equal %w[MANU], stale, "a holding the calculator priced is not a quote; the provider's is"
  end

  # A security with no healthy provider is flagged as such; with no prices
  # because of it, a second stale issue only repeats the same cause.
  test "data_quality_issues does not also flag a price as stale when the provider is the cause" do
    account = create_investment_account(balance: 5000)
    offline = Security.create!(ticker: "OFFL", name: "Offline", offline: true)
    Holding.create!(account: account, security: offline, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)

    issues = @statement.data_quality_issues(as_of: Date.current).map { |i| [ i.kind, i.security.ticker ] }

    assert_equal [ [ :provider, "OFFL" ] ], issues
  end

  test "data_quality_issues reads an as_of given as a time as its date" do
    Security.stubs(:providers).returns([ mock("securities_provider") ])
    account = create_investment_account(balance: 5000)
    fresh = Security.create!(ticker: "FRESH", name: "Fresh")
    Security::Price.create!(security: fresh, date: Date.current, price: 10, currency: "USD")
    Holding.create!(account: account, security: fresh, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)

    assert_empty @statement.data_quality_issues(as_of: Time.current.end_of_day).select { |i| i.kind == :stale_price }
  end

  # A zero price is a placeholder, not a quote; the price importer skips it
  # when it picks a price, and so does freshness.
  test "data_quality_issues ignores zero price rows" do
    Security.stubs(:providers).returns([ mock("securities_provider") ])
    account = create_investment_account(balance: 5000)
    as_of = Date.current
    placeholder = Security.create!(ticker: "ZERO", name: "Zero placeholder")
    Security::Price.create!(security: placeholder, date: as_of - 10.days, price: 10, currency: "USD")
    Security::Price.create!(security: placeholder, date: as_of, price: 0, currency: "USD")
    Holding.create!(account: account, security: placeholder, date: as_of, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)

    stale = @statement.data_quality_issues(as_of: as_of).select { |i| i.kind == :stale_price }

    assert_equal [ [ "ZERO", as_of - 10.days ] ], stale.map { |i| [ i.security.ticker, i.detail ] }
  end

  # The price importer carries the last quote forward through recent days and
  # marks those rows provisional. Freshness is the last real quote, so a run
  # of carried-forward rows does not hide an old one.
  test "data_quality_issues measures freshness from real quotes, not carried-forward ones" do
    account = create_investment_account(balance: 5000)
    as_of = Date.current
    carried = Security.create!(ticker: "CARRY", name: "Carried forward")
    Security::Price.create!(security: carried, date: as_of - 10.days, price: 10, currency: "USD")
    (0..2).each do |days_ago|
      Security::Price.create!(security: carried, date: as_of - days_ago.days, price: 10, currency: "USD", provisional: true, carried_forward: true)
    end
    Holding.create!(account: account, security: carried, date: as_of, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)

    stale = @statement.data_quality_issues(as_of: as_of).select { |i| i.kind == :stale_price }

    assert_equal [ [ "CARRY", as_of - 10.days ] ], stale.map { |i| [ i.security.ticker, i.detail ] }
  end

  # Carried-forward rows older than the provisional lookback are stored
  # non-provisional, so they need their own mark to stay out of freshness.
  test "data_quality_issues does not count old carried-forward prices as quotes" do
    account = create_investment_account(balance: 5000)
    as_of = Date.current - 8.days
    last_quote = Date.current - 15.days
    security = Security.create!(ticker: "GAPPED", name: "Gap filled")
    provider = mock
    provider.stubs(:fetch_security_prices).returns(Provider::Response.new(success?: true, error: nil, data: [
      OpenStruct.new(security: security, date: last_quote, price: 10, currency: "USD")
    ]))
    Security::Price::Importer.new(security: security, security_provider: provider, start_date: last_quote, end_date: Date.current).import_provider_prices
    Holding.create!(account: account, security: security, date: as_of, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)

    assert_not Security::Price.find_by!(security: security, date: as_of).provisional, "the precondition: the filled row at as_of is not provisional"
    stale = @statement.data_quality_issues(as_of: as_of).select { |i| i.kind == :stale_price }

    assert_equal [ [ "GAPPED", last_quote ] ], stale.map { |i| [ i.security.ticker, i.detail ] }
  end

  # One account can hold the same security in two currencies. Without a cost
  # basis both are flagged, tied on everything but the holding, so the
  # holding id settles their order whatever order they arrive in.
  test "data_quality_issues orders one account's two holdings of a security by holding id" do
    account = create_investment_account(balance: 5000)
    security = Security.create!(ticker: "TWOCCY", name: "Two currencies")
    Security::Price.create!(security: security, date: Date.current, price: 10, currency: "USD")
    holdings = %w[USD CAD].map do |currency|
      Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: 10, amount: 10, currency: currency)
    end
    expected = holdings.map(&:id).sort_by(&:to_s)
    # Only a provider import keeps both currencies as current holdings, so
    # the statement is handed both directly, in each order.
    Holding.preload_avg_costs(holdings)

    [ holdings, holdings.reverse ].each do |order|
      statement = InvestmentStatement.new(@family, user: nil)
      statement.stubs(:holdings_with_avg_costs).returns(order)
      ids = statement.data_quality_issues.select { |i| i.kind == :missing_cost_basis && i.security == security }.map { |i| i.holding.id }
      assert_equal expected, ids
    end
  end

  # Issues tied on kind and ticker still come out in one order whatever order
  # the holdings arrive in: by security id, then by the holding's account id.
  test "data_quality_issues orders ties by security id, then account id" do
    first_account = create_investment_account(balance: 5000)
    second_account = create_investment_account(balance: 5000)
    shared = Security.create!(ticker: "TIE", name: "Tied")
    dup_a = Security.create!(ticker: "DUP", name: "Dup A", exchange_operating_mic: "XNAS")
    dup_b = Security.create!(ticker: "DUP", name: "Dup B", exchange_operating_mic: "XNYS")
    Security::Price.create!(security: shared, date: Date.current, price: 10, currency: "USD")
    [ first_account, second_account ].each do |account|
      Holding.create!(account: account, security: shared, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")
    end
    [ dup_a, dup_b ].each do |security|
      Holding.create!(account: first_account, security: security, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD", cost_basis: 8, cost_basis_locked: true)
    end

    accounts_in_order = [ first_account, second_account ].map(&:id).sort_by(&:to_s)
    dups_in_order = [ dup_a, dup_b ].map(&:id).sort_by(&:to_s)
    key = ->(issues) do
      [
        issues.select { |i| i.kind == :missing_cost_basis }.map { |i| i.holding.account_id },
        issues.select { |i| i.kind == :stale_price }.map { |i| i.security.id }
      ]
    end

    holdings = @statement.holdings_with_avg_costs
    forward = key.call(@statement.data_quality_issues)

    reversed_statement = InvestmentStatement.new(@family, user: nil)
    reversed_statement.stubs(:holdings_with_avg_costs).returns(holdings.reverse)
    backward = key.call(reversed_statement.data_quality_issues)

    assert_equal [ accounts_in_order, dups_in_order ], forward
    assert_equal [ accounts_in_order, dups_in_order ], backward
  end

  private
    def materialize_two_parcel_example(first_parcel_label:)
      account = create_investment_account(balance: 1800)
      security = create_portfolio_security
      Security::Price.create!(security: security, date: Date.new(2024, 6, 2), price: 30, currency: "USD")

      create_portfolio_trade(account: account, security: security, qty: 60, price: 12, date: Date.new(2024, 1, 10), label: first_parcel_label)
      create_portfolio_trade(account: account, security: security, qty: 40, price: 20, date: Date.new(2024, 3, 5), label: "Buy")
      sale = create_portfolio_trade(account: account, security: security, qty: -40, price: 25, date: Date.new(2024, 6, 1), label: "Sell")

      Holding::Materializer.new(account, strategy: :forward).materialize_holdings

      [ account, security, sale.entryable ]
    end

    def cost_basis_on(account, security, date)
      account.holdings.find_by!(security: security, date: date).cost_basis
    end

    def create_classified_security(**attrs)
      Security.create!(
        { ticker: "T#{SecureRandom.hex(6)}", exchange_operating_mic: "XNAS", offline: true }.merge(attrs)
      )
    end

    def opening_positions_period
      Period.custom(start_date: Date.new(2026, 3, 1), end_date: Date.new(2026, 3, 28))
    end

    # A: 10,000 held before the period, 200 of market in it. B: an account with
    # no row before the period, for the test to give its history.
    def opening_positions_accounts
      held = create_investment_account(balance: 10_200)
      held.balances.create!(date: Date.new(2026, 2, 28), balance: 10_000, currency: "USD", start_non_cash_balance: 10_000)
      held.balances.create!(date: Date.new(2026, 3, 28), balance: 10_200, currency: "USD",
                            start_non_cash_balance: 10_000, net_market_flows: 200)
      [ held, create_investment_account(balance: 0) ]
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

    # Builds the account's balance rows from its entries and holdings the way
    # a sync does, so a test's rows carry the parity flags and dropped flows
    # the sync itself writes.
    def materialize_account_balances(account)
      Balance::Materializer.new(account, strategy: :forward).materialize_balances
    end

    def create_anchor_entry(account:, date:, amount:, kind: "opening_anchor")
      account.entries.create!(
        name: "Valuation",
        date: date,
        amount: amount,
        currency: account.currency,
        entryable: Valuation.new(kind: kind)
      )
    end

    def create_foreign_buy_trade(account:, security: nil, date:, qty: 1, price: 100, currency: "EUR", stored_rate: nil)
      entry = account.entries.create!(
        name: "Buy #{currency}",
        date: date,
        amount: qty * price,
        currency: currency,
        entryable: Trade.new(
          qty: qty,
          price: price,
          currency: currency,
          security: security || create_portfolio_security,
          investment_activity_label: "Buy"
        )
      )
      entry.entryable.update_column(:extra, { "exchange_rate" => stored_rate }) if stored_rate
      entry
    end

    def synced_provider_for(account)
      item = @family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
      AccountProvider.create!(account: account, provider: item.coinstats_accounts.create!(name: "Brokerage", currency: account.currency))
    end

    # end_balance is a stored virtual column; with no flows, start_non_cash_balance
    # drives it.
    def create_balance(account, date:, amount:, currency: "USD")
      account.balances.create!(
        date: date,
        balance: amount,
        currency: currency,
        start_non_cash_balance: amount
      )
    end

    def create_crypto_account(balance:, cash_balance: 0, currency: "USD")
      @family.accounts.create!(
        name: "Crypto #{SecureRandom.hex(3)}",
        balance: balance,
        cash_balance: cash_balance,
        currency: currency,
        accountable: Crypto.new
      )
    end

    # Account A holds 1,000 against a balance of 800 (margin); account B holds
    # 1,000 against 1,500. Returns the two securities.
    def margin_case_accounts
      margin = create_investment_account(balance: 800, cash_balance: -200)
      funded = create_investment_account(balance: 1500, cash_balance: 500)
      first = create_classified_security(asset_class: "equity", asset_sub_class: "stock")
      second = create_classified_security(asset_class: "fixed_income", asset_sub_class: "bond")
      Holding.create!(account: margin, security: first, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")
      Holding.create!(account: funded, security: second, date: Date.current, qty: 1, price: 1000, amount: 1000, currency: "USD")
      [ first, second ]
    end

    # Every grouping sums to `expected`, and so does every level of the
    # asset-class drill-down: each segment's children sum to the segment and each
    # child's positions sum to the child.
    def assert_every_grouping_and_level_sums_to(expected)
      sum = ->(segments) { segments.sum { |s| s.amount.amount } }

      InvestmentStatement::ALLOCATION_GROUPINGS.each do |by|
        assert_in_delta expected, sum.(@statement.allocation_by(by)), 0.0001, "#{by} does not sum to #{expected}"
      end

      @statement.allocation_by("asset_class").each do |klass|
        subs = @statement.allocation_children("asset_class", klass.id)
        assert_in_delta klass.amount.amount, sum.(subs), 0.0001, "#{klass.id}'s sub-classes"

        subs.each do |sub|
          positions = @statement.allocation_children("asset_sub_class", sub.id, parent: klass.id)
          assert_in_delta sub.amount.amount, sum.(positions), 0.0001, "#{klass.id}/#{sub.id}'s positions"
        end
      end

      @statement.allocation_by("asset_sub_class").each do |sub|
        positions = @statement.allocation_children("asset_sub_class", sub.id)
        assert_in_delta sub.amount.amount, sum.(positions), 0.0001, "#{sub.id}'s positions"
      end
    end

    def create_trade_for(account:, security:, qty:, price:, date: Date.current)
      account.entries.create!(
        name: "Trade #{SecureRandom.hex(3)}",
        amount: qty * price,
        date: date,
        currency: account.currency,
        entryable: Trade.new(
          security: security,
          qty: qty,
          price: price,
          currency: account.currency
        )
      )
    end

    # Investment income (dividends, interest) is recorded as a Trade with
    # qty: 0 and price: 0, matching Trade::CreateForm#create_income_trade.
    # A negative amount means cash coming in.
    def create_income_trade(account:, label:, amount:, date:)
      account.entries.create!(
        name: "#{label} #{SecureRandom.hex(3)}",
        amount: -amount.to_d.abs,
        date: date,
        currency: account.currency,
        entryable: Trade.new(
          security: Security.create!(ticker: "T#{SecureRandom.hex(8)}", name: "Test Security"),
          qty: 0,
          price: 0,
          currency: account.currency,
          investment_activity_label: label
        )
      )
    end

    def create_portfolio_security(ticker: "T#{SecureRandom.hex(6)}")
      Security.create!(ticker: ticker, name: "Test #{ticker}")
    end

    # Manual buy/sell (Trade::CreateForm) and provider trades. The manual form
    # folds the fee into the entry amount; pass `fee_in_amount: false` for the
    # Kraken / Binance-spot shape whose amount excludes it.
    def create_portfolio_trade(account:, security: create_portfolio_security, qty:, price:, fee: 0, label: nil, date: Date.current, fee_in_amount: true, excluded: false)
      label ||= qty.negative? ? "Sell" : "Buy"
      amount = qty.to_d * price.to_d
      amount += fee.to_d if fee_in_amount

      account.entries.create!(
        name: "#{label} #{security.ticker}",
        date: date,
        amount: amount,
        currency: account.currency,
        excluded: excluded,
        entryable: Trade.new(
          qty: qty,
          price: price,
          fee: fee,
          currency: account.currency,
          security: security,
          investment_activity_label: label
        )
      )
    end

    # Trading212 / IBKR / Questrade: a Transaction with the label and the
    # security id in extra. Negative amount = cash in.
    def create_income_transaction(account:, label:, amount:, security: create_portfolio_security, date: Date.current, extra_shape: :flat)
      extra = case extra_shape
      when :flat then { "security_id" => security.id }
      when :nested then { "security" => { "id" => security.id } }
      else {}
      end

      account.entries.create!(
        name: "#{label} from #{security.ticker}",
        date: date,
        amount: -amount.to_d.abs,
        currency: account.currency,
        entryable: Transaction.new(investment_activity_label: label, extra: extra)
      )
    end

    # PlaidAccount::Investments::TransactionsProcessor routes a cash dividend
    # through the trade path with quantity 0, so the amount is 0 * price = 0.
    def create_plaid_dividend_trade(account:, security: create_portfolio_security, price: 100, date: Date.current)
      account.entries.create!(
        name: "Dividend #{security.ticker}",
        date: date,
        amount: 0,
        currency: account.currency,
        entryable: Trade.new(qty: 0, price: price, fee: 0, currency: account.currency, security: security, investment_activity_label: "Dividend")
      )
    end

    def create_labelled_transaction(account:, label:, amount:, kind: "standard", date: Date.current, extra: {}, excluded: false)
      account.entries.create!(
        name: "#{label || 'Transaction'} #{SecureRandom.hex(2)}",
        date: date,
        amount: amount,
        currency: account.currency,
        excluded: excluded,
        entryable: Transaction.new(investment_activity_label: label, kind: kind, extra: extra)
      )
    end

    # A linked Transfer exactly as Transfer::Creator writes it: the outflow leg
    # is investment_contribution when the destination is an investment account,
    # the inflow leg is funds_movement, and optional fee legs point back at the
    # transfer through transfer_id.
    def create_linked_transfer(family:, from:, to:, amount:, date: Date.current, source_fee_amount: nil)
      Transfer::Creator.new(
        family: family,
        source_account_id: from.id,
        destination_account_id: to.id,
        date: date,
        amount: amount,
        source_fee_amount: source_fee_amount
      ).create
    end

    def july_2026
      Period.custom(start_date: Date.new(2026, 7, 1), end_date: Date.new(2026, 7, 31))
    end

    # A Trade Republic connection with its Portfolio and Cash accounts both
    # linked, as account setup creates them, or the `kinds` given. Returns the
    # provider accounts.
    def create_split_trade_republic_connection(kinds = %w[portfolio cash])
      @family.update!(currency: "EUR")
      item = TradeRepublicItem.create!(family: @family, name: "Trade Republic", currency: "EUR", phone_number: "+4917000#{rand(10**6)}")
      kinds.map do |kind|
        provider_account = item.trade_republic_accounts.create!(
          name: kind, kind: kind, trade_republic_account_id: "#{kind}:DESTMT", currency: "EUR", raw_timeline_payload: []
        )
        provider_account.ensure_account_provider!(Account.create_from_trade_republic_account(provider_account))
        provider_account.reload
      end
    end

    # The Cash account also reads the Portfolio's order executions, to book
    # their settlements, so the Portfolio syncs first.
    def sync_trade_republic(provider_account, events)
      provider_account.update!(raw_timeline_payload: events)
      TradeRepublicAccount::ActivitiesProcessor.new(provider_account.reload).process
    end

    def trade_republic_order(id:, quantity:, signed_amount:, date:, isin: "IE00B5BMR087")
      {
        id: id,
        timestamp: "#{date}T09:30:00Z",
        category: "orderExecution",
        title: "Core S&P 500 USD (Acc)",
        detail: {
          isin: isin, name: "Core S&P 500 USD (Acc)", quantity: quantity,
          amount: signed_amount.abs.to_s, signed_amount: signed_amount, currency: "EUR"
        }
      }
    end

    def create_trade(account:, qty:, amount:, date:)
      account.entries.create!(
        name: "Trade #{SecureRandom.hex(3)}",
        amount: amount,
        date: date,
        currency: account.currency,
        entryable: Trade.new(
          security: Security.create!(ticker: "T#{SecureRandom.hex(8)}", name: "Test Security"),
          qty: qty,
          price: amount.to_d.abs / qty.to_d.abs,
          currency: account.currency
        )
      )
    end
end
