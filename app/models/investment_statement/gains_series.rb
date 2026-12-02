require "digest/md5"

# Cumulative investment gains for the dashboard widget. Gains are measured
# from inception, not from the period start, and are converted to the family
# currency on each day's rate, so every point is comparable with the others.
#
# A security's gain on a date is what its holdings are worth that day, less
# what was paid for them up to that day. Trades with no quantity (dividends,
# interest) are not payments for a position. The total is the sum of the same
# per-security gains, so the lines always add up to it.
class InvestmentStatement::GainsSeries
  # One line of the chart: its name, the color it is drawn in, its series, and
  # the security it is for (nil for the total line).
  SeriesLine = Struct.new(:name, :color, :series, :security, keyword_init: true)

  # Everything the dashboard widget renders for one selection (see #widget).
  # `follows_open` is whether the selection is the open positions because
  # nothing was picked, rather than a pick that happens to match them.
  Widget = Struct.new(:active_options, :closed_options, :selected_ids, :follows_open, :series, :chart_data, :headline, :change, :chart_key, keyword_init: true) do
    def options
      active_options + closed_options
    end
  end

  # A security's gain on one grid date.
  GainRow = Struct.new(:security_id, :date, :gain, keyword_init: true)

  # The total line's color: the design system's neutral secondary text token.
  TOTAL_COLOR = "var(--utility-text-secondary)".freeze

  attr_reader :family, :account_ids, :period

  def initialize(family:, account_ids:, period:)
    @family = family
    @account_ids = account_ids
    @period = period
  end

  # Securities the accounts have held or traded (standard kind only), ordered by name.
  def security_options
    return [] if account_ids.empty?

    @security_options ||= begin
      held_ids = Holding.where(account_id: account_ids).distinct.pluck(:security_id)
      traded_ids = Entry.where(entryable_type: "Trade", account_id: account_ids)
        .joins("JOIN trades ON trades.id = entries.entryable_id")
        .distinct
        .pluck("trades.security_id")

      Security.standard.where(id: held_ids | traded_ids).sort_by { |security| (security.name.presence || security.ticker).downcase }
    end
  end

  # The options with an open position: a quantity other than zero in their
  # account's latest holdings snapshot, or one last valued before it (see
  # carried_dates), which is also how a position is valued today. The rest have
  # been sold or moved out.
  def active_options
    return [] if account_ids.empty?

    @active_options ||= begin
      latest = Holding.where(account_id: account_ids, date: ..Date.current).group(:account_id).select("account_id, MAX(date) AS date")
      open_ids = Holding
        .joins("JOIN (#{latest.to_sql}) latest ON latest.account_id = holdings.account_id AND latest.date = holdings.date")
        .where.not(qty: 0)
        .distinct
        .pluck(:security_id)
        .to_set
        .merge(carried_dates.keys.map(&:last))

      security_options.select { |security| open_ids.include?(security.id) }
    end
  end

  # What the dashboard widget shows for `selected_ids`: the open positions when
  # nil, nothing having been picked. Without a valid selection, that is the
  # total of every option, headlined by its last value. With one, it is the
  # total of the selected securities, followed by a line per selected security.
  # Ids that are not options are ignored. `change` is how much the headlined
  # total moved between the first and last dates.
  def widget(selected_ids)
    selected = if selected_ids.nil?
      active_options
    else
      wanted = selected_ids.map(&:to_s)
      security_options.select { |security| wanted.include?(security.id.to_s) }
    end
    selected_id_strings = selected.map { |security| security.id.to_s }
    lines = series_lines(selected)
    totals = lines.first ? lines.first.series.values.map(&:value) : []

    Widget.new(
      active_options: active_options,
      closed_options: security_options - active_options,
      selected_ids: selected_id_strings,
      follows_open: selected_ids.nil? && selected.any?,
      series: lines,
      chart_data: totals.any? ? chart_data(lines) : nil,
      headline: totals.last,
      change: (totals.last - totals.first if totals.any?),
      chart_key: Digest::MD5.hexdigest([ period.start_date, period.end_date, *selected_id_strings ].join(","))[0, 8]
    )
  end

  # Hash in the shape the multi-series-chart controller reads. Every line
  # shares the date grid, and the controller reads the dates and their labels
  # from the first one, so the rest carry only their values.
  def chart_data(lines)
    series = lines.each_with_index.map do |line, index|
      {
        name: line.name,
        color: line.color,
        values: line.series.values.map { |value| index.zero? ? chart_date(value).merge(chart_value(value)) : chart_value(value) }
      }
    end

    { granularity: period.interval == "1 month" ? "month" : "day", currency: family.currency, series: series }
  end

  private
    # The lines of the widget for `selected` securities (options, in order). No
    # lines when there are no investment accounts or the period starts after
    # today, since there is no data to show.
    def series_lines(selected)
      return [] if account_ids.empty? || effective_end_date < period.start_date

      if selected.empty?
        [ SeriesLine.new(name: I18n.t("pages.dashboard.investment_gains.all_investments"), color: TOTAL_COLOR, series: series_of(daily_points(gains_rows(security_options.map(&:id)))), security: nil) ]
      else
        rows = gains_rows(selected.map { |security| security.id })
        rows_by_security = rows.group_by { |row| row.security_id.to_s }

        total = SeriesLine.new(name: I18n.t("pages.dashboard.investment_gains.total"), color: TOTAL_COLOR, series: series_of(daily_points(rows)), security: nil)
        lines = selected.each_with_index.map do |security, index|
          SeriesLine.new(
            name: security.name.presence || security.ticker,
            color: Category::COLORS[index % Category::COLORS.size],
            series: series_of(daily_points(rows_by_security.fetch(security.id.to_s, []))),
            security: security
          )
        end

        [ total, *lines ]
      end
    end

    # Today is the last day charted: a period that runs past it has no later data.
    def effective_end_date
      [ period.end_date, Date.current ].min
    end

    # One row per security and grid date: what its holdings are worth that
    # day, less what its trades with a quantity cost up to that day, summed
    # over the accounts. Holdings count only on the day they are recorded, so
    # a position that is gone is worth nothing. An account is read as of its
    # latest holdings snapshot when the grid runs past it (today, before the
    # day's sync), so its last known value is carried forward rather than
    # dropped to zero. So is an open position last valued before that snapshot.
    #
    # Two flat queries and a running sum here: the data is a few thousand rows
    # at most, and a single query joining the grid to running totals left
    # Postgres misjudging its size and picking slow plans.
    def gains_rows(security_ids)
      pairs = account_security_pairs(security_ids)
      return [] if pairs.empty?

      dates = grid_dates
      snapshot_dates = latest_snapshot_dates
      as_of = ->(pair, date) { [ date, snapshot_dates[pair.first], carried_dates[pair] ].compact.min }
      read_dates = pairs.flat_map { |pair| dates.map { |date| as_of.(pair, date) } }.uniq

      values = held_values(pairs, read_dates)
      payments = paid_amounts(pairs)

      gains = Hash.new(0)
      pairs.each do |pair|
        paid = payments.fetch(pair, [])
        invested = 0
        next_payment = 0

        dates.each do |date|
          read_date = as_of.(pair, date)
          while next_payment < paid.size && paid[next_payment].first <= read_date
            invested += paid[next_payment].last
            next_payment += 1
          end
          gains[[ pair.last, date ]] += values.fetch([ *pair, read_date ], 0) - invested
        end
      end

      gains.map { |(security_id, date), gain| GainRow.new(security_id: security_id, date: date, gain: gain) }
        .sort_by { |row| [ row.security_id.to_s, row.date ] }
    end

    # [account_id, security_id] for each position in `security_ids` the accounts
    # hold or trade.
    def account_security_pairs(security_ids)
      held = Holding.where(account_id: account_ids, security_id: security_ids)
      traded = Entry.where(entryable_type: "Trade", account_id: account_ids)
        .joins("JOIN trades ON trades.id = entries.entryable_id")
        .where("trades.qty <> 0")
        .where(trades: { security_id: security_ids })

      held.distinct.pluck(:account_id, :security_id) | traded.distinct.pluck("entries.account_id", "trades.security_id")
    end

    # The period's dates, a step of its interval apart from its start, plus
    # the last day charted.
    def grid_dates
      count, unit = period.interval.split
      step = count.to_i.public_send(unit)
      dates = []
      date = period.start_date
      while date <= effective_end_date
        dates << date
        date = period.start_date + (step * dates.size)
      end
      dates | [ effective_end_date ]
    end

    def chart_date(value)
      { date: value.date.iso8601, label: value.date_formatted, short_label: I18n.l(value.date, format: axis_format) }
    end

    def chart_value(value)
      { value: value.value.amount.to_f.round(2) }
    end

    # The chart names the years under a monthly axis. A weekly one covers more
    # than a year too, so its labels carry the year themselves.
    def axis_format
      { "1 month" => "%b", "1 week" => "%b %Y" }.fetch(period.interval, :short)
    end

    # [date, gain] for each grid date of the rows, the gains of the rows that
    # share a date added up.
    def daily_points(rows)
      rows
        .group_by(&:date)
        .sort_by(&:first)
        .map { |date, group| [ date, group.sum { |row| row.gain.to_d } ] }
    end

    # One series from [date, gain] points, sorted by date.
    def series_of(points)
      money = ->(amount) { Money.new(amount, family.currency) }

      values = points.each_with_index.map do |(date, gain), i|
        previous = i.zero? ? gain : points[i - 1][1]
        Series::Value.new(
          date: date,
          date_formatted: Series.format_date(date),
          value: money.(gain),
          trend: Trend.new(current: money.(gain), previous: money.(previous), favorable_direction: "up")
        )
      end

      Series.new(
        start_date: period.start_date,
        end_date: effective_end_date,
        interval: period.interval,
        values: values,
        favorable_direction: "up"
      )
    end

    # Each account's latest holdings date up to the last day charted.
    def latest_snapshot_dates
      Holding.where(account_id: account_ids)
        .where(date: ..effective_end_date)
        .group(:account_id)
        .maximum(:date)
    end

    # { [account_id, security_id] => date } of the open positions last valued
    # before their account's latest snapshot. A provider can date each holding
    # by its own price, so one import can span several days.
    def carried_dates
      @carried_dates ||= begin
        last_dates = Holding.where(account_id: account_ids, date: ..Date.current).group(:account_id, :security_id).maximum(:date)
        snapshot_dates = last_dates.group_by { |(account_id, _), _| account_id }.transform_values { |rows| rows.map(&:last).max }

        Holding::CurrentForInvestmentAccounts.new(account_ids).relation
          .where(date: ..Date.current)
          .where.not(account_provider_id: nil)
          .group(:account_id, :security_id)
          .maximum(:date)
          .select { |pair, date| date == last_dates[pair] && date < snapshot_dates[pair.first] }
      end
    end

    # { [account_id, security_id, date] => value in the family currency } for
    # the holdings of `pairs` on `dates`.
    def held_values(pairs, dates)
      rows = Holding
        .where(account_id: pairs.map(&:first).uniq, security_id: pairs.map(&:last).uniq, date: dates)
        .group(:account_id, :security_id, :date)
        .pluck(:account_id, :security_id, :date, converted_sum_sql("holdings"))

      rows.each_with_object({}) do |(account_id, security_id, date, value), values|
        values[[ account_id, security_id, date ]] = value.to_d if value
      end
    end

    # { [account_id, security_id] => [[date, amount], ...] sorted by date }:
    # what each position's trades with a quantity cost each day, in the family
    # currency, up to the last day charted. As in Totals, the quantity says
    # whether it was a buy or a sale, since some providers sign the amount the
    # other way round, and income paid in the asset itself cost nothing.
    def paid_amounts(pairs)
      rows = Entry
        .where(entryable_type: "Trade", account_id: pairs.map(&:first).uniq)
        .where(date: ..effective_end_date)
        .joins("JOIN trades ON trades.id = entries.entryable_id")
        .where("trades.qty <> 0")
        .where("COALESCE(trades.investment_activity_label, '') NOT IN ('Dividend', 'Interest')")
        .where(trades: { security_id: pairs.map(&:last).uniq })
        .group("entries.account_id", "trades.security_id", "entries.date")
        .order("entries.date")
        .pluck("entries.account_id", "trades.security_id", "entries.date", converted_sum_sql("entries", "SIGN(trades.qty) * ABS(entries.amount)"))

      rows.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |(account_id, security_id, date, amount), paid|
        paid[[ account_id, security_id ]] << [ date, amount.to_d ] if amount
      end
    end

    # The sum of `amount` over `table` in the family currency, each row converted
    # at the stored rate on its own date (see ExchangeRate.rate_sql).
    def converted_sum_sql(table, amount = "#{table}.amount")
      rate = ExchangeRate.rate_sql(from: "#{table}.currency", to: ":currency", on: "#{table}.date")
      sum = Entry.sanitize_sql_array([ "SUM(#{amount} * #{rate})", { currency: family.currency } ])
      Arel.sql(sum)
    end
end
