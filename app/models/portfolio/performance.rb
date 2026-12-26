# The performance metric surface for a set of accounts over a period.
#
# A value object in the shape of Loan::SimulationResult: constructed
# with its boundaries, computes once, answers questions.
#
# CACHING. The key comes from Family#build_cache_key with
# `invalidate_on_data_updates: true`, which folds in `latest_sync_completed_at`.
# `entries_cache_version` -- the key the rest of InvestmentStatement uses -- is
# NOT sufficient here: it is `entries.count` plus `entries.maximum(:updated_at)`,
# and a daily price sync changes holdings and therefore balances while touching
# no entry at all. Returns cached on it would stay stale until the user next
# edited a transaction.
#
# The family currency is in the key too. Every figure is converted into it,
# so a family that changes currency must not be served figures in the previous
# one. Family#build_cache_key already includes it; it is named here as well so
# this key does not rely on that.
class Portfolio::Performance
  # Bumped whenever the meaning of a cached figure changes, so warm caches stop
  # serving the old interpretation under the same name.
  CACHE_VERSION = "v20".freeze

  # The balance rows are calendar daily, so the series includes weekends and
  # holidays as structural zeros. Annualising that by the trading-day convention
  # (252) would overstate the result; the calendar year is the honest divisor
  # for a calendar-daily series.
  TRADING_PERIODS_PER_YEAR = 365

  # Calendar days per year, for turning a day count into a year fraction. The
  # same number as TRADING_PERIODS_PER_YEAR today and deliberately a separate
  # constant: that one counts return OBSERVATIONS, to scale a standard
  # deviation, and this one counts DAYS. Move the series to weekly balances and
  # the first becomes 52 while this must stay 365, so binding them together
  # would quietly corrupt annualisation the day the interval changed.
  DAYS_PER_YEAR = 365.0

  # Annualising anything shorter produces a number nobody should be shown.
  MIN_DAYS_FOR_ANNUALISATION = 365

  # Significant digits a chained level keeps. A daily return is a quotient with
  # dozens of digits, and a BigDecimal product keeps every digit of both sides,
  # so an unrounded level grows by that much each day: two years of daily
  # returns reached about 28,000 digits, a cached entry of 10 MB for one
  # account, and drawdown dividing those numbers took most of a second.
  #
  # Twenty is more than a Float carries (about 16), so the figures stay at
  # least as exact as Float arithmetic would make them. Rounding to it costs at
  # most half a unit in the 20th digit per day: under 1e-16 relative over ten
  # years of daily returns, twelve orders of magnitude below the 0.01% a
  # return is shown to.
  CHAIN_PRECISION = 20

  attr_reader :family, :user, :active_until_dates

  def initialize(family:, account_ids:, period:, user: nil, active_until_dates: {})
    @family = family
    @requested_account_ids = Array(account_ids).compact.map(&:to_s)
    @period = period
    @user = user
    @active_until_dates = active_until_dates || {}
  end

  # The period the figures are measured over. A picked period (1Y, 2025, a
  # custom range) is measured as asked, empty days included, so the figures
  # describe the period on the label. All is different: it means "since the
  # beginning", but Period's All starts a month before the FAMILY's earliest
  # activity, in any account, so one account viewed under All would be
  # measured from another account's start. For All the period starts on the
  # first day an account in the scope held something instead, and every
  # figure (returns, volatility, fee ratio) reads "since these accounts
  # began". It never starts earlier than Period's All, nor later than its end.
  def period
    @measured_period ||= begin
      first_held = @period.key == "all_time" ? first_held_date : nil
      if first_held && first_held > @period.start_date && first_held <= @period.end_date
        Period.custom(start_date: first_held, end_date: @period.end_date)
      else
        @period
      end
    end
  end

  # The requested ids that belong to the family, and only those. Neither
  # DailyReturns nor FlowClassifier filters by family, so this is where the
  # scoping happens: an id from another family is dropped before anything is
  # valued, or keyed in the cache under this family.
  def account_ids
    @account_ids ||= accounts.map { |account| account.id.to_s }
  end

  # Chained daily returns, as a BigDecimal fraction (0.21 == 21%).
  # nil when there is nothing to report or a rate is missing.
  def time_weighted_return
    metrics[:twr]
  end
  alias_method :twr, :time_weighted_return

  # nil below MIN_DAYS_FOR_ANNUALISATION.
  def annualized_time_weighted_return
    metrics[:annualized_twr]
  end
  alias_method :annualized_twr, :annualized_time_weighted_return

  # The money-weighted return over the period, as a BigDecimal fraction.
  # nil when the scope cannot support it, or XIRR could not solve.
  def money_weighted_return
    metrics[:mwr]
  end
  alias_method :mwr, :money_weighted_return

  # The annualised money-weighted return, nil below
  # MIN_DAYS_FOR_ANNUALISATION, exactly as annualized_twr is. Annualising a
  # few days' return states a figure the assets never earned.
  def annualized_money_weighted_return
    metrics[:annualized_mwr]
  end
  alias_method :annualized_mwr, :annualized_money_weighted_return

  # True when the money-weighted return's flows change sign more than once, so
  # more than one rate may solve them and the figure is one of possibly several
  # (Portfolio::Xirr#ambiguous?, a conservative bound: "may", not "has"). The
  # figure is still reported. False whenever the rate is withheld, for any
  # reason: there is no figure to hedge.
  def money_weighted_return_ambiguous?
    metrics[:mwr_ambiguous]
  end

  # Annualised standard deviation of daily returns.
  def volatility
    metrics[:volatility]
  end

  # Largest peak-to-trough fall of the chained index, as a positive fraction.
  def max_drawdown
    metrics[:max_drawdown]
  end

  # [[date, index], ...] rebased on a base of 100, where the FIRST point is the
  # level after the first return (100 * (1 + r1)), not the base itself. This is the
  # flow-adjusted series a chart plots: it removes the effect of the deposits on
  # record (all of them only when #flows_known?), so it can be laid beside a
  # benchmark without the shapes disagreeing purely because money went in.
  def index_series
    metrics[:index_series]
  end

  def drivers
    metrics[:drivers]
  end

  # Dividend and interest income by calendar month, by security, and the fees
  # over the same rows -- see Portfolio::Income#to_h for the keys. A Hash, as
  # #drivers is, so it survives the cache. `by_security` is a period figure,
  # keyed by the security id each income entry names, as stored; income
  # naming none is not in it. It is raw input for Portfolio::IncomeBySecurity,
  # whose #unattributed is the total less only the amounts it can match to a
  # Security: income under an id naming no Security on this install is in
  # both, so the two are not to be added together.
  #
  # Its own cache entry, computed only when asked: a caller reading only the
  # returns never runs the by-security query, and one reading only the income
  # never runs the returns' compute (the missing-rate flag comes from the
  # daily returns, not #metrics).
  #
  # Computed from a series of its own, read at the miss and past the query
  # cache. The total comes from the series' rows and `by_security` from a
  # query of its own, so rows this instance read earlier for its returns would
  # pair an old total with a current attribution, and nothing would move the
  # key to correct it.
  def income
    @income ||= Rails.cache.fetch("#{cache_key}_income") do
      ActiveRecord::Base.uncached { income_metrics(build_daily_returns) }
    end
  end

  # True when every account holding a balance in the period is trade tracked,
  # so every external flow is on record and the chained figures remove them: a
  # time-weighted return. False when any account's flows are unknown -- a
  # valuation-tracked account's deposits move its stated value and chain as
  # return, and an account with one balance day still chains that day while
  # one day cannot show its flows are on record -- so the same figures are a
  # change in value, and the UI must not call them time-weighted.
  def flows_known?
    metrics[:flows_known]
  end

  # True when a currency pair had no rate anywhere in the period, in which
  # case every return figure is nil and the UI must say why rather than showing
  # a parity-converted number.
  def rate_missing?
    metrics[:rate_missing]
  end

  # Days that contribute no return: a zero or negative denominator, or a
  # journal the series could not value (Portfolio::DailyReturns::Row#unvalued_journal).
  def suppressed_dates
    metrics[:suppressed_dates]
  end

  def any?
    account_ids.any? && metrics[:day_count] > 0
  end

  # Exposed for tests and for callers that want the raw series.
  def daily_returns
    @daily_returns ||= build_daily_returns
  end

  # Every constructor argument that can change a figure has to be in here.
  # `active_until_dates` is easy to forget because it is not passed today, but
  # it changes the underlying rows materially -- a cut-off date drops an
  # account's later history entirely -- so omitting it would let the first
  # caller to use it read another caller's cached answer.
  #
  # The cut-off dates are keyed as DailyReturns resolves them, not as they were
  # passed: DailyReturns compacts them and normalises each value to an ISO8601
  # string, so `{ id => nil }` is valid input meaning "no cut-off" and has to
  # key identically to an omitted hash -- which it does only after that
  # compaction, and a key-type difference would key two identical scopes
  # differently.
  #
  # Nothing is converted here for the same reason: the resolved values are
  # already the strings DailyReturns keyed its own query on, so a `to_date`
  # round trip would only re-parse them.
  #
  # No figure reads `user`; it is in the key only to keep each user's entry
  # apart, so identical figures are cached once per user.
  #
  # The digest only shortens the key; nothing depends on it being secret.
  # SHA-256 rather than MD5 so code scanning does not flag account ids fed to a
  # broken hash.
  #
  # Taken once per instance, so every figure one instance reports comes from
  # one snapshot: a sync or a rate landing mid-instance moves the key for the
  # next instance, not for half of this one's entries.
  def cache_key
    @cache_key ||= family.build_cache_key(
      [
        "portfolio_performance", CACHE_VERSION, user&.id, family.currency,
        Digest::SHA256.hexdigest(
          [
            account_ids.sort.join(","),
            daily_returns.active_until_dates.map { |id, date| "#{id}:#{date}" }.sort.join(",")
          ].join("|")
        ),
        period.start_date, period.end_date,
        # A rate stored or corrected changes every converted figure, and the
        # rate importers touch no family timestamp.
        ExchangeRate.updated_at_version,
        balances_version
      ].compact.join("_"),
      invalidate_on_data_updates: true
    )
  end

  private
    # Count and latest write of the accounts' balance rows. A price refresh
    # (HoldingsController#sync_prices) rebuilds them with Balance::Materializer,
    # completing no Sync and writing no account, so no other part of the key
    # moves; the rebuild stamps every row it writes, and the count catches a
    # row removed.
    def balances_version
      count, latest = Balance.where(account_id: account_ids).pick(Arel.sql("COUNT(*), MAX(updated_at)"))
      "#{count}-#{latest&.to_f || 0}"
    end

    # Loaded once: the ids and the eligibility resolution both read it.
    def accounts
      @accounts ||= @requested_account_ids.empty? ? [] : family.accounts.where(id: @requested_account_ids).to_a
    end

    def metrics
      @metrics ||= begin
        key = cache_key
        Rails.cache.fetch(key) do
          daily_returns_for(key)
          compute
        end
      end
    end

    # The series an entry stored under `key` is computed from, built for that
    # key. Rows read through #daily_returns before the key was taken can
    # predate it -- a sync or a rate stored in between -- and would otherwise
    # be cached under it and served to every later instance.
    def daily_returns_for(key)
      @daily_returns = nil unless @daily_returns_key == key
      @daily_returns_key = key
      daily_returns
    end

    def compute
      rows = daily_returns.rows
      returns = daily_returns.returns
      held_from = held_from_date(rows)
      held_returns = held_from ? returns.select { |date, _r| date >= held_from } : []
      held_days = held_from ? (rows.last.date - held_from).to_i + 1 : 0
      # Days that contribute no return, without the empty lead-in: a day that
      # held nothing is not one that could not be measured. A journal that
      # could not be valued is a valuation failure wherever it falls, so it
      # is always disclosed.
      suppressed_dates = rows.select { |row| row.suppressed && (row.unvalued_journal || (held_from && row.date >= held_from)) }.map(&:date)
      rate_missing = daily_returns.rate_missing?

      drivers = Portfolio::Drivers.new(daily_returns)

      # A missing rate makes every ratio unsafe, so the figures are
      # withheld. The drivers are still reported -- they are money, and the
      # caller can see which part is unexplained -- but nothing is expressed as
      # a percentage of a value we could not convert.
      #
      # Applied to the whole scope: see #time_weighted_supported? and
      # #money_weighted_supported?.
      withhold_time_weighted = rate_missing || !time_weighted_supported?
      chained = withhold_time_weighted ? nil : chain(returns)
      money_weighted_result = rate_missing || !money_weighted_supported?(rows) ? nil : money_weighted(rows)
      money_weighted_rate = money_weighted_result&.fetch(:rate)

      {
        twr: chained,
        annualized_twr: annualize(chained, days: held_days),
        # Period basis. The annualised form is :annualized_mwr, nil under a year.
        mwr: money_weighted_rate,
        # Over the whole period, as :mwr is: the money-weighted rate is per
        # period span by design (capital arriving mid period is extrapolated
        # over the idle part), so annualising it over the period's own length
        # gives back the annual rate of the same flows.
        annualized_mwr: annualize(money_weighted_rate, days: period.days),
        # From the same solve as :mwr, and false whenever :mwr is nil.
        mwr_ambiguous: money_weighted_result.present? && money_weighted_result.fetch(:ambiguous),
        volatility: withhold_time_weighted ? nil : annualized_volatility(held_returns),
        max_drawdown: withhold_time_weighted ? nil : drawdown(returns),
        index_series: withhold_time_weighted ? [] : rebased_index(returns),
        # The drivers' amounts are the whole series'; their suppression count is
        # the one :suppressed_dates reports, so the two cannot disagree.
        drivers: drivers.to_h.merge(suppressed_days: suppressed_dates.size),
        # The rule #money_weighted_supported? applies to each account.
        flows_known: return_scopes.values.all? { |scope| scope.balance_days.zero? || scope.supports_money_weighted_return? },
        rate_missing: rate_missing,
        suppressed_dates: suppressed_dates,
        day_count: rows.size
      }
    end

    # The income figures are money and are reported whatever happens, as the
    # drivers are. The fee ratio is a percentage, so it is withheld on the same
    # terms as the returns: with a rate missing, fees and value cover only the
    # currencies that converted, and their ratio would read as the whole
    # portfolio's.
    def build_daily_returns
      Portfolio::DailyReturns.new(
        account_ids: account_ids,
        currency: family.currency,
        period: period,
        active_until_dates: active_until_dates
      )
    end

    def income_metrics(series)
      income = Portfolio::Income.new(series).to_h
      series.rate_missing? ? income.merge(fee_ratio: nil) : income
    end

    # One day's growth applied to a level, rounded to CHAIN_PRECISION
    # significant digits. Every chained figure goes through here -- the
    # time-weighted return, drawdown and the index series -- so they agree on
    # the level they read, and none of them grows without bound.
    def compound(level, r)
      level.mult(1 + r, CHAIN_PRECISION)
    end

    def chain(returns)
      return nil if returns.empty?

      returns.reduce(BigDecimal(1)) { |acc, (_date, r)| compound(acc, r) } - 1
    end

    # A balance row with anything in it: an opening, a closing, or any flow.
    # A day that opened with capital and closed at zero (a write-off, fees
    # that consumed a deposit) is held: its loss belongs in the figures.
    EXPOSURE_COLUMNS = %w[
      start_cash_balance start_non_cash_balance balance cash_balance
      cash_inflows cash_outflows non_cash_inflows non_cash_outflows
      net_market_flows cash_adjustments non_cash_adjustments
    ].freeze

    # The first day of the requested period on which ANY account in the scope
    # held or did something, or nil when none did:
    #
    # - the period's first day, when an account carries a balance into it
    #   (its last row before the period is not zero);
    # - otherwise the first row in the period with an opening, a closing or
    #   any flow (EXPOSURE_COLUMNS), so a day that opened with capital and
    #   closed at zero still counts;
    # - or the first trade or transaction in the period, whichever is earlier,
    #   so a day whose only activity left no stored value (a security journal
    #   that could not be priced) stays in the series and is still disclosed.
    #
    # Read per account, so balances that offset each other (one account at
    # +1,000, another at -1,000) still count, and an account that held money
    # long before the period and was emptied does not stretch it. Rows and
    # entries are read in the account's currency and up to its cut-off, as
    # Portfolio::DailyReturns reads them; an account cut off before the period
    # opens is in no day of the series, so it is left out. A fixed number of
    # queries, whatever the account count.
    def first_held_date
      return @first_held_date if defined?(@first_held_date)

      opens = @period.start_date
      cutoffs = active_until_dates.compact.to_h { |id, date| [ id.to_s, date.to_date ] }
      in_scope = accounts.reject { |account| (cutoff = cutoffs[account.id.to_s]) && cutoff < opens }
      return @first_held_date = nil if in_scope.empty?

      ids = in_scope.map(&:id)
      within_cutoff = cutoff_condition(cutoffs, "balances")
      balances = Balance.joins(:account).where(account_id: ids).where("balances.currency = accounts.currency")
      balances = balances.where(within_cutoff) if within_cutoff

      latest_before = Balance.joins(:account).where(account_id: ids)
        .where("balances.currency = accounts.currency").where("balances.date < ?", opens)
        .group(:account_id).select("balances.account_id, MAX(balances.date) AS date")
      carried_in = balances
        .where("(balances.account_id, balances.date) IN (#{latest_before.to_sql})")
        .where("COALESCE(balances.balance, 0) <> 0 OR COALESCE(balances.cash_balance, 0) <> 0")
        .select("1")

      first_row = balances.where("balances.date >= ?", opens)
        .where(EXPOSURE_COLUMNS.map { |column| "COALESCE(balances.#{column}, 0) <> 0" }.join(" OR "))
        .select("MIN(balances.date)")

      entries = Entry.where(account_id: ids, entryable_type: %w[Trade Transaction]).where("entries.date >= ?", opens)
      entries_cutoff = cutoff_condition(cutoffs, "entries")
      entries = entries.where(entries_cutoff) if entries_cutoff

      # One query: LEAST skips the NULL of a part that found nothing.
      first = Balance.connection.select_value(
        "SELECT LEAST((SELECT CAST(#{Balance.connection.quote(opens)} AS date) WHERE EXISTS (#{carried_in.to_sql})), " \
        "(#{first_row.to_sql}), (#{entries.select("MIN(entries.date)").to_sql}))"
      )
      @first_held_date = first&.to_date
    end

    # Rows of `table` an account's cut-off leaves in, or nil when no account
    # in the scope has one.
    def cutoff_condition(cutoffs, table)
      return nil if cutoffs.empty?

      uncut = Balance.sanitize_sql_array([ "#{table}.account_id NOT IN (?)", cutoffs.keys ])
      cut = cutoffs.map { |id, date| Balance.sanitize_sql_array([ "(#{table}.account_id = ? AND #{table}.date <= ?)", id, date ]) }
      ([ uncut ] + cut).join(" OR ")
    end

    # The first day of the period the scope holds anything. A period that
    # starts before every account in it existed (All starts a month before the
    # family's earliest activity, in any account) opens with days that hold
    # nothing: no capital, so no return and no risk. Left in, they count as
    # time the money was invested, understating the annualised time-weighted
    # return and the volatility. A day inside the span that cannot be measured
    # is still counted: only the empty lead-in is dropped. The money-weighted
    # figures keep the whole period (see :annualized_mwr).
    #
    # From the accounts' own rows (#first_held_date), so a day that nets to
    # zero across accounts is not mistaken for an empty one; the series' own
    # first day with value is the fallback when no row qualifies.
    def held_from_date(rows)
      return nil if rows.empty?

      from_rows = rows.find { |row| row.denominator.positive? || !row.value_close.zero? }&.date
      held = [ first_held_date, from_rows ].compact.min
      held && [ held, rows.first.date ].max
    end

    # Annualised over `days`: the span the scope held something (see
    # #held_from_date) for the time-weighted return, the period for the
    # money-weighted one.
    #
    # Float for the fractional root, as Portfolio::Xirr is for its solve:
    # BigDecimal has no non-integer power. The figure is shown to 0.01%, far
    # inside a Float's precision.
    def annualize(chained, days:)
      return nil if chained.nil?
      return nil if days < MIN_DAYS_FOR_ANNUALISATION

      years = days / DAYS_PER_YEAR
      growth = (1 + chained).to_f
      # A total loss (growth 0) annualises to -1. Losing more than everything
      # has no real root, so it has no annualised figure.
      return nil if growth.negative?

      BigDecimal(((growth**(1.0 / years)) - 1).to_s)
    end

    # Eligibility applied to the whole scope. A money-weighted return over
    # several accounts is only as good as the flows of every account in it:
    # a valuation-tracked account's flows are unknown, and an account with one
    # day of history has no opening position to measure from, so either one
    # withholds the figure. An account with no balance rows in the period does
    # not block it, the same rule a missing rate follows. It may still carry an
    # earlier balance into the period (DailyReturns reads the last row before
    # each day), but with no row in the period nothing was applied to it there:
    # its value is constant in its own currency, so it cannot hide a flow the
    # way a revaluation can, and only the rate moves it, which is a return. A
    # period of fewer than two days has no duration to annualise.
    #
    # A day suppressed for a journal the series could not value withholds it
    # too: that journal's flow is missing from the sum while its value moved
    # the close, so the rate would read the position as return. A day
    # suppressed for its denominator alone has every flow and does not.
    def money_weighted_supported?(rows)
      return false if rows.size < 2
      return false if rows.any?(&:unvalued_journal)

      return_scopes.values.all? do |scope|
        scope.balance_days.zero? || scope.supports_money_weighted_return?
      end
    end

    # Eligibility for every account in the scope, resolved once per instance.
    # #money_weighted_supported?, #time_weighted_supported? and the
    # `flows_known` figure all read it, inside the uncached compute behind
    # Rails.cache.fetch, so a cache miss costs the account load plus three
    # resolution queries, once, rather than that load plus up to three queries
    # per account for each reader.
    #
    # Resolved over the same cut-offs DailyReturns applies, as it resolved
    # them: a row after an account's cut-off is not in the series, so it cannot
    # count towards the days that support a return.
    def return_scopes
      @return_scopes ||= Portfolio::ReturnScope.resolve_all(
        accounts: accounts,
        period: period,
        active_until_dates: daily_returns.active_until_dates
      )
    end

    # Eligibility applied to the whole scope for the time-weighted figures:
    # some account has to hold a balance on two days, or the scope as a whole
    # held nothing and its calendar rows of zeros would chain into a 0% return.
    #
    # An account with a single balance day does not withhold the aggregate.
    # DailyReturns prices its arrival (or departure) as a composition flow, so
    # the day it appears is measured like any other; a new brokerage synced
    # today used to blank every period ending today for the whole portfolio.
    # The money-weighted figure still treats it as unsupported, because
    # ReturnScope cannot tell from one day whether its flows are known.
    def time_weighted_supported?
      return_scopes.values.any? { |scope| scope.balance_days >= 2 }
    end

    # The opening value is the investor's first outlay; every flow
    # follows -- external flows, and the value an account brought into or carried
    # out of the scope -- and the closing value is what they could walk away with.
    #
    # Solved over the period, not the year. The rate is expressed in units of
    # the interval the rows cover, so the figure is the return over the period
    # rather than an extrapolation of it to a year -- the rule that
    # annualises nothing below a year, applied to the money-weighted figure.
    #
    # The closing value is dated at the END of the last row's day, which is the
    # start of the next. A row's value_open is the previous day's close and its
    # value_close is that day's, so N rows are N days of exposure and N daily
    # returns -- the interval the time-weighted figure chains over, and the one
    # Period#days counts. Dating the closing flow at the last row's own date
    # instead would compress the series by a day: the money was at work for N
    # days but discounted over N-1, which annualised to a figure about four
    # basis points off the annual XIRR of the same flows over a year.
    #
    # Returns { rate:, ambiguous: } from ONE Portfolio::Xirr, so the rate and
    # whether it may be one of several cannot come from different flows, or nil
    # when there is no rate -- the three errors Xirr.rate_or_nil rescues, the
    # same ones rescued here.
    def money_weighted(rows)
      return nil if rows.empty?

      # The end of the last day, not the start of it.
      closing_date = rows.last.date + 1
      span_in_days = (closing_date - rows.first.date).to_i
      return nil unless span_in_days.positive?

      opening = rows.first.value_open
      closing = rows.last.value_close

      flows = []
      flows << Portfolio::Xirr::Flow.new(date: rows.first.date, amount: -opening) unless opening.zero?

      rows.each do |row|
        flow = row.external_flow + row.composition_flow
        next if flow.zero?
        flows << Portfolio::Xirr::Flow.new(date: row.date, amount: -flow)
      end

      flows << Portfolio::Xirr::Flow.new(date: closing_date, amount: closing) unless closing.zero?

      xirr = Portfolio::Xirr.new(flows, days_per_unit: span_in_days)
      { rate: xirr.rate, ambiguous: xirr.ambiguous? }
    rescue Portfolio::Xirr::NoSignChangeError, Portfolio::Xirr::NoDurationError, Portfolio::Xirr::ConvergenceError
      nil
    end

    # Float for the square root, as #annualize is for its fractional root.
    def annualized_volatility(returns)
      values = returns.map { |(_date, r)| r.to_f }
      return nil if values.size < 2

      mean = values.sum / values.size
      variance = values.sum { |v| (v - mean)**2 } / (values.size - 1)
      return nil if variance.negative?

      BigDecimal((Math.sqrt(variance) * Math.sqrt(TRADING_PERIODS_PER_YEAR)).to_s)
    end

    def drawdown(returns)
      return nil if returns.empty?

      peak = BigDecimal(1)
      level = BigDecimal(1)
      worst = BigDecimal(0)

      returns.each do |(_date, r)|
        level = compound(level, r)
        peak = level if level > peak
        next unless peak.positive?

        fall = (peak - level) / peak
        worst = fall if fall > worst
      end

      worst
    end

    def rebased_index(returns)
      level = BigDecimal(100)

      returns.map do |(date, r)|
        level = compound(level, r)
        [ date, level ]
      end
    end
end
