# The list of sections the portfolio hub renders, in the order the user last
# left them.
#
# Same shape as ReportsController#build_reports_sections -- a hash per section
# with `key`, an i18n `title` key, a `partial`, its `locals`, and the `visible`
# / `collapsible` flags -- so the Reports section chrome (drag to reorder,
# chevron to collapse) renders it unchanged. It lives here rather than in the
# controller because the ordering rule and the section list are domain
# decisions the controller only renders, and because a PORO can be unit-tested
# without a request.
#
# Every local a partial needs is passed in. Nothing here (and nothing in the
# partials) reads Date.current or Current.family: the controller captures one
# `as_of` and one statement per request and hands them down, so the sections
# that take a date all read the same one.
class Portfolio::SectionRegistry
  # The built-in section keys, in declaration order. The preferences
  # endpoint accepts only these, so a saved order or collapsed set cannot
  # carry arbitrary strings into the user's preferences.
  KEYS = %w[kpis performance drivers index_chart comparison value_chart realized_gains income holdings accounts allocation targets x_ray].freeze

  # Everything an account card's logo reads, preloaded onto the cards.
  CARD_PRELOADS = [ { logo_attachment: :blob }, :accountable, :plaid_account, :simplefin_account, { account_providers: :provider } ].freeze

  attr_reader :statement, :whole_statement, :period, :as_of, :user, :sort, :dir, :by, :extra_sections

  # `sort`, `dir` and `by` are the query-string state of the holdings table
  # and the allocation donut, passed through as given: the statement
  # whitelists them (InvestmentStatement::HOLDINGS_SORT_KEYS,
  # HOLDINGS_SORT_DIRECTIONS, ALLOCATION_GROUPINGS) and falls back to its
  # defaults for anything else. The holdings headers carry `by` back into the
  # URL as given, so the caller passes it already reduced to its whitelist, as
  # PortfoliosController does; the grouping picker gets the requested sort
  # reduced here (allocation_link_sort).
  #
  # `whole_statement` is the unfiltered one when `statement` covers only the
  # account the page is filtered to. The targets and the X-ray checks are for the
  # whole portfolio, so their sections read it.
  #
  # `extra_sections` are appended after the built-ins, in the order given. It
  # is the seam that keeps this list open: a section can be added (or a test
  # can add one) without editing the built-in list.
  def initialize(statement:, period:, as_of:, user:, sort: nil, dir: nil, by: nil, whole_statement: statement, extra_sections: [])
    @statement = statement
    @whole_statement = whole_statement
    @period = period
    @as_of = as_of
    @user = user
    @sort = sort
    @dir = dir
    @by = by
    @extra_sections = extra_sections || []
  end

  # True when the viewer counts no investment account; the page shows its
  # empty state instead of the sections. Reads the same loaded list as the
  # cards, so the accounts are queried once per request.
  def empty?
    accounts_for_cards.empty?
  end

  def sections
    all = built_in_sections + extra_sections

    # Order by the user's saved order; anything the saved order doesn't
    # mention (a section added since they last dragged one) is appended in
    # declaration order, so a new section always appears rather than
    # disappearing until the next drag. Same rule as Reports.
    # `uniq` before the lookup: a saved order that repeats a key would
    # otherwise render that section once per occurrence. The endpoint
    # deduplicates what it writes, but an order written by anything else
    # still has to render once.
    ordered = Array(user&.section_order("portfolio")).uniq.filter_map do |key|
      all.find { |section| section[:key] == key }
    end

    # Matched by key, never by comparing whole section hashes: a section's
    # locals carry the statement and whatever it has memoised, and the order
    # must not depend on how those compare.
    placed = ordered.map { |section| section[:key] }
    ordered + all.reject { |section| placed.include?(section[:key]) }
  end

  private
    def built_in_sections
      [
        {
          key: "kpis",
          title: "portfolios.sections.kpis",
          partial: "portfolios/kpi_row",
          locals: shared_locals.merge(kpis: kpis),
          visible: true,
          collapsible: true
        },
        # Always visible, like kpis and value_chart. A period in which no
        # figure could be computed is a fact about the portfolio worth showing
        # -- the section says which figures are missing and why -- where a
        # vanishing section reads as "this page does not do returns".
        {
          key: "performance",
          title: "portfolios.sections.performance",
          partial: "portfolios/performance",
          # Only an admin can set the risk-free rate, so only an admin's
          # prompt links to the setting.
          locals: shared_locals.merge(performance: performance, returns: returns, can_set_risk_free_rate: user&.admin? || false),
          visible: true,
          collapsible: true
        },
        # Hidden when nothing moved the value in the period: a table of zeros
        # that adds up to zero tells the reader nothing.
        {
          key: "drivers",
          title: "portfolios.sections.drivers",
          partial: "portfolios/drivers",
          locals: shared_locals.merge(drivers: drivers, contributions: driver_contributions,
                                      reconciles: driver_reconciles?, rate_missing: performance.rate_missing?,
                                      flows_known: performance.flows_known?),
          visible: driver_contributions.any?,
          collapsible: true
        },
        # Hidden when the period cannot produce two points to join. Unlike the
        # performance cards, an empty chart says nothing a sentence could not
        # say better, and the cards above already state why a period has no
        # figures.
        {
          key: "index_chart",
          title: "portfolios.sections.index_chart",
          partial: "portfolios/index_chart",
          locals: shared_locals.merge(series: index_chart_series, flows_known: performance.flows_known?),
          visible: index_chart_series.present?,
          collapsible: true
        },
        # Hidden with fewer than two accounts to compare: one account and the
        # portfolio it makes up are the same line twice.
        {
          key: "comparison",
          title: "portfolios.sections.comparison",
          partial: "portfolios/comparison",
          locals: shared_locals.merge(lines: comparison_lines, flows_known: performance.flows_known?),
          visible: comparison_lines.drop(1).size >= 2,
          collapsible: true
        },
        {
          key: "value_chart",
          title: "portfolios.sections.value_chart",
          partial: "portfolios/value_chart",
          locals: shared_locals.merge(series: statement.value_series(period: period, require_valued_balance: true)),
          visible: true,
          collapsible: true
        },
        # Always visible: a portfolio that sold nothing is told so, where a
        # missing section reads as "this page does not do realised gains".
        {
          key: "realized_gains",
          title: "portfolios.sections.realized_gains",
          partial: "portfolios/realized_gains",
          locals: shared_locals.merge(realized: realized_gains, bars: realized_gains_bars),
          visible: true,
          collapsible: true
        },
        # Always visible, for the reason realised gains are.
        {
          key: "income",
          title: "portfolios.sections.income",
          partial: "portfolios/income",
          locals: shared_locals.merge(income: performance.income, trailing: trailing_performance.income, bars: income_bars,
                                      securities: income_by_security, yields: income_yields, years: income_years, expected: expected_payments,
                                      rate_missing: income_rate_missing?, card_total: kpis[:income]),
          visible: true,
          collapsible: true
        },
        {
          key: "holdings",
          title: "portfolios.sections.holdings",
          partial: "portfolios/holdings",
          locals: shared_locals.merge(rows: holdings_rows, sort: holdings_sort.first, dir: holdings_sort.last, by: by),
          visible: holdings_rows.any?,
          collapsible: true
        },
        {
          key: "accounts",
          title: "portfolios.sections.accounts",
          partial: "portfolios/accounts",
          locals: shared_locals.merge(accounts: accounts_for_cards),
          visible: accounts_for_cards.any?,
          collapsible: true
        },
        {
          key: "allocation",
          title: "portfolios.sections.allocation",
          partial: "portfolios/allocation",
          locals: shared_locals.merge(segments: allocation_segments, by: by, sort: allocation_link_sort.first, dir: allocation_link_sort.last),
          visible: allocation_segments.any?,
          collapsible: true
        },
        # Always visible: with no targets set it is where they are set.
        {
          key: "targets",
          title: "portfolios.sections.targets",
          partial: "portfolios/targets",
          locals: shared_locals.merge(drift: drift, filtered: filtered?),
          visible: true,
          collapsible: true
        },
        {
          key: "x_ray",
          title: "portfolios.sections.x_ray",
          partial: "portfolios/x_ray",
          locals: shared_locals.merge(results: x_ray_results, whole_statement: whole_statement, filtered: filtered?),
          visible: true,
          collapsible: true
        }
      ]
    end

    # The six KPI figures, read from the statement here so the partial only
    # formats them.
    def kpis
      @kpis ||= begin
        {
          value: (statement.portfolio_value_money unless value_unavailable?),
          value_unconvertible: statement.portfolio_value_unconvertible_count,
          day_change: (statement.day_change unless value_unavailable?),
          day_change_coverage: statement.day_change_coverage,
          unrealized: (statement.unrealized_gains_trend unless value_unavailable?),
          unrealized_missing_cost_basis: statement.unrealized_missing_cost_basis_count,
          unrealized_unconvertible: statement.unrealized_unconvertible_count,
          period_return: statement.period_return_trend(period: period),
          period_return_unconvertible: statement.period_return_unconvertible_count(period: period),
          period_return_unpriced: statement.period_return_unpriced_count(period: period),
          net_contributions: (statement.net_contributions(period: period) unless value_unavailable?),
          income: (statement.totals(period: period).total_income unless value_unavailable?)
        }
      end
    end

    # True when no investment account converts into the family currency.
    # Every figure built from converted balances is then a zero that reads as
    # a real one, so the KPI cards based on these accounts
    # show "not enough data" instead.
    def value_unavailable?
      return @value_unavailable if defined?(@value_unavailable)

      @value_unavailable = statement.portfolio_value_unconvertible_count == statement.investment_accounts.size
    end

    # One Portfolio::Performance for the request, so the figures below and
    # the disclosure flags all come from a single computation over a single
    # period rather than from several that could each re-derive it.
    def performance
      @performance ||= statement.performance(period: period)
    end

    # The return figures, read here so the partial only formats. Each may
    # be nil -- a missing rate, fewer than two balance days, or no
    # money-weighted return for a valuation-only scope -- and nil is passed
    # through rather than defaulted, because a zero return and no return are
    # different statements. Sharpe and Sortino are also nil with no risk-free
    # rate set.
    def returns
      @returns ||= {
        twr: performance.time_weighted_return,
        annualized_twr: performance.annualized_time_weighted_return,
        mwr: performance.money_weighted_return,
        annualized_mwr: performance.annualized_money_weighted_return,
        volatility: performance.volatility,
        max_drawdown: performance.max_drawdown,
        sharpe: performance.sharpe,
        sortino: performance.sortino
      }
    end

    # Portfolio::Performance#index_series as the chart draws it.
    #
    # Rounded to two places HERE, because nothing downstream will do it.
    # A chained level is a BigDecimal division result --
    # 112.30000000000000000000000000000311 for an ordinary two-day series
    # -- and Series#display_amount passes a non-Money value through
    # untouched, Trend#as_json emits it raw, and the chart's
    # _extractFormattedValue returns it verbatim. The hover would read
    # every one of those digits. The percentage half is already fine:
    # Trend#percent_formatted rounds it.
    #
    # The levels start after the first day's return, so the base they start
    # from is drawn the day before, where the first day's move starts from.
    def chart_points(levels, base: 100)
      [ { date: levels.first.first - 1, value: base.to_d.round(2) },
        *levels.map { |date, level| { date: date, value: level.round(2) } } ]
    end

    # The whole portfolio's index, then each of its largest accounts' own, as
    # { name:, values: }. An account is measured as a scope of its own: money
    # moved in from another account is a contribution to it, not its return.
    #
    # The portfolio's line is always the first, or there are none: its index can
    # be withheld, or an overdrawn account leave the whole with nothing held.
    #
    # Each account costs a Portfolio::Performance, so they are not computed when
    # the portfolio's own line is missing or there are not two to compare.
    def comparison_lines
      @comparison_lines ||= begin
        accounts = statement.comparison_accounts(period: period)
        whole = held_points(performance)

        if accounts.size < 2 || whole.empty?
          []
        else
          lines = accounts.map { |account| { name: account.name, values: held_points(account_performance(account)) } }
          [ { name: I18n.t("portfolios.comparison.whole_portfolio"), values: whole }, *lines.select { |line| line[:values].any? } ]
        end
      end
    end

    # An index over the days something was held, up to `as_of`. A day nothing
    # was held leaves the level where it was, which drawn would read as a
    # return of 0%, so the line starts at the first held day and breaks, at a
    # nil value, where the holding did.
    def held_points(measured)
      idle = measured.idle_dates.to_set
      level = BigDecimal(100)

      measured.index_series.reject { |date, _level| date > as_of }
        .chunk_while { |(before, _), (after, _)| idle.include?(before) == idle.include?(after) }
        .reject { |run| idle.include?(run.first.first) }
        .flat_map { |run|
          points = chart_points(run, base: level)
          level = run.last.last
          [ *points, { date: run.last.first + 1, value: nil } ]
        }[0...-1].to_a
    end

    # Over the days the portfolio's own line covers. No cut-off date is passed:
    # an account whose history stops before the period does is not one of the
    # comparison's accounts.
    def account_performance(account)
      Portfolio::Performance.new(family: statement.family, account_ids: [ account.id ], period: performance.period, user: statement.user)
    end

    # Portfolio::Drivers#to_h, the form Portfolio::Performance caches.
    def drivers
      @drivers ||= performance.drivers
    end

    # Portfolio::Drivers#reconciles? for the cached hash, at the same tolerance.
    def driver_reconciles?
      drivers[:unexplained].abs <= Portfolio::Drivers.tolerance_for(statement.family.currency)
    end

    # What moved the value, as [key, signed amount], in the order the amounts
    # add up from the opening value to the closing one. Portfolio::Drivers
    # reports fees as a positive amount that reduces the change, so they are
    # negated here. A driver that would print as zero has no row, and the
    # unexplained gap has one only when it is more than a rounding residue.
    def driver_contributions
      @driver_contributions ||= begin
        signed = drivers.slice(:external_net, :composition, :income, :fees, :market, :revaluations, :fx_effect, :unexplained)
        signed[:fees] = -signed[:fees]
        signed.delete(:unexplained) if driver_reconciles?
        precision = Money::Currency.new(statement.family.currency).default_precision
        signed.reject { |_key, amount| amount.round(precision).zero? }.to_a
      end
    end

    # The flow-adjusted index as a Series the time-series chart can draw.
    #
    # Built here rather than in the partial for the same reason the KPI
    # figures are: the view formats, it does not assemble. Built here rather
    # than on Portfolio::Performance because a Series is a presentation shape,
    # and that class stays free of one.
    #
    # `index_series` is [[date, level], ...] rebased on 100, so the values are
    # plain BigDecimals rather than Money. Series passes a non-Money value
    # through untouched (`display_amount`), and the chart's tooltip then reads
    # a level and a percentage change -- which is what an index is, and why
    # this is not the value chart with different numbers in it.
    #
    # from_raw_values demands two values, and a period with one day or none has
    # no line to draw; nil here is what hides the section.
    def index_chart_series
      return @index_chart_series if defined?(@index_chart_series)

      # Size checked before mapping: a period with one point or none has no line
      # to draw, and building the hashes only to discard them is allocation for
      # nothing on a page that renders this on every request.
      levels = performance.index_series
      @index_chart_series =
        if levels.size >= 2
          series = Series.from_raw_values(chart_points(levels))
          # from_raw_values measures the first point against zero, which the
          # tooltip would show as a gain of the whole base. Nothing precedes the
          # base, so it reads as no change. Not a nil trend: the chart's tooltip
          # reads every point's trend.
          first = series.values.first
          first.trend = Trend.new(current: first.value, previous: first.value)
          series
        end
    end

    def realized_gains
      @realized_gains ||= statement.realized_gains(period: period)
    end

    def realized_gains_bars
      month_bars(realized_gains.buckets.map { |bucket| [ bucket.month, bucket.gains, bucket.losses ] })
    end

    # The twelve months ending at `as_of`, whatever period is picked: a yearly
    # figure that moved with the picker would be a different figure in every
    # view. It opens the day after the same date a year earlier.
    def trailing_performance
      @trailing_performance ||= statement.performance(period: year_to(as_of))
    end

    def year_to(date)
      Period.custom(start_date: date.prev_year + 1.day, end_date: date)
    end

    def income_by_security
      @income_by_security ||= Portfolio::IncomeBySecurity.from_income(performance.income)
    end

    # Each listed security's last twelve months of income over what the units
    # held now cost: { security id => fraction }. The twelve months and not the
    # row's own amount, because a yield is a yearly figure and must not move
    # with the period.
    #
    # Today's cost, so a position partly sold in the year reads high and one
    # bought in it reads low.
    #
    # Only income paid into the accounts that hold it now, whose units make up
    # the cost: a closed broker's dividends came from units no longer in it.
    #
    # Absent, never zero, when either side is partial: the security is not held,
    # a position's cost is unknown or in a currency with no rate, an account
    # holding it has a dividend in the year that names no security, only other
    # accounts were paid, or some of the year's income may have dropped out for
    # want of a rate.
    def income_yields
      @income_yields ||= if trailing_performance.rate_missing?
        {}
      else
        held = holdings_rows.index_by { |row| row.security.id }
        unnamed = accounts_with_unnamed_dividends(trailing_by_security)

        income_by_security.rows.each_with_object({}) do |row, yields|
          cost = known_cost(held[row.security.id])
          next unless cost&.positive?

          account_ids = held[row.security.id].positions.map(&:account_id)
          income = trailing_by_security.amount_from(row.security, account_ids)
          yields[row.security.id] = income / cost unless income.zero? || account_ids.intersect?(unnamed)
        end
      end
    end

    # What each listed security paid in the last twelve months and in the twelve
    # before, { security id => { current:, previous: } }. Amounts and no
    # percentage: buying more of a security raises them as a higher dividend does.
    #
    # Absent when some of either year's income may not be in it: a rate is
    # missing, a dividend names no security, or an account that was paid it or
    # holds it now is closed or has no records as old as the earlier year's
    # first day. Absent too when it paid nothing net that year. Older records can
    # still have gaps in them, so the sentence says the amounts are recorded.
    def income_years
      return {} if income_by_security.rows.empty? || trailing_performance.rate_missing?

      # Asked first: working out the earlier year costs far more than this.
      earlier_period = year_to(as_of.prev_year)
      recorded = accounts_recorded_since(earlier_period.start_date)
      return {} if recorded.empty?

      earlier_performance = statement.performance(period: earlier_period)
      return {} if earlier_performance.rate_missing?

      years = [ trailing_by_security, Portfolio::IncomeBySecurity.from_income(earlier_performance.income) ]
      return {} if years.any? { |year| accounts_with_unnamed_dividends(year).any? }

      accounts = years.flat_map(&:rows).group_by { |row| row.security.id }.transform_values { |rows| rows.flat_map(&:events).map(&:account_id) }
      holdings_rows.each { |row| accounts[row.security.id]&.concat(row.positions.map(&:account_id)) }

      income_by_security.rows.each_with_object({}) do |row, compared|
        current, previous = years.map { |year| year.amount_for(row.security) }
        next unless previous.positive? && accounts.fetch(row.security.id).to_set.subset?(recorded)

        compared[row.security.id] = { current: current, previous: previous }
      end
    end

    # Of the accounts still open, those with a record from that day or before.
    # Valuations are not counted: linking an account dates its opening balance
    # two years back, however little history the provider sent.
    def accounts_recorded_since(date)
      Entry.where(account_id: statement.historical_scope.account_ids).where.not(entryable_type: "Valuation").where(date: ..date).distinct.pluck(:account_id).to_set - statement.historical_scope.active_until_dates.keys
    end

    def trailing_by_security
      @trailing_by_security ||= Portfolio::IncomeBySecurity.from_income(trailing_performance.income)
    end

    def accounts_with_unnamed_dividends(income)
      income.unattributed_events.select { |event| event.label == "Dividend" }.map(&:account_id)
    end

    # A held security's cost over every unit of it, in the family currency, or
    # nil when it covers only some of them.
    def known_cost(holdings_row)
      return if holdings_row.nil? || holdings_row.missing_cost_basis || holdings_row.unvalued_positions.positive?

      holdings_row.avg_cost.amount * holdings_row.qty if holdings_row.avg_cost
    end

    # A month whose reversals exceed its payments goes on the second bar, so
    # the first less the second is the period's total.
    def income_bars
      month_bars(performance.income[:buckets].map { |bucket|
        [ bucket[:month].to_date, [ bucket[:amount], 0 ].max, [ -bucket[:amount], 0 ].max ]
      })
    end

    # The next payment of each security held now that pays on a cadence. Read
    # from the entries alone, since three years of daily returns would cost far
    # more than the page's other figures.
    #
    # None while a rate is missing in the last twelve months, whatever period is
    # picked: a payment that dropped out for want of one could be the latest, and
    # an older amount would stand in its place. An older one that dropped out
    # ends its run there. A security has none either while an account holding it
    # has a dividend that names no security and is newer than its last payment
    # there: that could be the one that looks overdue.
    def expected_payments
      return [] if holdings_rows.empty? || trailing_performance.rate_missing?

      history = statement.performance(period: Period.custom(start_date: Portfolio::IncomeCalendar.history_start(as_of), end_date: as_of)).daily_returns
      amounts = history.income_by_security
      paid = Portfolio::IncomeBySecurity.new(amounts: amounts, total: amounts.values.sum, events: Portfolio::Income.new(history).events, reinvested: {})
      unnamed = paid.unattributed_events.select { |event| event.label == "Dividend" }
                    .group_by(&:account_id).values.flat_map { |events| Portfolio::IncomeCalendar.credits_kept(events) }
      holders = holdings_rows.to_h { |row| [ row.security.id, row.positions.map(&:account_id) ] }
      rows = paid.rows.reject do |row|
        # A stock dividend carries no cash, and tax or a reversal is no payment.
        last_paid = row.events.group_by(&:account_id).transform_values { |events| Portfolio::IncomeCalendar.payments_from(events).last&.last_date }.compact
        next true if row.security.cash? || last_paid.empty?

        unnamed.any? do |event|
          holders[row.security.id]&.include?(event.account_id) && event.date > last_paid.fetch(event.account_id, last_paid.values.max)
        end
      end

      Portfolio::IncomeCalendar.new(
        rows: rows,
        positions: holders.flat_map { |security_id, account_ids| account_ids.map { |account_id| [ account_id, security_id ] } },
        as_of: as_of
      ).upcoming
    end

    # Money in a currency with no rate drops out of the totals, so the section
    # says when either window it prints may be short.
    def income_rate_missing?
      performance.rate_missing? || trailing_performance.rate_missing?
    end

    # [month, above, below] rows as the bar chart's payload, whose two series
    # are called income and expense and are both drawn upwards.
    #
    # The chart's labels stop fitting past a year or so of bars, so beyond
    # MAX_BARS months they are summed by quarter, and beyond as many quarters
    # by year. Thirteen, because 365 days touch thirteen months.
    MAX_BARS = 13

    def month_bars(months)
      grouping = %i[month quarter year].find { |unit| unit == :year || months.map { |month, *| month.public_send(:"beginning_of_#{unit}") }.uniq.size <= MAX_BARS }
      several_years = months.map { |month, *| month.year }.uniq.many?
      precision = Money::Currency.new(statement.family.currency).default_precision

      months.group_by { |month, *| month.public_send(:"beginning_of_#{grouping}") }.map do |start, rows|
        {
          date: start,
          label: bar_label(start, grouping),
          short_label: bar_label(start, grouping, short: true, with_year: several_years),
          income: rows.sum { |_month, above, _below| above }.to_f.round(precision),
          expense: rows.sum { |_month, _above, below| below }.to_f.round(precision)
        }
      end
    end

    # `short` is the tick used when the full one does not fit. A month carries
    # its year there only when the bars span more than one, so two Marches can
    # be told apart.
    def bar_label(start, grouping, short: false, with_year: true)
      case grouping
      when :year then start.year.to_s
      when :quarter
        I18n.t("portfolios.month_bars.quarter", quarter: (start.month / 3.0).ceil, year: short ? start.strftime("%y") : start.year)
      else
        I18n.l(start, format: short ? (with_year ? "%b %y" : "%b") : :short_month_year)
      end
    end

    def holdings_rows
      @holdings_rows ||= statement.holdings_table_rows(sort: holdings_sort.first, dir: holdings_sort.last)
    end

    # The sort the statement applies, so the view marks the header the rows
    # are ordered by even when the requested one fell back.
    def holdings_sort
      @holdings_sort ||= InvestmentStatement.holdings_sort(sort, dir)
    end

    def allocation_segments
      @allocation_segments ||= statement.allocation_by(by)
    end

    # The requested holdings sort for the grouping picker's links: checked
    # against the statement's whitelists, but not filled with its fallback, so
    # a page with no sort requested links to none.
    def allocation_link_sort
      [ sort.presence_in(InvestmentStatement::HOLDINGS_SORT_KEYS), dir.presence_in(InvestmentStatement::HOLDINGS_SORT_DIRECTIONS) ]
    end

    # The accounts the cards show, in the viewing user's sidebar order (name,
    # balance or their own), with every record the logo reads (the
    # attachment, the accountable's colour, the provider links and the
    # provider each falls back to) loaded here rather than once per card.
    #
    # They are the statement's own records rather than a second query: the
    # holdings section's weights load the same accounts through the
    # statement, and the page reads them once. So they are sorted here, by
    # AccountOrder as the sidebar sorts its own.
    def accounts_for_cards
      @accounts_for_cards ||= begin
        order = user&.account_order || AccountOrder.default
        accounts = order.sort(statement.investment_accounts.to_a,
                              manual_order: user&.manual_account_order || {},
                              balance: statement.method(:family_balance))
        ActiveRecord::Associations::Preloader.new(records: accounts, associations: CARD_PRELOADS).call
        accounts
      end
    end

    def drift
      @drift ||= Portfolio::Drift.new(whole_statement, user ? Portfolio::AllocationTargets.for(user) : Portfolio::AllocationTargets.new)
    end

    # The thresholds are the user's, so without one there is nothing to check.
    def x_ray_results
      @x_ray_results ||= user ? Portfolio::XRay.new(whole_statement, user: user).results : []
    end

    def filtered?
      !statement.equal?(whole_statement)
    end

    def shared_locals
      { statement: statement, period: period, as_of: as_of }
    end
end
