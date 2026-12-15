require "digest/md5"

class InvestmentStatement
  include Monetizable

  monetize :total_contributions, :total_dividends, :total_interest, :unrealized_gains

  attr_reader :family, :user, :account_scope

  # `account_ids` narrows every figure to those investment accounts, as the
  # portfolio page's account filter does; nil keeps every account the user
  # counts. A settlement account stays in #totals with the accounts it serves
  # (see #totals_account_ids for the one Trade Republic shares).
  def initialize(family, user: nil, account_ids: nil)
    @family = family
    @user = user || Current.user
    @account_scope = account_ids&.map(&:to_s)&.sort
  end

  # Get totals for a specific period
  def totals(period: Period.current_month)
    account_ids = totals_account_ids

    result = totals_query(account_ids: account_ids, date_range: period.date_range)

    PeriodTotals.new(
      contributions: Money.new(result[:contributions], family.currency),
      withdrawals: Money.new(result[:withdrawals], family.currency),
      buys: Money.new(result[:buys], family.currency),
      sells: Money.new(result[:sells], family.currency),
      dividends: Money.new(result[:dividends], family.currency),
      interest: Money.new(result[:interest], family.currency),
      trades_count: result[:trades_count],
      currency: family.currency
    )
  end

  # Net contributions (contributions - withdrawals)
  def net_contributions(period: Period.current_month)
    t = totals(period: period)
    cash = t.contributions - t.withdrawals
    journals = Trade.joins(:entry).where(investment_activity_label: Portfolio::FlowClassifier::TRANSFER_LABEL)
      .where(entries: { account_id: totals_account_ids, amount: 0, date: ..period.end_date })
    return cash unless journals.exists?

    # An earlier journal can first acquire a price in this period. The daily
    # returns query handles that carry, in-scope pairs, splits and dated FX.
    flows = Portfolio::DailyReturns.new(account_ids: totals_account_ids, currency: family.currency, period: period)
    cash + Money.new(flows.net_security_transfers, family.currency)
  end

  # Total portfolio value across all investment accounts. A balance stored as
  # NULL counts as zero.
  def portfolio_value
    investment_accounts.sum { |a| convert_to_family_currency(a.balance || 0, a.currency) }
  end

  def portfolio_value_money
    Money.new(portfolio_value, family.currency)
  end

  # How many investment accounts #portfolio_value leaves out because their
  # currency has no rate into the family currency.
  def portfolio_value_unconvertible_count
    investment_accounts.to_a.count { |a| !convertible?(a.currency) }
  end

  # The currencies with no rate into the family currency in which the
  # allocation drops value: those of the investment accounts with a positive
  # balance or a positive current holding, and those of the positive
  # holdings themselves. An empty or negative account with no holdings, or a
  # closed position, drops nothing, so its currency is not named.
  def unconvertible_currencies
    positive_holdings = current_holdings.select { |h| h.amount.positive? }
    holding_account_ids = positive_holdings.map(&:account_id).to_set
    accounts = investment_accounts.select { |a| (a.balance || 0).positive? || holding_account_ids.include?(a.id) }
    currencies = accounts.map(&:currency) + positive_holdings.map(&:currency)
    currencies.compact.uniq.reject { |currency| convertible?(currency) }.sort
  end

  # Total cash in investment accounts
  def cash_balance
    investment_accounts.sum { |a| convert_to_family_currency(a.cash_balance, a.currency) }
  end

  def cash_balance_money
    Money.new(cash_balance, family.currency)
  end

  # Total holdings value
  def holdings_value
    portfolio_value - cash_balance
  end

  def holdings_value_money
    Money.new(holdings_value, family.currency)
  end

  # All current holdings across investment accounts. Holdings are returned in
  # their native currency; callers that aggregate across accounts must convert
  # to family currency via convert_to_family_currency.
  #
  # Memoized: top_holdings, allocation, unrealized_gains, unrealized_gains_trend,
  # and day_change each call this, so an unmemoized version ran the same
  # DISTINCT ON query up to 5x per dashboard/report request.
  def current_holdings
    @current_holdings ||= Holding::CurrentForInvestmentAccounts
      .new(investment_account_ids)
      .relation
      .includes(:security, :account)
  end

  # current_holdings as an Array, with the average-cost fallback for every
  # holding that has no stored cost basis computed in one query and handed
  # to the holding (Holding.preload_avg_costs), so the roll-up's trends, the
  # unrealized gains and the holdings table do not run
  # Holding#calculate_avg_cost's two queries per holding. Memoized.
  def holdings_with_avg_costs
    @holdings_with_avg_costs ||= current_holdings.to_a.tap { |holdings| Holding.preload_avg_costs(holdings) }
  end

  # Top investments rolled up by security across accounts, ranked by
  # family-currency value. Weight is a share of the valued portfolio,
  # cash included (see weight_denominator).
  # Presence is gated on holdings, not Account#balance, so a stale zero
  # portfolio_value still surfaces real positions. A security held only in
  # currencies with no rate to the family currency is listed last, with no
  # amount, weight or trend; one held partly so is valued at its rated
  # positions.
  def top_holdings(limit: 5)
    rolled_up = holdings_rolled_up_by_security
    return [] if rolled_up.empty?

    total = weight_denominator(rolled_up.sum { |_, value, _| value || 0 })

    # Rank/limit on value first; only then compute cost-basis trends for the
    # rows that will be rendered. The cost basis behind them is preloaded for
    # every holding in one query (holdings_with_avg_costs).
    rolled_up
      .first(limit)
      .map do |security, value, holdings|
        HoldingAllocation.new(
          security: security,
          amount: value && Money.new(value, family.currency),
          weight: weight_of(value, total),
          trend: combined_holding_trend(priced_holdings(holdings)),
          unvalued_positions: holdings.size - valued_holdings(holdings).size
        )
      end
  end

  # Portfolio allocation by security (rolled up across accounts), plus one
  # cash row for the part of each account's balance no holding accounts for,
  # so the weights sum to 100 and every security carries the same weight here
  # as in #top_holdings.
  #
  # The cash row is the account cash every grouping files
  # (`account_cash_total`): per account, balance less holdings, positive
  # only. Not Account#cash_balance, which can be stale or default to the whole
  # balance; and not one residual across the portfolio, which would let one
  # account's margin net against another account's cash.
  #
  # A security with no valued position is listed with no amount or weight,
  # though the allocation segments (#allocation_by) leave it out.
  def allocation
    rolled_up = holdings_rolled_up_by_security
    total = weight_denominator(rolled_up.sum { |_, value, _| value || 0 })

    rows = rolled_up.map do |security, value, holdings|
      HoldingAllocation.new(
        security: security,
        amount: value && Money.new(value, family.currency),
        weight: weight_of(value, total),
        trend: combined_holding_trend(priced_holdings(holdings)),
        unvalued_positions: holdings.size - valued_holdings(holdings).size
      )
    end

    cash = account_cash_total
    if cash.positive?
      rows << HoldingAllocation.new(
        security: nil,
        amount: Money.new(cash, family.currency),
        weight: weight_of(cash, total),
        trend: nil,
        unvalued_positions: 0
      )
    end

    rows
  end

  # Allocation of the portfolio grouped by a classification column of the
  # security, by :account, :currency or :kind (cash, crypto, standard), by the
  # family's own :tag, or by :security (the #allocation roll-up).
  # Every grouping measures the same portfolio: the holdings plus each
  # account's cash -- its balance less its holdings, positive only
  # (`positive_account_cash`) -- placed where the grouping says cash belongs.
  # So every grouping and every level of the drill-down sums to the same
  # total, and weights sum to 100 within rounding. Segments are sorted largest
  # first. Amounts convert to the family currency at the latest rate. A
  # position in a currency with no rate is left out, and so is the cash of an
  # account that holds one (`positive_account_cash`).
  #
  # ALLOCATION_GROUPINGS is the list a picker offers. "tag" is not in it: it
  # joins once it has a label.
  ALLOCATION_GROUPINGS = %w[security asset_class asset_sub_class sector region account currency kind].freeze

  # The bucket a holding falls into when the column it is grouped by is empty.
  # It is a real segment, not a gap, so a portfolio of unclassified securities
  # is told it has nothing classified yet rather than handed an empty list.
  UNCLASSIFIED = "unclassified".freeze

  # Where account cash and cash securities are filed: the asset class and the
  # sub-class a cash balance belongs to. Values from Security::ASSET_CLASSES
  # and Security::ASSET_SUB_CLASSES.
  CASH_ASSET_CLASS = "liquidity".freeze
  CASH_SUB_CLASS = "cash".freeze

  # One level down from a classification segment: asset class -> sub-class ->
  # positions. Security, sector, region, account, currency, kind and tag do not
  # nest, so they return [].
  #
  # `parent` is the asset class the sub-class was reached through. A sub-class
  # name such as `unclassified` repeats across asset classes, so without it the
  # bottom level would list other classes' positions too.
  def allocation_children(by, bucket, parent: nil)
    case by.to_s
    when "asset_class" then allocation_sub_classes_within(bucket)
    when "asset_sub_class" then allocation_holdings_within(:asset_sub_class, bucket, CASH_SUB_CLASS, parent: parent)
    else []
    end
  end

  # Anything that is not another grouping, a missing one included, is the
  # security roll-up, so a grouping name taken from a query string cannot raise
  # and a request without one shows the default.
  def allocation_by(by)
    case by.to_s
    when "account" then allocation_by_account
    when "currency" then allocation_by_currency
    when "kind" then allocation_by_kind
    when "asset_class" then allocation_by_classification(:asset_class, cash_bucket: CASH_ASSET_CLASS)
    when "asset_sub_class" then allocation_by_classification(:asset_sub_class, cash_bucket: CASH_SUB_CLASS)
    when "sector" then allocation_by_classification(:sector)
    when "region" then allocation_by_classification(:region)
    when "tag" then allocation_by_tag
    else allocation_by_security
    end
  end

  # Every security the family holds as one row, with its positions across
  # accounts, sorted for a holdings table. Built from the preloaded
  # current_holdings (holdings_with_avg_costs) and previous_holdings, so the
  # query count does not grow with the number of holdings.
  #
  # Cost basis and unrealised P&L cover the positions whose Holding#avg_cost
  # is known -- a stored cost basis, or the average of the purchases -- and a
  # row with any position outside them is flagged missing_cost_basis. Weights
  # share top_holdings' denominator.
  #
  # sort: one of HOLDINGS_SORT_KEYS; dir: "asc" or "desc". Each falls back on
  # its own -- an unknown sort to "value", an unknown dir to "desc" -- so the
  # query string cannot raise and a valid half of it is kept.
  HOLDINGS_SORT_KEYS = %w[value weight return day_change name].freeze
  HOLDINGS_SORT_DIRECTIONS = %w[asc desc].freeze

  # The [sort, dir] #holdings_table_rows actually applies, so a caller can
  # show the table's headers the order its rows are in.
  def self.holdings_sort(sort, dir)
    [
      HOLDINGS_SORT_KEYS.include?(sort.to_s) ? sort.to_s : "value",
      HOLDINGS_SORT_DIRECTIONS.include?(dir.to_s) ? dir.to_s : "desc"
    ]
  end

  def holdings_table_rows(sort: "value", dir: "desc")
    rolled_up = holdings_rolled_up_by_security
    return [] if rolled_up.empty?

    total = weight_denominator(rolled_up.sum { |_, value, _| value || 0 })

    rows = rolled_up.map do |security, value, positions|
      build_holdings_table_row(security, value, positions, total)
    end

    sort_holdings_table_rows(rows, sort: sort, dir: dir)
  end

  STALE_PRICE_AFTER_DAYS = 5
  DATA_QUALITY_KINDS = %i[missing_cost_basis stale_price provider negative_position].freeze
  DataQualityIssue = Data.define(:kind, :holding, :security, :detail, :account)

  # Holdings the user should look at before trusting the figures: no cost
  # basis anywhere (Holding#avg_cost is nil: nothing stored and nothing the
  # trades can compute, by the same rules the holdings tab applies), a
  # provider that is not healthy, or, where the provider is healthy, a last
  # quote dated more than STALE_PRICE_AFTER_DAYS before as_of or none on or
  # before it. A quote is a non-zero price row, or the price a provider
  # wrote on a holding it synced. Cash securities are never flagged. Issues
  # sort by kind, ticker, security and account, so ties keep their order
  # between requests. The cost bases come from the batched preload and the
  # quote dates from two queries, so the list is bounded regardless of the
  # number of holdings. A position that went below zero on any day
  # (Account#negative_positions, the account page's warning) is flagged even
  # once it recovered, so it reads a few queries per investment account.
  # `as_of` is the price cut-off only; the holdings are today's.
  def data_quality_issues(as_of: Date.current)
    as_of = as_of.to_date
    holdings = holdings_with_avg_costs

    issues = []

    investment_accounts.each do |account|
      account.negative_positions.each do |position|
        issues << DataQualityIssue.new(kind: :negative_position, holding: nil, security: position.security, detail: position, account: account)
      end
    end

    holdings.each do |holding|
      next if holding.security.cash?

      if holding.avg_cost.nil?
        issues << DataQualityIssue.new(kind: :missing_cost_basis, holding: holding, security: holding.security, detail: nil, account: holding.account)
      end
    end

    holdings.map(&:security).uniq.each do |security|
      next if security.cash?

      status = security.provider_status
      if status != :ok
        issues << DataQualityIssue.new(kind: :provider, holding: nil, security: security, detail: status, account: nil)
        next
      end

      latest = latest_quote_dates(as_of)[security.id]
      if latest.nil? || latest < as_of - STALE_PRICE_AFTER_DAYS
        issues << DataQualityIssue.new(kind: :stale_price, holding: nil, security: security, detail: latest, account: nil)
      end
    end

    issues.sort_by do |issue|
      [ DATA_QUALITY_KINDS.index(issue.kind), issue.security.ticker.to_s, issue.security.id.to_s, issue.account&.id.to_s,
        issue.holding&.id.to_s ]
    end
  end

  # Unrealized gains across all holdings, summed in family currency
  def unrealized_gains
    holdings_with_avg_costs.sum do |holding|
      trend = holding.trend
      trend ? convert_to_family_currency(trend.value, holding.currency) : 0
    end
  end

  # Total contributions (all time) - returns numeric for monetize
  def total_contributions
    all_time_totals.contributions&.amount || 0
  end

  # Total dividends (all time) - returns numeric for monetize
  def total_dividends
    all_time_totals.dividends&.amount || 0
  end

  # Total interest (all time) - returns numeric for monetize
  def total_interest
    all_time_totals.interest&.amount || 0
  end

  def unrealized_gains_trend
    holdings = holdings_with_avg_costs
    return nil if holdings.empty?

    # Only include holdings with known cost basis in the calculation, and a
    # currency that converts: one without a rate would add zero to both legs.
    holdings_with_cost_basis = holdings.select { |h| h.avg_cost && convertible?(h.currency) }
    return nil if holdings_with_cost_basis.empty?

    current = holdings_with_cost_basis.sum do |h|
      convert_to_family_currency(h.amount, h.currency)
    end
    previous = holdings_with_cost_basis.sum do |h|
      convert_to_family_currency(h.qty * h.avg_cost.amount, h.currency)
    end

    Trend.new(
      current: Money.new(current, family.currency),
      previous: Money.new(previous, family.currency)
    )
  end

  # How many holdings #unrealized_gains_trend leaves out for want of a cost
  # basis, by the rule #data_quality_issues flags them with.
  def unrealized_missing_cost_basis_count
    holdings_with_avg_costs.count { |holding| !holding.security.cash? && holding.avg_cost.nil? }
  end

  # How many holdings with a cost basis #unrealized_gains_trend leaves out
  # because their currency has no rate into the family currency.
  def unrealized_unconvertible_count
    holdings_with_avg_costs.count { |holding| holding.avg_cost && !convertible?(holding.currency) }
  end

  # How many investment accounts #period_return_trend leaves out of the
  # period because a balance it reads has no rate into the family currency.
  # Zero when everything converts, which is the ordinary case.
  def period_return_unconvertible_count(period: Period.current_month)
    period_return_unconvertible_account_ids(period).length
  end

  # How many investment accounts #period_return_trend leaves out of the
  # period because what a first row opened holding is unknown: a journal out
  # with nothing to price it that day. One already counted by
  # #period_return_unconvertible_count is not counted again.
  def period_return_unpriced_count(period: Period.current_month)
    (period_return_unpriced_journal_account_ids(period) - period_return_unconvertible_account_ids(period)).length
  end

  # An account with a balance in a currency that has no rate into the family
  # currency is left out of both legs, so the start value and the flows cover
  # the same accounts, and so is one whose opening is unknown.
  # #period_return_unconvertible_count and #period_return_unpriced_count say
  # how many were left out, so a caller can show the figure as partial.
  def period_return_trend(period: Period.current_month)
    currency = family.currency
    account_ids = investment_account_ids - period_return_unconvertible_account_ids(period) -
                  period_return_unpriced_journal_account_ids(period)
    return nil if account_ids.empty?

    # An account's first-ever row that opens with nothing in
    # start_non_cash_balance books the positions it held at the open as
    # net_market_flows. They arrived, so only the gain on the units traded that
    # day counts: those units at the day's price, less what the day's buys and
    # sales moved (see openings_by_date in Portfolio::DailyReturns), priced as
    # #period_return_opening_trades_sql prices them.
    absolute_return = ActiveRecord::Base.connection.select_value(
      splice_opening_trade_rate(ActiveRecord::Base.sanitize_sql_array([
        <<~SQL.squish,
          SELECT COALESCE(SUM(
            CASE WHEN opening.first_row
                 THEN COALESCE(traded.value, 0) - (b.non_cash_inflows - b.non_cash_outflows)
                 ELSE b.net_market_flows
            END * #{ExchangeRate.rate_sql(from: "b.currency", to: ":currency", on: "b.date")}), 0)
          FROM balances b
          JOIN accounts a ON a.id = b.account_id
          CROSS JOIN LATERAL (
            SELECT #{period_return_first_row_sql} AS first_row
          ) opening
          LEFT JOIN (
            SELECT ot.account_id, ot.date,
                   SUM(ot.local_value * CASE WHEN ot.stored_rate IS NOT NULL
                                             THEN ot.stored_rate
                                             ELSE #{Portfolio::DailyReturns.entry_rate_lookup("ot.price_currency", "ot.date", to: "ot.account_currency")}
                                        END) AS value
            FROM (#{period_return_opening_trades_sql}) ot
            GROUP BY ot.account_id, ot.date
          ) traded ON traded.account_id = b.account_id AND traded.date = b.date
          WHERE a.id IN (:account_ids)
            AND a.family_id = :family_id
            AND a.status IN ('draft', 'active')
            AND b.date BETWEEN :start_date AND :end_date
        SQL
        {
          currency: currency,
          account_ids: account_ids,
          family_id: family.id,
          start_date: period.date_range.begin,
          end_date: period.date_range.end
        }
      ]))
    ).to_d

    period_start = period.date_range.begin

    # Single query for all accounts' most recent pre-period balance (strict < to avoid
    # double-counting the first day's net_market_flows in both the denominator and absolute_return).
    # FX conversion is done in SQL (matching absolute_return) so balance rows whose currency
    # differs from the account's current currency (e.g. after a currency change) are still picked up.
    start_value = ActiveRecord::Base.connection.select_value(
      ActiveRecord::Base.sanitize_sql_array([
        <<~SQL.squish,
          SELECT COALESCE(SUM(b.end_balance * #{ExchangeRate.rate_sql(from: "b.currency", to: ":currency", on: ":period_start")}), 0)
          FROM accounts a
          INNER JOIN balances b ON b.account_id = a.id
          INNER JOIN (
            SELECT b2.account_id, MAX(b2.date) AS max_date
            FROM balances b2
            WHERE b2.account_id IN (:account_ids)
              AND b2.date < :period_start
            GROUP BY b2.account_id
          ) latest ON latest.account_id = b.account_id AND b.date = latest.max_date
          WHERE a.id IN (:account_ids)
            AND a.family_id = :family_id
            AND a.status IN ('draft', 'active')
        SQL
        { account_ids: account_ids, period_start: period_start, family_id: family.id, currency: currency }
      ])
    ).to_d

    return nil if start_value.zero?

    Trend.new(
      current: Money.new(start_value + absolute_return, currency),
      previous: Money.new(start_value, currency)
    )
  end

  # Portfolio value (cash + holdings) over the period, in family currency.
  #
  # Charted from the *historical* account scope, so a disabled broker keeps its
  # history up to its cut-off date. The last point therefore diverges from
  # #portfolio_value (visible accounts only) whenever a disabled account still
  # carries a non-zero balance. See HistoricalScope for the rationale.
  def value_series(period: Period.last_30_days, require_valued_balance: false)
    if require_valued_balance
      fetch_series(:valued_balance, period) { |builder| builder.balance_series(require_valued_balance: true) }
    else
      fetch_series(:value, period) { |builder| builder.balance_series }
    end
  end

  # Holdings-only value (portfolio value minus cash) over the period.
  def holdings_value_series(period: Period.last_30_days)
    fetch_series(:holdings_value, period) { |builder| builder.holdings_balance_series }
  end

  # Unrealized gains (market value minus cost basis) over the period.
  def gains_series(period: Period.last_30_days)
    fetch_series(:gains, period) { |builder| builder.gains_series }
  end

  def historical_scope
    @historical_scope ||= HistoricalScope.new(family, user: user, account_ids: account_scope)
  end

  # The snapshot before each current holding, keyed by the current holding's
  # id: the latest row for the same account, security and currency dated
  # before the current row, which is what Holding#day_change compares
  # against. One query for every holding rather than one per holding, so a
  # page that lists every position does not issue a query per row. Memoized
  # like current_holdings.
  def previous_holdings
    @previous_holdings ||= begin
      current_ids = current_holdings.map(&:id)

      if current_ids.any?
        # Keyed by the current holding, not by account and security: a provider
        # can report one security in two currencies, and each current row has
        # its own previous snapshot in its own currency.
        Holding.find_by_sql([ <<~SQL.squish, { current_ids: current_ids } ]).index_by(&:current_holding_id)
          SELECT prior.*, current_holdings.id AS current_holding_id
          FROM holdings current_holdings
          JOIN LATERAL (
            SELECT holdings.*
            FROM holdings
            WHERE holdings.account_id = current_holdings.account_id
              AND holdings.security_id = current_holdings.security_id
              AND holdings.currency = current_holdings.currency
              AND holdings.date < current_holdings.date
            ORDER BY holdings.date DESC
            LIMIT 1
          ) prior ON TRUE
          WHERE current_holdings.id IN (:current_ids)
        SQL
      else
        {}
      end
    end
  end

  # Day change for one current holding against its previous snapshot, in the
  # holding's currency, or nil without a prior snapshot. Same result as
  # Holding#day_change, without its per-holding query.
  def holding_day_change(holding)
    return nil unless holding.amount_money

    previous = previous_holdings[holding.id]
    return nil unless previous&.amount_money

    Trend.new(current: holding.amount_money, previous: previous.amount_money)
  end

  # Day change across portfolio, summed in family currency
  def day_change
    changes = day_change_legs

    return nil if changes.empty?

    Trend.new(
      current: Money.new(changes.sum { |c, _| c }, family.currency),
      previous: Money.new(changes.sum { |_, p| p }, family.currency)
    )
  end

  # [covered, total]: how many current holdings #day_change sums, against how
  # many there are. A holding without an amount or a previous snapshot, or in
  # a currency with no rate into the family currency, is left out of it.
  def day_change_coverage
    [ day_change_legs.size, current_holdings.to_a.size ]
  end

  # Time- and money-weighted returns, volatility, drawdown and the drivers
  # breakdown for the family's investment accounts over `period`.
  #
  # The engine is read-only and cached, so it is safe from a GET.
  #
  # ACCOUNT SCOPE. The *historical* scope, matching #value_series and the
  # net-worth series: a closed or disabled account keeps its history up to its
  # cut-off date instead of vanishing from the return. Returns and the value
  # chart are measured over the same accounts -- the alternative let a family
  # that closed a large account see a return history contradicting its own
  # chart.
  #
  # `active_until_dates` is what carries the cut-off: Portfolio::DailyReturns
  # stops counting an account's balances and flows after its date, so the
  # account contributes the days it was real and nothing after.
  #
  # The default period is the family's month, which starts on its custom
  # month-start day when it has one (`Period.current_month_for`), as the
  # period picker's default does.
  #
  # The family's risk-free rate is stored in percent; the engine reads a
  # fraction, and nil (none set) as no Sharpe or Sortino.
  def performance(period: Period.current_month_for(family))
    Portfolio::Performance.new(
      family: family,
      account_ids: historical_scope.account_ids,
      period: period,
      user: user,
      active_until_dates: historical_scope.active_until_dates,
      risk_free_rate: family.risk_free_rate_percent && family.risk_free_rate_percent / 100
    )
  end

  # What return method each account's data can support, keyed by account id.
  # Callers must not quote a figure an account's scope does not support.
  #
  # Same historical scope as #performance, and for the same reason: an account
  # whose history is inside the aggregate return must have a scope a reader can
  # look up, or the per-account breakdown silently omits a contributor to the
  # total it sits beside.
  def return_scopes(period: Period.current_month_for(family))
    Portfolio::ReturnScope.resolve_all(
      accounts: historical_scope.accounts, period: period,
      active_until_dates: historical_scope.active_until_dates
    )
  end

  # Realised profit and loss over the period, by the month it was crystallised.
  #
  # Same historical scope, and for the same reason #performance gives: a
  # realised-P&L timeline printed beside a return figure must be measured over
  # the same accounts, or the two quietly describe different portfolios.
  def realized_gains(period: Period.current_month_for(family))
    Portfolio::RealizedGains.new(
      accounts: historical_scope.accounts,
      period: period,
      currency: family.currency,
      active_until_dates: historical_scope.active_until_dates
    )
  end

  # The accounts worth comparing with the whole portfolio over the period: the
  # largest `limit` by their value on its last day, in the family currency.
  #
  # From the historical scope, as #performance is, less any account whose
  # history stops before that day. Such an account counts in the portfolio's
  # return, but its line would end before the one it is compared with.
  #
  # Less, too, any account a line cannot be drawn for: fewer than two days of
  # balances in the period, which support no return, or nothing held on any.
  #
  # An account whose currency has no stored rate cannot be ranked and comes
  # after every one that can: zero is a value, not knowing is not. Name and then
  # id settle a tie, so the same accounts come back every time.
  #
  # A fixed number of queries, whatever the number of accounts, and none that
  # asks a provider for a rate: this runs in a page view.
  def comparison_accounts(period:, limit: 5)
    closing_date = [ period.end_date, Date.current ].min
    cutoffs = historical_scope.active_until_dates
    open = historical_scope.accounts.reject { |account| cutoffs[account.id]&.before?(closing_date) }
    drawable = balances_in_own_currency(open).where(date: period.date_range).group(:account_id)
      .having("COUNT(*) >= 2 AND BOOL_OR(balances.start_balance > 0 OR balances.end_balance > 0)").pluck(:account_id)
    candidates = open.select { |account| drawable.include?(account.id) }
    return candidates.first(limit) if candidates.size < 2

    values = closing_values(candidates, closing_date)

    candidates.sort_by { |account|
      value = values[account.id]
      [ value ? 0 : 1, -(value || 0), account.name, account.id ]
    }.first(limit)
  end

  # Investment accounts
  def investment_accounts
    @investment_accounts ||= account_scope ? all_investment_accounts.where(id: account_scope) : all_investment_accounts
  end

  # An account's balance in the family's currency, at today's rate, as the
  # sidebar's balance order reads it; 0 when the currency has no rate.
  def family_balance(account)
    convert_to_family_currency(account.balance, account.currency)
  end

  private
    # Two layers of caching, mirroring BalanceSheet::NetWorthSeriesBuilder:
    # Rails.cache across requests, plus a per-instance memo so a single
    # dashboard render that asks for the same series twice runs one query.
    #
    # Every series is trimmed to the first date any linked account in the
    # scope has history for: the balance rows before a broker's first snapshot
    # are zeros, and charting them shows a portfolio that appears from nothing
    # on the day the connection was made. The earliest start, not the common
    # one, so linking a new broker does not erase the history of an older
    # one, open or closed. A period that ends before that start has nothing
    # to chart, and its series is empty.
    def fetch_series(kind, period)
      @series_cache ||= {}
      @series_cache[[ kind, period.start_date, period.end_date ]] ||= Rails.cache.fetch(series_cache_key(kind, period)) do
        series = yield(series_builder(period))
        trimmed = Balance::LinkedInvestmentSeriesNormalizer.trim_to_supported_history(
          series,
          account_ids: historical_scope.account_ids,
          history_start: series_history_start
        )
        trimmed.equal?(series) && before_supported_history?(series) ? empty_series(series) : trimmed
      end
    end

    # The trim hands a series back untrimmed when none of its points reach the
    # supported start, as well as when it starts on or after it.
    def before_supported_history?(series)
      return false if series.values.empty?

      start_date = Balance::LinkedInvestmentSeriesNormalizer.supported_history_start_for(historical_scope.account_ids, series_history_start)
      start_date.present? && series.values.last.date < start_date
    end

    def empty_series(series)
      Series.new(
        start_date: series.start_date,
        end_date: series.end_date,
        interval: series.interval,
        values: [],
        favorable_direction: series.favorable_direction
      )
    end

    # The trim fetch_series applies, read by its cache key too, so a series
    # cached under one trim is never served under another.
    def series_history_start
      :earliest
    end

    def series_builder(period)
      Balance::ChartSeriesBuilder.new(
        account_ids: historical_scope.account_ids,
        account_active_until_dates: historical_scope.active_until_dates,
        currency: family.currency,
        period: period,
        favorable_direction: "up"
      )
    end

    # Beyond the family key (sync time and accounts.updated_at), the key
    # carries a version for each table the series reads that can change
    # without a sync or an account write:
    #
    # - shares (every kind): revoking a share deletes a row, which changes
    #   neither maximum(:updated_at) nor accounts.updated_at, and a key built
    #   from those alone would keep serving a series that still counts the
    #   revoked account.
    # - holdings (every kind): the gains series reads holdings.cost_basis,
    #   which a manual cost-basis edit, an unlock or a security remap
    #   rewrites in place. Every series is also trimmed to the supported
    #   history start, which provider holdings' dates and securities
    #   decide, so deleting or remapping a holding can move the value and
    #   holdings-value charts' first date without a sync.
    # - exchange rates (every kind): every series is converted to the family
    #   currency, and the exchange-rate job stores or backfills a rate
    #   without a sync or an account write, as the net worth series' keys
    #   allow for.
    # - the history trim (every kind): it decides the series' first point, and
    #   nothing else in the key moves when only the trim does.
    # - the date format and locale (every kind): a cached series holds its
    #   formatted date strings.
    #
    # The family currency and the accounts' status version come from
    # family.build_cache_key.
    def series_cache_key(kind, period)
      key = [
        "investment_statement_#{kind}_series",
        # "own-history" marks the trim that keeps the history of an account
        # with no provider history (manual, or valuations only), so a series
        # cached under a trim that cut it is not served again. "empty-before"
        # marks the empty series for a period before any history, which was
        # cached as zeros. "user-activity" marks the trim that keeps the
        # entries a user imported or entered before the provider's history.
        "start-#{series_history_start}-own-history-empty-before-user-activity",
        ("accounts-#{Digest::MD5.hexdigest(account_scope.join(","))}" if account_scope),
        user&.id,
        ExchangeRate::CONVERSION_CACHE_VERSION,
        ExchangeRate.updated_at_version,
        family.date_format,
        I18n.locale,
        shares_version,
        holdings_version,
        period.start_date,
        period.end_date
      ].compact.join("_")

      family.build_cache_key(key, invalidate_on_data_updates: true)
    end

    # Memoized: one instance builds a key per series kind it is asked for,
    # and the versions need not be re-queried between them.
    def shares_version
      return nil unless user

      @shares_version ||= begin
        shares = AccountShare.where(user: user)
        "#{shares.count}-#{shares.maximum(:updated_at)&.to_f || 0}"
      end
    end

    # Count plus latest timestamp over the holdings the series can read, so a
    # cost-basis edit, unlock or remap (rows rewritten in place) and a
    # deletion (a row gone, timestamps unchanged) each move every series key.
    def holdings_version
      @holdings_version ||= begin
        # The provider-linked count covers an unlink, which clears
        # account_provider_id with update_all and leaves updated_at alone,
        # yet moves the supported-history trim that reads that column.
        count, linked, latest = Holding.where(account_id: historical_scope.account_ids)
          .pick(Arel.sql("COUNT(*), COUNT(account_provider_id), MAX(updated_at)"))
        "#{count}-#{linked}-#{latest&.to_f || 0}"
      end
    end

    # Today's rates for every currency present on the family's investment
    # accounts and their holdings. Mirrors BalanceSheet::AccountTotals#exchange_rates.
    def exchange_rates
      @exchange_rates ||= begin
        account_currencies = investment_accounts.map(&:currency)
        holding_currencies = Holding.where(account_id: investment_account_ids).distinct.pluck(:currency)
        foreign = (account_currencies + holding_currencies)
                    .compact
                    .uniq
                    .reject { |c| c == family.currency }
        ExchangeRate.rates_for(foreign, to: family.currency, date: Date.current)
      end
    end

    # Each account's last balance on or before the date, in the family currency
    # at a stored rate: { account_id => amount }, nil without one.
    def closing_values(accounts, date)
      connection = Balance.connection
      rate = ExchangeRate.rate_sql(from: "balances.currency", to: connection.quote(family.currency), on: "DATE #{connection.quote(date)}")

      balances_in_own_currency(accounts).where(date: ..date).order(:account_id, date: :desc)
        .pluck(Arel.sql("DISTINCT ON (balances.account_id) balances.account_id"), Arel.sql("balances.end_balance * (#{rate})"))
        .to_h
    end

    # Rows left in another currency by a currency change do not count.
    def balances_in_own_currency(accounts)
      Balance.joins(:account).where(account_id: accounts.map(&:id)).where("balances.currency = accounts.currency")
    end

    # Unwrap Money first because this codebase's Money (lib/money.rb) ignores
    # the currency arg of `Money.new` when the payload is already a Money, and
    # `Money * numeric` preserves the source currency — so multiplying a
    # foreign-currency Money by a rate would FX-scale the amount but keep the
    # wrong currency label, corrupting downstream sums.
    #
    # A currency with no rate at all converts to 0: the amount is left out of
    # every sum here rather than counted at 1. Both sides of a trend
    # come from the same holding, so they drop out together.
    def convert_to_family_currency(amount, from_currency)
      return amount if amount.nil?
      numeric = amount.is_a?(Money) ? amount.amount : amount
      rate = family_rate(from_currency)
      rate ? numeric * rate : 0
    end

    # The one test for whether a currency converts: 1 for the family currency,
    # the latest stored rate otherwise, nil when there is none.
    def family_rate(currency)
      currency == family.currency ? 1 : exchange_rates[currency]
    end

    # Positions with a value in the family currency.
    def valued_holdings(holdings)
      holdings.select { |holding| family_rate(holding.currency) }
    end

    # Valued positions with a positive amount. A zero amount is more often a
    # missing price than a worthless holding, so it is kept out of returns.
    def priced_holdings(holdings)
      valued_holdings(holdings).select { |holding| holding.amount.positive? }
    end

    # Whether #convert_to_family_currency has a rate for `currency`, rather
    # than counting it at zero.
    def convertible?(currency)
      !family_rate(currency).nil?
    end

    # Each current holding's day change legs in family currency, for the
    # holdings that have a previous snapshot and a currency that converts.
    # Memoized.
    def day_change_legs
      @day_change_legs ||= current_holdings.to_a.filter_map do |h|
        next nil unless convertible?(h.currency)
        t = holding_day_change(h)
        next nil unless t
        [
          convert_to_family_currency(t.current.amount, h.currency),
          convert_to_family_currency(t.previous.amount, h.currency)
        ]
      end
    end

    def all_time_totals
      @all_time_totals ||= totals(period: Period.all_time)
    end

    PeriodTotals = Data.define(:contributions, :withdrawals, :buys, :sells, :dividends, :interest, :trades_count, :currency) do
      def net_flow
        contributions - withdrawals
      end

      def total_income
        dividends + interest
      end
    end

    # `security` is nil only for the cash row #allocation appends.
    HoldingAllocation = Data.define(:security, :amount, :weight, :trend, :unvalued_positions) do
      def cash? = security.nil?
      def ticker = cash? ? CASH_TICKER : security.ticker
      def name = cash? ? I18n.t("models.investment_statement.cash") : (security.name.presence || ticker)
      def amount_money = amount
    end

    CASH_TICKER = "CASH".freeze

    AllocationSegment = Data.define(:id, :name, :amount, :weight)

    # Each account's holdings plus its cash, by the rule every other grouping
    # files cash by. Not Account#balance: an account below its holdings (margin,
    # or a stale zero balance) would otherwise show less than it holds, or drop
    # out of the grouping altogether.
    # The #allocation rows as segments, without the per-security trend a
    # segment does not carry. build_segments' total is the valued holdings
    # plus account_cash_total, which is weight_denominator, so each weight
    # matches #allocation's. A security with no valued position has a nil
    # value and no segment; #allocation still lists it.
    def allocation_by_security
      segments = holdings_rolled_up_by_security.map do |security, value, _holdings|
        [ security.id, security.name.presence || security.ticker, value ]
      end
      segments << [ "cash", I18n.t("models.investment_statement.cash"), account_cash_total ]
      build_segments(segments)
    end

    def allocation_by_account
      cash = positive_account_cash.to_h { |account, value| [ account.id, value ] }
      segments = investment_accounts.map do |account|
        [ account.id, account.name, account_holdings_totals[account.id] + cash.fetch(account.id, 0) ]
      end
      build_segments(segments)
    end

    # Value by the currency each holding is priced in, plus each account's
    # cash (`positive_account_cash`) in the account's currency. Reads
    # `allocatable_holdings` so a corrupt negative row cannot net against a good
    # one here while the drill-down below drops it.
    def allocation_by_currency
      grouped = Hash.new(0)
      allocatable_holdings.each { |holding| grouped[holding.currency] += convert_to_family_currency(holding.amount, holding.currency) }
      positive_account_cash.each { |account, value| grouped[account.currency] += value }
      build_segments(grouped.map { |currency, value| [ currency, currency, value ] })
    end

    # Value by what kind of instrument each holding is -- cash, crypto or a
    # standard security -- from the security's own flags, with each account's
    # cash (`positive_account_cash`) under cash. Reads `allocatable_holdings` for the
    # same reason as `allocation_by_currency`.
    def allocation_by_kind
      grouped = Hash.new(0)
      allocatable_holdings.each do |holding|
        kind = if holding.security.cash? then "cash"
        elsif holding.security.crypto? then "crypto"
        else "standard"
        end
        grouped[kind] += convert_to_family_currency(holding.amount, holding.currency)
      end
      grouped["cash"] += account_cash_total if account_cash_total.positive?
      build_segments(grouped.map { |kind, value| [ kind, kind, value ] })
    end

    # One shape for all four classification groupings: read the column off the
    # security, fall back to UNCLASSIFIED, and place each account's cash
    # (`positive_account_cash`) where that grouping says it belongs.
    #
    # `cash_bucket` is the argument that matters. Cash is not a holding -- it
    # sits on the account -- so every grouping has to say where it goes, and
    # the honest answer differs. A cash balance IS liquidity, and IS cash as a
    # sub-class. It has no sector and no region, so for those it falls to
    # UNCLASSIFIED rather than being invented into someone's slice.
    def allocation_by_classification(column, cash_bucket: nil)
      grouped = Hash.new(0)

      allocatable_holdings.each do |holding|
        value = convert_to_family_currency(holding.amount, holding.currency)
        grouped[classification_bucket(holding.security, column, cash_bucket)] += value
      end

      grouped[cash_bucket || UNCLASSIFIED] += account_cash_total if account_cash_total.positive?

      build_segments(grouped.map { |bucket, value| [ bucket, bucket, value ] })
    end

    # Value by the family's own tags. A security can carry several, so a holding
    # is split equally between its tags: counting it once per tag would make the
    # segments sum to more than the portfolio. The last tag by name takes the
    # remainder, so the parts sum to the holding exactly.
    #
    # An untagged holding and account cash, which has no tag, are UNCLASSIFIED.
    def allocation_by_tag
      grouped = Hash.new(0)
      names = { UNCLASSIFIED => UNCLASSIFIED }
      tags = tags_by_security

      allocatable_holdings.each do |holding|
        value = convert_to_family_currency(holding.amount, holding.currency)
        *others, last = tags[holding.security_id]

        if last.nil?
          grouped[UNCLASSIFIED] += value
          next
        end

        share = value / (others.size + 1)
        others.each { |tag| grouped[tag.id] += share }
        grouped[last.id] += value - share * others.size
        [ *others, last ].each { |tag| names[tag.id] = tag.name }
      end

      grouped[UNCLASSIFIED] += account_cash_total if account_cash_total.positive?

      build_segments(grouped.map { |key, value| [ key, names[key], value ] })
    end

    # The family's tags on each held security, by name. Read from `family.tags`
    # because the security row is shared, so its taggings include other
    # families' tags. One query for the portfolio.
    def tags_by_security
      family.tags
        .joins(:taggings)
        .where(taggings: { taggable_type: "Security", taggable_id: allocatable_holdings.map(&:security_id).uniq })
        .alphabetically
        .select("tags.*", "taggings.taggable_id AS security_id")
        .group_by(&:security_id)
    end

    # Sub-classes inside one asset class. Cash is carried here too: it belongs
    # to `liquidity`/`cash`, so expanding Liquidity has to show it rather than
    # an empty list that contradicts the parent row's amount.
    def allocation_sub_classes_within(asset_class)
      grouped = Hash.new(0)

      holdings_classified_as(:asset_class, asset_class, CASH_ASSET_CLASS).each do |holding|
        bucket = classification_bucket(holding.security, :asset_sub_class, CASH_SUB_CLASS)
        grouped[bucket] += convert_to_family_currency(holding.amount, holding.currency)
      end

      grouped[CASH_SUB_CLASS] += account_cash_total if asset_class == CASH_ASSET_CLASS && account_cash_total.positive?

      build_segments(grouped.map { |bucket, value| [ bucket, bucket, value ] })
    end

    # The bottom of the ladder. Named by security so the row reads as a position
    # rather than as another bucket.
    #
    # It lists one row per security, summed in the family currency, and adds the
    # account cash the parent counts (`account_cash_rows`), so at every level a
    # bucket's positions sum to the bucket.
    def allocation_holdings_within(column, bucket, cash_bucket = nil, parent: nil)
      cash_rows = account_cash_rows(bucket, cash_bucket, parent)

      # One row per security: `current_holdings` has a row per account, so a
      # security held in several accounts, in any currencies, is summed here.
      grouped = Hash.new(0)
      names = {}
      holdings_classified_as(column, bucket, cash_bucket, parent: parent).each do |holding|
        grouped[holding.security_id] += convert_to_family_currency(holding.amount, holding.currency)
        names[holding.security_id] ||= holding.security.name.presence || holding.security.ticker
      end
      build_segments(grouped.map { |id, value| [ id, names[id], value ] } + cash_rows)
    end

    # Account cash as a position of the cash bucket: ONE row, the sum over
    # accounts of each account's cash (balance less holdings) in the family
    # currency where it is positive -- the rule `allocation_sub_classes_within` and
    # `allocation_by_classification` count it by. It belongs to Liquidity/Cash
    # only, so any other bucket, or a cash sub-class reached from another asset
    # class, gets none.
    def account_cash_rows(bucket, cash_bucket, parent)
      return [] unless cash_bucket.present? && bucket == cash_bucket
      return [] unless parent.nil? || parent == CASH_ASSET_CLASS

      [ [ "cash", I18n.t("models.investment_statement.cash"), account_cash_total ] ]
    end

    # Each investment account with cash, and that cash in the family currency.
    # An account's cash is its balance less its allocatable holdings, each
    # converted on its own and then subtracted, kept only where positive. Every
    # allocation grouping and level counts account cash through this one rule,
    # so a parent bucket and the positions below it cannot disagree about it,
    # and no grouping counts a balance another grouping drops.
    #
    # Not Account#cash_balance. It can be absent (a manual or never-synced
    # account), or default to the whole balance when a provider sends no cash
    # figure (`Account::ProviderImportAdapter#update_balance`), which would
    # count the holdings twice. `Balance::BaseCalculator` derives an
    # investment account's cash the same way, so on synced data the two agree.
    # Per account, so one account's margin cannot net against another's cash.
    #
    # An account holding a position with no rate has no cash figure:
    # its balance includes that position at a value that cannot be told apart
    # from cash, so counting the residual would show the same money twice.
    def positive_account_cash
      @positive_account_cash ||= investment_accounts.filter_map do |account|
        next if unvalued_account_ids.include?(account.id)

        balance = convert_to_family_currency(account.balance.to_d, account.currency)
        cash = balance - account_holdings_totals[account.id]
        [ account, cash ] if cash.positive?
      end
    end

    # Each account's allocatable holdings in the family currency, by account id.
    def account_holdings_totals
      @account_holdings_totals ||= allocatable_holdings.each_with_object(Hash.new(0)) do |holding, totals|
        totals[holding.account_id] += convert_to_family_currency(holding.amount, holding.currency)
      end
    end

    def account_cash_total
      positive_account_cash.sum { |_, value| value }
    end

    def unvalued_account_ids
      @unvalued_account_ids ||= current_holdings
        .select { |holding| holding.amount.positive? && !family_rate(holding.currency) }
        .map(&:account_id).to_set
    end

    # One rule for which bucket a holding falls in, shared by the grouping, the
    # drill-down and the filter, so the three cannot disagree.
    #
    # A cash security is answered from `cash?` rather than from its columns. A
    # non-primary-currency cash position is a real holding -- `Security.cash_for`
    # creates one per currency -- and its `asset_class` may be nil. Reading the
    # column alone would file the family's euros under Unclassified while the
    # account's own euro cash balance sat under Liquidity: two answers for the
    # same money on one chart.
    def classification_bucket(security, column, cash_bucket)
      return cash_bucket if security.cash? && cash_bucket.present?

      security.public_send(column).presence || UNCLASSIFIED
    end

    # The allocatable holdings filed under `bucket` for `column`, which is what
    # the bottom level lists. `parent`, when given, also requires the holding's
    # asset class to match, because a sub-class name such as `unclassified`
    # repeats across asset classes (see `allocation_children`).
    def holdings_classified_as(column, bucket, cash_bucket = nil, parent: nil)
      allocatable_holdings.select do |holding|
        classification_bucket(holding.security, column, cash_bucket) == bucket &&
          (parent.nil? || classification_bucket(holding.security, :asset_class, CASH_ASSET_CLASS) == parent)
      end
    end

    # The allocation ladder's holdings, filtered row by row: a negative amount
    # is corrupt data (`Holding::Materializer` writes through `upsert_all`,
    # skipping validation), and a position with no family-currency value has
    # nothing to size a segment by. It is applied before anything sums, so a
    # level above cannot net a negative row that the bottom level then drops.
    def allocatable_holdings
      @allocatable_holdings ||= current_holdings.select do |holding|
        convert_to_family_currency(holding.amount, holding.currency).positive?
      end
    end

    def build_segments(rows)
      rows = rows.reject { |_, _, value| value.nil? || value <= 0 }
      total = rows.sum { |_, _, value| value }
      return [] if total.zero?

      rows
        .sort_by { |_, _, value| -value }
        .map do |id, name, value|
          AllocationSegment.new(id: id.to_s, name: name, amount: Money.new(value, family.currency), weight: (value / total * 100).round(2))
        end
    end

    # One row of #holdings_table_rows: a security rolled up across the
    # accounts that hold it, in family currency.
    HoldingsTableRow = Data.define(
      :security, :positions, :accounts_count, :qty, :avg_cost, :amount, :weight,
      :unrealized, :day_change, :day_change_positions, :priced_positions, :missing_cost_basis, :unvalued_positions
    ) do
      def ticker = security.ticker
      # The Day change sums the priced positions (priced_holdings) with a
      # previous snapshot; it is partial when that is fewer than all of them.
      def day_change_partial? = day_change.present? && day_change_positions < priced_positions
      def name = security.name.presence || ticker
      def amount_money = amount
    end

    # Builds one rolled-up row of the holdings table for `security`: the summed
    # quantity across `positions`, its average cost and unrealised return over
    # the positions whose basis is known, and its weight against the caller's
    # `total` -- which is chosen by #weight_denominator, not here.
    def build_holdings_table_row(security, value, positions, total)
      positions = positions.sort_by { |holding| [ -convert_to_family_currency(holding.amount, holding.currency), holding.id.to_s ] }
      qty = positions.sum(&:qty)

      # Same rule as combined_holding_trend: the return covers the positions
      # whose cost basis is known, and a position is known when
      # Holding#avg_cost answers -- which includes the trade-history fallback,
      # preloaded for every holding by holdings_with_avg_costs. Reading
      # `cost_basis` directly instead would hide a return on this table that
      # top_holdings counts for the same security.
      based = positions.select(&:avg_cost)
      missing_cost_basis = based.size < positions.size
      # The return covers the priced positions (priced_holdings) with a known
      # cost; the rest are counted in unvalued_positions or have no price.
      known = priced_holdings(based)

      unrealized = nil
      if known.any?
        cost = known.sum { |holding| convert_to_family_currency(holding.qty * holding.avg_cost.amount, holding.currency) }
        known_value = known.sum { |holding| convert_to_family_currency(holding.amount, holding.currency) }
        unrealized = Trend.new(current: Money.new(known_value, family.currency), previous: Money.new(cost, family.currency))
      end

      priced = priced_holdings(positions)
      day_changes = priced.filter_map do |holding|
        trend = holding_day_change(holding)
        next unless trend
        [ convert_to_family_currency(trend.current.amount, holding.currency), convert_to_family_currency(trend.previous.amount, holding.currency) ]
      end
      day_change = if day_changes.any?
        Trend.new(
          current: Money.new(day_changes.sum(&:first), family.currency),
          previous: Money.new(day_changes.sum(&:last), family.currency)
        )
      end

      HoldingsTableRow.new(
        security: security,
        positions: positions,
        accounts_count: positions.map(&:account_id).uniq.size,
        qty: qty,
        avg_cost: average_cost(based),
        amount: value && Money.new(value, family.currency),
        weight: weight_of(value, total),
        unrealized: unrealized,
        day_change: day_change,
        day_change_positions: day_changes.size,
        priced_positions: priced.size,
        missing_cost_basis: missing_cost_basis,
        unvalued_positions: positions.size - valued_holdings(positions).size
      )
    end

    # The average cost per unit over every position with a known cost, so it
    # reconciles with the row's quantity when no basis is missing: in the
    # family currency when every one converts, otherwise in the positions'
    # own currency when they share one, otherwise nil.
    def average_cost(based)
      qty = based.sum(&:qty)
      return unless qty.positive?

      if based.all? { |holding| family_rate(holding.currency) }
        Money.new(based.sum { |holding| convert_to_family_currency(holding.qty * holding.avg_cost.amount, holding.currency) } / qty, family.currency)
      elsif based.map(&:currency).uniq.one?
        Money.new(based.sum { |holding| holding.qty * holding.avg_cost.amount } / qty, based.first.currency)
      end
    end

    def sort_holdings_table_rows(rows, sort:, dir:)
      sort, dir = self.class.holdings_sort(sort, dir)

      # Rows without the sorted figure go last whichever direction is asked.
      # Ties break by name, then security id, in both directions, so rows with
      # the same figure keep their order between requests.
      present, absent = rows.partition { |row| sort_key_present?(row, sort) }
      # Each row's keys are computed once, not once per comparison.
      keyed = present.map { |row| [ row, sort_value(row, sort), tiebreak(row) ] }
      present = keyed.sort do |(_, a_value, a_tie), (_, b_value, b_tie)|
        order = a_value <=> b_value
        order = -order if dir == "desc"
        order.nonzero? || (a_tie <=> b_tie)
      end.map(&:first)
      present + absent.sort_by { |row| tiebreak(row) }
    end

    def tiebreak(row)
      [ NameSortKey.for(row.name), row.security.id.to_s ]
    end

    def sort_value(row, sort)
      case sort
      when "value" then row.amount.amount
      # Weight is value over one total, rounded for display, so value orders
      # it without the rounding's ties.
      when "weight" then row.amount.amount
      when "return" then row.unrealized.value.amount
      when "day_change" then row.day_change.value.amount
      when "name" then NameSortKey.for(row.name)
      end
    end

    def sort_key_present?(row, sort)
      case sort
      when "value" then row.amount.present?
      when "weight" then row.weight.present?
      when "return" then row.unrealized.present?
      when "day_change" then row.day_change.present?
      else true
      end
    end

    # Groups current holdings by security and sums family-currency value.
    # Returns [[security, value, holdings], ...] sorted by value descending.
    # The value sums the positions whose currency has a rate to the family
    # currency; a security with none is kept with a nil value, sorted last.
    # Callers that need return trends should call combined_holding_trend only
    # for rows they will render (e.g. after top_holdings applies its limit).
    # Shared by top_holdings and allocation so one security cannot report two
    # different percentages.
    #
    # The denominator is the valued holdings total (positions with no rate
    # count for nothing) plus the account cash every grouping files -- the
    # total each allocation grouping sums to -- rather
    # than portfolio_value: Account#balance can lag the holdings (a stale zero)
    # or fall below them (margin, an unsettled buy) and push a weight past
    # 100%. Account cash is positive only, so the denominator is never below
    # the holdings. The weights are shares of the valued portfolio: it equals
    # portfolio_value unless an account's balance is below its holdings, and
    # falls below it when an account holds an unrated position, whose value
    # and the account's cash are both left out.
    def weight_denominator(holdings_total)
      holdings_total + account_cash_total
    end

    # nil for a position with no family-currency value, or when there is
    # nothing to weigh it against.
    def weight_of(value, total)
      (value / total * 100).round(2) if value && total.positive?
    end

    # Memoized: top_holdings, allocation and holdings_table_rows all start
    # here, and the grouping and FX conversion need only run once per instance.
    def holdings_rolled_up_by_security
      @holdings_rolled_up_by_security ||= holdings_with_avg_costs
        .group_by(&:security_id)
        .filter_map do |_security_id, holdings|
          # Filter row by row rather than on the netted total. current_holdings
          # is DISTINCT ON (account_id, security_id), so one security held in two
          # accounts yields two rows; a negative row in one would otherwise net
          # against the good row in the other and understate the position.
          # The sign is read natively, so a position with no rate or no value
          # is kept.
          kept_holdings = holdings.reject { |holding| holding.amount.negative? }
          next if kept_holdings.empty?

          security = kept_holdings.first.security
          valued = valued_holdings(kept_holdings)
          value = valued.sum { |h| convert_to_family_currency(h.amount, h.currency) } if valued.any?

          # kept_holdings, not holdings, so the trend excludes the bad row too.
          [ security, value, kept_holdings ]
        end
        .sort_by { |_, value, _| value ? [ 0, -value ] : [ 1, 0 ] }
    end

    # Latest price date per held security on or before as_of, so a price
    # recorded after as_of cannot make a past check look fresh.
    # The last quote on or before `as_of` per held security: a real price row
    # (not a carried-forward or provisional row, nor a zero placeholder, which
    # the price importer skips too), or the date of a holding a provider
    # synced with its own price, whichever is later.
    def latest_quote_dates(as_of)
      @latest_quote_dates ||= {}
      @latest_quote_dates[as_of] ||= read_latest_quote_dates(as_of)
    end

    def read_latest_quote_dates(as_of)
      security_ids = current_holdings.map(&:security_id).uniq
      priced = Security::Price
        .where(security_id: security_ids)
        .where(date: ..as_of, carried_forward: false, provisional: false)
        .where("price > 0")
        .group(:security_id)
        .maximum(:date)
      return priced if current_holdings.none?(&:account_provider_id)

      synced = Holding
        .where(security_id: security_ids, account_id: current_holdings.map(&:account_id).uniq)
        .where.not(account_provider_id: nil)
        .where(date: ..as_of)
        .where("price > 0")
        .group(:security_id)
        .maximum(:date)
      priced.merge(synced) { |_id, price_date, holding_date| [ price_date, holding_date ].max }
    end

    def combined_holding_trend(holdings)
      currents = []
      previouses = []

      holdings.each do |holding|
        trend = holding.trend
        next unless trend

        currents << convert_to_family_currency(trend.current, holding.currency)
        previouses << convert_to_family_currency(trend.previous, holding.currency)
      end

      return nil if currents.empty?

      Trend.new(
        current: Money.new(currents.sum, family.currency),
        previous: Money.new(previouses.sum, family.currency)
      )
    end

    def investment_account_ids
      @investment_account_ids ||= investment_accounts.pluck(:id)
    end

    # Accounts with a balance #period_return_trend reads -- one in the period,
    # or the last one before it -- in a currency with no rate into the family
    # currency. ExchangeRate.rate_sql already leaves such a row out, but row
    # by row: the two legs read different rows, so the start value could stay
    # while the flows measured against it go, or the other way round.
    def period_return_unconvertible_account_ids(period)
      @period_return_unconvertible_account_ids ||= {}
      @period_return_unconvertible_account_ids[period.date_range] ||= begin
        rows = Balance
          .where(account_id: investment_account_ids)
          .where(period_return_balance_dates_sql, start_date: period.date_range.begin, end_date: period.date_range.end)
          .distinct
          .pluck(:account_id, :currency)

        missing = ExchangeRate.currencies_without_rate(rows.map(&:last), to: family.currency)
        balance_ids = rows.select { |_, currency| missing.include?(currency) }.map(&:first)

        (balance_ids + period_return_unconvertible_trade_account_ids(period) +
          period_return_unrated_trade_account_ids(period) +
          period_return_parity_account_ids(period)).uniq
      end
    end

    # The balance rows #period_return_trend reads: rows in the period, plus
    # each account's last row before it, which feeds the start value.
    def period_return_balance_dates_sql
      <<~SQL.squish
        balances.date BETWEEN :start_date AND :end_date
        OR balances.date = (
          SELECT MAX(b2.date) FROM balances b2
          WHERE b2.account_id = balances.account_id AND b2.date < :start_date
        )
      SQL
    end

    # Accounts with a trade the balance could not convert into the account's
    # currency: no positive stored rate on the trade and no table rate on its
    # date (within the lookback Portfolio::DailyReturns.entry_rate_lookup
    # uses). The balance sync drops such an entry while the holdings built
    # from its quantity still move, so the bought units read as market gain,
    # as Portfolio::DailyReturns flags with flow_rate_missing. Bound like
    # period_return_balance_dates_sql: the entry's date is a row the trend
    # reads, plus the last row before the period.
    def period_return_unrated_trade_account_ids(period)
      ActiveRecord::Base.connection.select_values(
        splice_opening_trade_rate(ActiveRecord::Base.sanitize_sql_array([
          <<~SQL.squish,
            SELECT DISTINCT x.account_id
            FROM (
              SELECT e.account_id, e.date,
                     COALESCE(e.currency, a.currency) AS entry_currency,
                     a.currency AS account_currency,
                     /* opening_trade_stored_rate */ AS stored_rate
              FROM entries e
              JOIN trades t ON t.id = e.entryable_id
              JOIN accounts a ON a.id = e.account_id
              WHERE e.account_id IN (:account_ids)
                AND e.entryable_type = 'Trade'
                AND e.amount <> 0
                AND e.date <= :today
                AND NOT EXISTS (
                  SELECT 1 FROM entries split_children
                  WHERE split_children.parent_entry_id = e.id
                )
                AND (
                  e.date BETWEEN :start_date AND :end_date
                  OR e.date = (
                    SELECT MAX(b2.date) FROM balances b2
                    WHERE b2.account_id = e.account_id AND b2.date < :start_date
                  )
                )
            ) x
            WHERE CASE WHEN x.entry_currency = x.account_currency THEN 1::numeric
                       WHEN x.stored_rate IS NOT NULL
                         THEN CASE WHEN x.stored_rate > 0 THEN x.stored_rate END
                       ELSE #{Portfolio::DailyReturns.entry_rate_lookup("x.entry_currency", "x.date", to: "x.account_currency")}
                  END IS NULL
          SQL
          { account_ids: investment_account_ids, start_date: period.date_range.begin,
            end_date: period.date_range.end, today: Date.current }
        ]))
      )
    end

    # Accounts with a balance row the trend reads that was built from a
    # holding valued at 1:1 for want of a rate (holdings_valued_at_parity):
    # the figure is wrong by the FX gap, as Portfolio::DailyReturns reads it,
    # so the account is left out like an unconvertible one.
    def period_return_parity_account_ids(period)
      Balance
        .where(account_id: investment_account_ids, holdings_valued_at_parity: true)
        .where(period_return_balance_dates_sql, start_date: period.date_range.begin, end_date: period.date_range.end)
        .distinct
        .pluck(:account_id)
    end

    # Accounts whose first-row traded units (#period_return_trend) are worth
    # something and do not convert into the account's currency: a sale whose
    # stored rate is not positive, or units with no stored rate and no table
    # rate the balance could have used (Portfolio::DailyReturns.entry_rate_lookup).
    def period_return_unconvertible_trade_account_ids(period)
      ActiveRecord::Base.connection.select_values(
        splice_opening_trade_rate(ActiveRecord::Base.sanitize_sql_array([
          <<~SQL.squish,
            SELECT DISTINCT ot.account_id
            FROM (#{period_return_opening_trades_sql}) ot
            WHERE ot.price_currency <> ot.account_currency
              AND ot.local_value <> 0
              AND CASE WHEN ot.stored_rate IS NOT NULL
                       THEN ot.stored_rate <= 0
                       ELSE #{Portfolio::DailyReturns.entry_rate_lookup("ot.price_currency", "ot.date", to: "ot.account_currency")} IS NULL
                  END
          SQL
          { account_ids: investment_account_ids, start_date: period.date_range.begin, end_date: period.date_range.end }
        ]))
      )
    end

    # Accounts whose first row journals units out with nothing to price them
    # that day (`unpriced_journal`, #period_return_opening_trades_sql):
    # those units count in what the day moved at no value, so what the row
    # opened holding is short of them.
    def period_return_unpriced_journal_account_ids(period)
      @period_return_unpriced_journal_account_ids ||= {}
      @period_return_unpriced_journal_account_ids[period.date_range] ||= ActiveRecord::Base.connection.select_values(
        splice_opening_trade_rate(ActiveRecord::Base.sanitize_sql_array([
          <<~SQL.squish,
            SELECT DISTINCT ot.account_id
            FROM (#{period_return_opening_trades_sql}) ot
            WHERE ot.unpriced_journal
          SQL
          { account_ids: investment_account_ids, start_date: period.date_range.begin, end_date: period.date_range.end }
        ]))
      )
    end

    OPENING_TRADE_RATE_MARKER = "/* opening_trade_stored_rate */".freeze

    # The entry's stored rate, spliced after sanitize_sql_array (see
    # Portfolio::DailyReturns.entry_custom_rate_sql).
    def splice_opening_trade_rate(sql)
      sql.sub(OPENING_TRADE_RATE_MARKER, Portfolio::DailyReturns.entry_custom_rate_sql("t.extra"))
    end

    # An account's first-ever row in its own currency, opening with nothing in
    # start_non_cash_balance, for `b` joined to its account `a`.
    def period_return_first_row_sql
      <<~SQL.squish
        b.currency = a.currency
          AND b.start_non_cash_balance = 0
          AND NOT EXISTS (
            SELECT 1 FROM balances b0
            WHERE b0.account_id = b.account_id
              AND b0.currency = a.currency
              AND b0.date < b.date
          )
      SQL
    end

    # The trades on each such row in the period, each with its units at the
    # day's price in the currency that price is in: the holdings row the trade
    # moved (the one in the trade's own currency when a security holds rows in
    # several), or, for a sale of a security with no holdings row that day
    # (its sales emptied the position), its share of the units that day's
    # trades in the security sold on net, at the sale's own price, converted
    # from the entry's currency as Portfolio::DailyReturns and
    # Balance::SyncCache convert the entry: at the rate the entry stores when
    # it stores one (`stored_rate`; an account with one that is not positive
    # is left out, see #period_return_unconvertible_trade_account_ids), else
    # at the table's. A buy with no holdings row is not valued itself, only
    # offsets that day's sales of the same security. `unpriced_journal` marks
    # a journal out with nothing to price it that day (no holdings row and no
    # price on the trade, or a row at 0), whose units are valued at nothing (see
    # #period_return_unpriced_journal_account_ids). Binds :account_ids,
    # :start_date and :end_date; the caller splices the stored rate in with
    # #splice_opening_trade_rate.
    def period_return_opening_trades_sql
      <<~SQL.squish
        SELECT b.account_id, b.date, a.currency AS account_currency,
               CASE WHEN h.price IS NOT NULL THEN t.qty * h.price
                    WHEN t.qty < 0 THEN t.qty * t.price * LEAST(unheld_day.net_qty, 0) / unheld_day.sold_qty
               END AS local_value,
               CASE WHEN h.price IS NOT NULL THEN h.currency ELSE COALESCE(e.currency, a.currency) END AS price_currency,
               CASE WHEN h.price IS NULL AND COALESCE(e.currency, a.currency) <> a.currency
                    THEN #{OPENING_TRADE_RATE_MARKER} END AS stored_rate,
               #{Portfolio::DailyReturns.unpriced_journal_out_sql(entry: "e", trade: "t", holding: "h", unheld_day: "unheld_day")} AS unpriced_journal
        FROM balances b
        JOIN accounts a ON a.id = b.account_id
        JOIN entries e ON e.account_id = b.account_id AND e.date = b.date AND e.entryable_type = 'Trade'
        JOIN trades t ON t.id = e.entryable_id
        LEFT JOIN LATERAL (
          SELECT h.price, h.currency
          FROM holdings h
          WHERE h.account_id = e.account_id
            AND h.security_id = t.security_id
            AND h.date = e.date
          ORDER BY (h.currency = COALESCE(e.currency, a.currency)) DESC, h.currency
          LIMIT 1
        ) h ON TRUE
        LEFT JOIN LATERAL (
          SELECT SUM(dt.qty) AS net_qty, SUM(dt.qty) FILTER (WHERE dt.qty < 0) AS sold_qty
          FROM entries de
          JOIN trades dt ON dt.id = de.entryable_id
          WHERE h.price IS NULL
            AND t.qty < 0
            AND de.account_id = e.account_id
            AND de.date = e.date
            AND de.entryable_type = 'Trade'
            AND dt.security_id = t.security_id
            AND NOT EXISTS (SELECT 1 FROM entries c WHERE c.parent_entry_id = de.id)
        ) unheld_day ON TRUE
        WHERE b.account_id IN (:account_ids)
          AND b.date BETWEEN :start_date AND :end_date
          AND #{period_return_first_row_sql}
          AND t.qty <> 0
          AND NOT EXISTS (SELECT 1 FROM entries c WHERE c.parent_entry_id = e.id)
      SQL
    end

    def report_accounts
      scope = family.accounts.visible.included_in_reports
      user ? scope.included_in_finances_for(user) : scope
    end

    # The investment accounts before account_ids narrows them.
    def all_investment_accounts
      report_accounts.where(accountable_type: HistoricalScope::INVESTMENT_ACCOUNTABLE_TYPES)
    end

    # The accounts #totals reads: the investment accounts, plus the cash
    # account a broker settles their trades on when it keeps the cash in an
    # account of its own. Trade Republic does: its Cash account is a
    # depository account, and each trade's settlement there is linked to the
    # Portfolio or Crypto account as a confirmed transfer
    # (TradeRepublicAccount.settlement_account_ids_for). Taken as one scope,
    # those settlements are internal, like a buy paid from an investment
    # account's own cash, and money is counted where it enters or leaves the
    # broker: a transfer between the Cash account and the user's bank. As on
    # every account the totals read, a cash row counts only when it records
    # a flow (Totals#recorded_flow_sql), so card payments and other unlinked
    # rows on the Cash account are neither. Nor is a credit card or loan
    # payment made from it: Totals is told which accounts settle trades, and
    # leaves those payments out there (see Totals#recorded_flow_sql). Income
    # the broker books there (dividends, interest) is read with it. The Cash
    # account passes the same report and visibility filters as the investment
    # accounts. A user who does not have it in their finances therefore gets
    # the investment accounts alone, on which each settlement counts as a
    # contribution or a withdrawal again.
    #
    # Narrowed by account_ids, the statement reads the Cash account with its
    # connection's Portfolio account, whose deposits and income it holds, and
    # with the Crypto account only while the Portfolio account is not on the
    # page: a Crypto account only trades. On the Crypto account alone, each of
    # its settlements counts as a contribution or a withdrawal.
    #
    # Only a provider that books trade settlements this way is followed, not
    # every account of the same connection: a bank connection with a checking
    # and a brokerage account would otherwise make every deposit from that
    # checking account internal, and it would never be counted.
    def totals_account_ids
      @totals_account_ids ||= (investment_account_ids + settlement_account_ids).uniq
    end

    def settlement_account_ids
      @settlement_account_ids ||= if investment_account_ids.empty?
        []
      else
        ids = TradeRepublicAccount.settlement_account_ids_for(investment_account_ids)
        if account_scope
          left_out = all_investment_accounts.where.not(id: account_scope).select(:id)
          ids = ids.where.not(account_id: TradeRepublicAccount.settlement_account_ids_for(left_out, kinds: %w[portfolio]))
        end
        report_accounts.where(id: ids).pluck(:id)
      end
    end

    def totals_query(account_ids:, date_range:)
      if account_ids.empty?
        return Totals.new(family, account_ids: account_ids, date_range: date_range).call
      end

      # Which of those accounts settle trades changes what Totals counts
      # (see Totals#recorded_flow_sql), so it is part of the key too.
      account_ids_hash = Digest::MD5.hexdigest("#{account_ids.sort.join(",")}|#{settlement_account_ids.sort.join(",")}")

      Rails.cache.fetch([
        "investment_statement", "totals_query/v3", ExchangeRate::CONVERSION_CACHE_VERSION, family.id, user&.id, family.currency,
        account_ids_hash, date_range.begin, date_range.end, family.entries_cache_version,
        # A rate stored later can complete totals that left an amount out.
        ExchangeRate.updated_at_version,
        transfers_version(account_ids)
      ]) { Totals.new(family, account_ids: account_ids, settlement_account_ids: settlement_account_ids, date_range: date_range).call }
    end

    # Contributions and withdrawals depend on which transactions a confirmed
    # Transfer links (Portfolio::FlowClassifier), and linking, confirming or
    # removing a transfer between two existing transactions need not write
    # to either entry, so entries_cache_version alone would miss it. The
    # count catches a removal; the timestamp catches a confirmation.
    def transfers_version(account_ids)
      leg_ids = Entry.where(account_id: account_ids, entryable_type: "Transaction").select(:entryable_id)
      count, max_at = Transfer
        .where(inflow_transaction_id: leg_ids)
        .or(Transfer.where(outflow_transaction_id: leg_ids))
        .pick(Arel.sql("count(*)"), Arel.sql("max(transfers.updated_at)"))
      "#{count}-#{max_at&.to_f}"
    end

    def monetizable_currency
      family.currency
    end
end
