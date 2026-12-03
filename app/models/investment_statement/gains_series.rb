require "digest/md5"

# Cumulative investment gains for the dashboard widget. Gains are measured
# from inception, not from the period start, and are converted to the family
# currency on each day's rate, so every point is comparable with the others.
#
# A security's gain on a date is what its holdings are worth that day, less the
# money put into them up to then (see InvestmentStatement::PositionGains). The
# total is the sum of the same per-security gains, so the lines always add up to
# it. A security with no rate into the family currency is in neither.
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

  # The options with an open position, as positions are valued today. The rest
  # have been sold or moved out.
  def active_options
    return [] if account_ids.empty?

    @active_options ||= begin
      open_ids = position_gains(Date.current).open_security_ids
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
        charted = selected.select { |security| rows_by_security.key?(security.id.to_s) }
        lines = charted.each_with_index.map do |security, index|
          SeriesLine.new(
            name: security.name.presence || security.ticker,
            color: Category::COLORS[index % Category::COLORS.size],
            series: series_of(daily_points(rows_by_security.fetch(security.id.to_s))),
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

    # One row per security and grid date.
    def gains_rows(security_ids)
      position_gains(effective_end_date).rows(security_ids, grid_dates)
    end

    def position_gains(end_date)
      @position_gains ||= {}
      @position_gains[end_date] ||= InvestmentStatement::PositionGains.new(family: family, account_ids: account_ids, end_date: end_date)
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
      { value: value.value.amount.to_f.round(value.value.currency.default_precision) }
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
end
