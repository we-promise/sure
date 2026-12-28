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

  # Part of the cache key: bump it when the calculation or what is cached changes.
  CACHE_VERSION = "v2".freeze

  # The total line's color: the design system's neutral secondary text token.
  TOTAL_COLOR = "var(--utility-text-secondary)".freeze

  attr_reader :family, :account_ids, :period

  def initialize(family:, account_ids:, period:)
    @family = family
    @account_ids = account_ids
    @period = period
  end

  # Securities the accounts have held or traded (standard kind only), ordered by
  # name. One with no rate into the family currency can't be charted in any period,
  # so it is not among them.
  def security_options
    @security_options ||= Security.where(id: gains.keys).sort_by { |security| (security.name.presence || security.ticker).downcase }
  end

  # The options with an open position, as positions are valued today. The rest
  # have been sold or moved out.
  def active_options
    @active_options ||= security_options.select { |security| figures[:open_ids].include?(security.id) }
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

    # "day" leaves out the chart's year row: the labels carry the year when the
    # axis spans years, and a long period has more years than the row fits.
    { granularity: "day", currency: family.currency, series: series }
  end

  private
    # The lines of the widget for `selected` securities (options, in order). No
    # lines when there are no investment accounts or the period starts after
    # today, since there is no data to show.
    def series_lines(selected)
      return [] if account_ids.empty? || effective_end_date < period.start_date

      if selected.empty?
        [ SeriesLine.new(name: I18n.t("pages.dashboard.investment_gains.all_investments"), color: TOTAL_COLOR, series: series_of(daily_points(security_options)), security: nil) ]
      else
        total = SeriesLine.new(name: I18n.t("pages.dashboard.investment_gains.total"), color: TOTAL_COLOR, series: series_of(daily_points(selected)), security: nil)
        lines = selected.each_with_index.map do |security, index|
          SeriesLine.new(
            name: security.name.presence || security.ticker,
            color: Category::COLORS[index % Category::COLORS.size],
            series: series_of(daily_points([ security ])),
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

    # { security id => its gain on each of the grid dates }
    def gains
      figures[:gains]
    end

    # The gains of every security and the ids of the open ones. A selection only
    # picks among them, so one entry serves them all.
    def figures
      @figures ||= if account_ids.empty?
        { open_ids: Set.new, gains: {} }
      else
        Rails.cache.fetch(cache_key) do
          position_gains = InvestmentStatement::PositionGains.new(family: family, account_ids: account_ids)
          rows = position_gains.rows(held_or_traded_ids, grid_dates)

          {
            open_ids: position_gains.open_security_ids,
            gains: rows.group_by(&:security_id).transform_values { |security_rows| security_rows.sort_by(&:date).map { |row| row.gain.to_d } }
          }
        end
      end
    end

    # Everything the gains are worked out from. Editing a trade, what a holding or a
    # lot cost, a split or a rate need not write to the accounts nor wait for a sync,
    # so each is in the key by itself. So are the provider links, as unlinking one
    # clears it from the holdings without touching them. The gains run up to today.
    def cache_key
      [
        "investment_statement", "gains_series", CACHE_VERSION, ExchangeRate::CONVERSION_CACHE_VERSION,
        family.build_cache_key("investment_gains", invalidate_on_data_updates: true),
        Digest::MD5.hexdigest(account_ids.sort.join(",")),
        period.start_date, effective_end_date, period.interval, Date.current,
        family.entries_cache_version, family.holdings_version,
        version_of(HoldingLot.where(account_id: account_ids)), version_of(AccountProvider.where(account_id: account_ids)), version_of(Security::Split),
        ExchangeRate.updated_at_version
      ]
    end

    # The count catches a deletion.
    def version_of(records)
      count, max_at = records.pick(Arel.sql("COUNT(*)"), Arel.sql("MAX(updated_at)"))
      "#{count}-#{max_at&.to_f}"
    end

    def held_or_traded_ids
      held_ids = Holding.where(account_id: account_ids).distinct.pluck(:security_id)
      traded_ids = Entry.where(entryable_type: "Trade", account_id: account_ids)
        .joins("JOIN trades ON trades.id = entries.entryable_id")
        .distinct
        .pluck("trades.security_id")

      Security.standard.where(id: held_ids | traded_ids).ids
    end

    # The period's dates, a step of its interval apart from its start, plus
    # the last day charted.
    def grid_dates
      @grid_dates ||= begin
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
    end

    def chart_date(value)
      { date: value.date.iso8601, label: value.date_formatted, short_label: I18n.l(value.date, format: axis_format) }
    end

    def chart_value(value)
      { value: value.value.amount.to_f.round(value.value.currency.default_precision) }
    end

    # Weekly and monthly axes span years, so their labels carry the year.
    def axis_format
      period.interval == "1 day" ? :short : "%b %Y"
    end

    # [date, gain] for each grid date, the gains of the securities added up.
    def daily_points(securities)
      return [] if securities.empty?

      grid_dates.zip(gains.values_at(*securities.map(&:id)).transpose.map(&:sum))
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
