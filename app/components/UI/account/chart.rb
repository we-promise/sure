class UI::Account::Chart < ApplicationComponent
  include UI::Account::HiddenParamFields

  attr_reader :account, :loan_chart

  # `loan_chart` is a Loan::PayoffChart payload, built by the controller for a
  # loan account with a schedule and nil for everything else. When present the
  # inner chart element becomes the loan balance chart -- recorded balance,
  # original schedule and projection on one axis -- and the rest of this card
  # (title, hero figure, trend, period picker, Turbo frame) is unchanged. Every
  # other account type takes the branch it always took.
  # The page's reference date travels inside the payload (`today`), so the
  # component takes no date of its own. `extra_repayment` is the Extra
  # repayments tab's Loan::ExtraRepayment, which the period picker keeps.
  # `activity_filters` are the activity feed's `q` params: the feed follows a
  # range dragged on this chart, and a period picked here keeps its filters.
  #
  # `net_contributions` is false when the request only wants a frame the chart
  # is not in (an activity feed page): Turbo discards the chart, so its
  # comparison line is not built.
  #
  # `balance_view` is "projected" to open on the projected balance; anything
  # else shows the current one.
  def initialize(account:, period: nil, view: nil, balance_view: nil, loan_chart: nil, extra_repayment: nil, activity_filters: nil, net_contributions: true)
    @account = account
    @net_contributions = net_contributions
    @period = period
    @view = view
    @balance_view = balance_view
    @loan_chart = loan_chart
    @extra_repayment = extra_repayment
    @activity_filters = activity_filters.to_h.stringify_keys
  end

  # The activity feed's own date params, which a range dragged on the chart
  # sets alongside the chart's, and the page param a new range drops.
  ACTIVITY_RANGE_PARAMS = [ %w[q[start_date] q[end_date]] ].freeze
  ACTIVITY_RESET_PARAMS = %w[page].freeze

  def loan_chart?
    loan_chart.present?
  end

  def loan_chart_id
    dom_id(account, :loan_chart)
  end

  # The series with a line inside the domain, in drawing order, each with the
  # style the controller gives it. Style is carried by the legend as well as
  # the line: solid is fact, dashed is forecast, and hue alone would fail in
  # greyscale and under deuteranopia.
  LOAN_SERIES_STYLES = {
    "actual" => { token: "--color-success", dashed: false },
    "scheduled" => { token: "--color-destructive", dashed: true },
    "projected" => { token: "--color-success", dashed: true },
    "extra" => { token: "--color-info", dashed: true }
  }.freeze

  def loan_legend
    LOAN_SERIES_STYLES.select { |key, _| loan_chart[:visible].map(&:to_s).include?(key) }
  end

  # The shading under the scheduled line, by each repayment's share. Interest
  # is hatched as well as tinted, so the two are told apart without colour.
  LOAN_SHARE_STYLES = {
    "interest_share" => { token: "--color-warning", hatched: true },
    "principal_share" => { token: "--color-info", hatched: false }
  }.freeze

  def loan_share_legend
    loan_chart[:visible].map(&:to_s).include?("scheduled") ? LOAN_SHARE_STYLES : {}
  end

  # The legend swatch matches the chart: hatched for interest, a solid tint
  # for principal, each bordered in its own colour.
  def loan_share_swatch_style(style)
    colour = "var(#{style[:token]})"
    fill = if style[:hatched]
      "background: repeating-linear-gradient(45deg, #{colour} 0 1.5px, transparent 1.5px 4px);"
    else
      "background: #{colour}; opacity: 0.4;"
    end
    "border-color: #{colour}; #{fill}"
  end

  # The share of a card's credit limit from which the chart tints the band
  # between it and the limit line.
  CARD_LIMIT_ALERT_SHARE = BigDecimal("0.8")

  # The colour of the limit line and its band. Warning, not destructive: the
  # balance line itself turns red as debt grows, and the two must stay apart.
  CARD_LIMIT_TOKEN = "--color-warning".freeze

  # How strongly the band is tinted, on the chart and in its legend swatch.
  CARD_LIMIT_BAND_OPACITY = 0.12

  # One legend entry for a line: a short stroke in its colour, dashed for a
  # forecast, beside its label.
  def legend_line_item(label, colour:, dashed: false)
    tag.li(class: "flex items-center gap-1.5") do
      tag.span(class: [ "inline-block w-4 h-0 border-t-2", ("border-dashed" if dashed) ], style: "border-color: #{colour};", aria: { hidden: true }) + label
    end
  end

  # One legend entry for a shaded area: a square swatch styled like the area.
  def legend_swatch_item(label, style:)
    tag.li(class: "flex items-center gap-1.5") do
      tag.span(class: "inline-block w-3 h-3 rounded-sm border", style: style, aria: { hidden: true }) + label
    end
  end

  # Bordered like the limit line, filled like the band.
  def card_limit_band_swatch_style
    colour = "var(#{CARD_LIMIT_TOKEN})"
    "border-color: #{colour}; background: color-mix(in srgb, #{colour} #{(CARD_LIMIT_BAND_OPACITY * 100).round}%, transparent);"
  end

  def card_limit_alert_percentage
    number_to_percentage(CARD_LIMIT_ALERT_SHARE * 100, precision: 0)
  end

  # What the time-series chart draws: the balance series and, on a card with a
  # positive credit limit, the limit as a reference line. Every other account,
  # and a card without a limit, gets the series exactly as before.
  def chart_data
    card_limit_reference ? series.as_json.merge(reference_line: card_limit_reference) : series.as_json
  end

  def card_limit_reference
    return @card_limit_reference if defined?(@card_limit_reference)

    limit = account.credit_card&.credit_limit if account.accountable_type == "CreditCard"
    @card_limit_reference = if limit&.positive?
      threshold = limit * CARD_LIMIT_ALERT_SHARE
      # The plotted point is the display amount, so 4799.999 draws at 4800.00.
      last_balance = series.values.last&.value&.for_display&.amount
      {
        value: limit.to_f,
        threshold: threshold.to_f,
        tinted: last_balance.present? && last_balance >= threshold,
        token: CARD_LIMIT_TOKEN,
        band_opacity: CARD_LIMIT_BAND_OPACITY
      }
    end
  end

  def loan_projected_payoff_date
    loan_chart[:projected_payoff_date] && Date.iso8601(loan_chart[:projected_payoff_date])
  end

  # The projection ran but the contracted repayment never clears the balance:
  # there is a line to draw and no payoff date to quote.
  def loan_projection_not_converged?
    loan_chart[:projected].any? && loan_projected_payoff_date.nil?
  end

  # Never "behind": the projection walks only the remaining contracted dates,
  # so months_saved is zero or positive. A borrower whose balance the contract
  # no longer clears has no payoff date at all and takes the not-converged
  # notice instead, with the balloon it would leave.
  def loan_schedule_comparison
    months = loan_chart[:months_saved].to_i
    return I18n.t("UI.account.chart.loan.on_schedule") if months.zero?

    I18n.t("UI.account.chart.loan.months_saved", count: months)
  end

  def loan_balloon_money
    Money.new(loan_chart[:balloon].to_f, loan_chart[:currency])
  end

  # Never negative: the card renders only with a projected payoff date, and the
  # projection converges only when today's balance is at or below the
  # contract's, so it can only save interest. A larger balance takes the
  # not-converged notice instead.
  def loan_interest_saved_money
    Money.new(loan_chart[:interest_saved].to_f, loan_chart[:currency])
  end

  def period
    @effective_period ||= begin
      p = @period || Period.last_30_days
      acc_start = account.history_start_date if p.key == "all_time"
      if acc_start.present? && acc_start > p.start_date
        Period.new(key: "all_time", start_date: acc_start, end_date: p.end_date)
      else
        p
      end
    end
  end

  def holdings_value_money
    account.balance_money - account.cash_balance_money
  end

  # Money value shown as the main indicator for the selected chart view.
  def view_balance_money
    case view
    when "balance"
      projected_balance_view? ? account.projected_balance_money : account.balance_money
    when "holdings_balance"
      holdings_value_money
    when "cash_balance"
      account.cash_balance_money
    when "gains"
      gains_money
    end
  end

  # Formatted main indicator. Gains are signed explicitly (e.g. "+€79.53") since
  # a gain of zero-or-more is otherwise indistinguishable from a balance.
  def view_balance_display
    signed_format(view_balance_money)
  end

  # Formatted family-currency amount for foreign-currency accounts, signed the
  # same way as the main indicator. Nil when no conversion applies.
  def converted_balance_display
    converted_balance_money&.then { |money| signed_format(money) }
  end

  # Label displayed above the main indicator, based on account type and chart view.
  def title
    case account.accountable_type
    when "Investment", "Crypto"
      case view
      when "balance"
        I18n.t("UI.account.chart.title.total_account_value")
      when "holdings_balance"
        I18n.t("UI.account.chart.title.holdings_value")
      when "cash_balance"
        I18n.t("UI.account.chart.title.cash_value")
      when "gains"
        I18n.t("UI.account.chart.title.total_gains")
      end
    when "Property"
      I18n.t("UI.account.chart.title.estimated_property_value")
    when "Vehicle"
      I18n.t("UI.account.chart.title.estimated_vehicle_value")
    when "CreditCard", "OtherLiability"
      I18n.t("UI.account.chart.title.debt_balance")
    when "Loan"
      # The loan balance chart plots what is still owed, principal and any
      # capitalised interest, so its title drops "principal". A loan without
      # a schedule keeps the chart, and the title, it always had.
      loan_chart? ? I18n.t("UI.account.chart.title.loan_remaining_balance") : I18n.t("UI.account.chart.title.remaining_principal_balance")
    else
      I18n.t("UI.account.chart.title.balance")
    end
  end

  def foreign_currency?
    account.currency != account.family.currency
  end

  # Main indicator converted to the family currency for foreign-currency accounts,
  # or nil when no conversion applies (same currency or missing exchange rate).
  def converted_balance_money
    return nil unless foreign_currency?

    begin
      base_money = view == "gains" || projected_balance_view? ? view_balance_money : account.balance_money
      base_money.exchange_to(account.family.currency)
    rescue Money::ConversionError
      nil
    end
  end

  # An account with scheduled (future-dated) entries can switch its main
  # figure between today's balance and the balance once they have posted.
  # The current balance stays the default. Accounts that hold trades pick a
  # view with their own select, whose tooltip already shows the projection.
  # Compared as displayed, so the switch never offers two identical figures.
  def balance_view_toggle?
    !account.supports_trades? && account.projected_balance_money.for_display != account.balance_money.for_display
  end

  def projected_balance_view?
    @balance_view == "projected" && balance_view_toggle?
  end

  # The page with the other figure: same range, activity filters and applied
  # loan extra. Only Projected is named in the URL, as Current is the default.
  def balance_view_href(projected:)
    params = chart_params.except(:balance_view).merge(custom_range_params)
    params[:balance_view] = "projected" if projected
    account_path(account, with_activity_filters(params, @activity_filters))
  end

  def view
    @view ||= "balance"
  end

  # Read by the trend, its comparison label and the chart mount; built once.
  def series
    @series ||= account.balance_series(period: period, view: view)
  end

  # The Total value view of an account that holds trades draws a second line:
  # what has been put in, net of what was taken out. Not for a period whose
  # value line starts before the line can count (see
  # Account::Chartable#net_contributions_comparable?).
  def show_net_contributions?
    return @show_net_contributions if defined?(@show_net_contributions)

    @show_net_contributions = @net_contributions && view == "balance" && account.supports_trades? &&
      account.net_contributions_comparable?(value_dates: series.values.map(&:date))
  end

  # The second line for the chart controller: each point's net contributions
  # and its difference from total value on the same date, signed, with the
  # difference as a percentage of net contributions. Rounded as the value
  # line's own points are, so the tooltip's three figures agree.
  def net_contributions_comparison
    @net_contributions_comparison ||= build_net_contributions_comparison
  end

  # The legend names a dashed line, so it shows only when there is one to
  # draw: the chart controller draws lines only from two points. Comparison
  # points sit on the value series' dates, so two of them means two values.
  def show_net_contributions_legend?
    show_net_contributions? && series.any? && net_contributions_comparison[:values].size >= 2
  end

  # A flow the line counts could not be valued (no exchange rate, or a
  # journalled position with no price that day), so the line leaves it out:
  # too low for a deposit, too high for a withdrawal, and the gap is off by
  # the same amount. Said under the legend rather than hidden.
  def net_contributions_incomplete?
    account.net_contributions_incomplete?(period: period, value_dates: series.values.map(&:date))
  end

  # The chart's data. With the comparison line, the tooltip sets the value
  # line's percentage beside the difference's, so both are written in the
  # page's locale (#localized_percent).
  def chart_data_json
    data = chart_data
    return data.to_json unless show_net_contributions?

    data.merge(values: data[:values].map { |value| value.merge(trend: localized_trend(value[:trend])) }).to_json
  end

  # The legend under the chart names both lines. The value line takes its
  # trend colour from the series, so its swatch does too; the contributions
  # swatch is dashed in text-secondary, the colour the controller draws that
  # line in. Style as well as hue tells them apart, as on the loan legend.
  def net_contributions_legend
    [
      { label: I18n.t("UI.account.chart.views.total_value"), swatch_class: "border-solid", color: series.trend&.color },
      { label: I18n.t("UI.account.chart.net_contributions.label"), swatch_class: "border-dashed border-current text-secondary", color: nil }
    ]
  end

  # Current total unrealized gains, taken from the series so the main indicator
  # always matches the last point of the chart (there is no stored gains column).
  def gains_money
    series.values.last&.value || Money.new(0, account.currency)
  end

  # A loan's chart offers a subset of the shared periods
  # (Loan::PayoffChart::WINDOW_KEYS); every other chart offers every period.
  def period_picker_options
    Loan::PayoffChart.window_options if loan_chart?
  end

  # What each period link carries besides the period. Picking one reloads
  # the page, which rebuilds an applied extra only from its params, so the
  # links keep it, and the tab it was applied from.
  #
  # They also keep the activity feed's filters, except a date filter a drag
  # set: a preset replaces the dragged range, so activity dates equal to that
  # range's bounds go with it. Activity dates set to anything else were set
  # by hand and stay.
  def period_picker_extra_params
    with_activity_filters(chart_params, activity_filters_outliving_range)
  end

  # The custom row re-applies the range already shown, so it keeps every
  # activity filter.
  def period_picker_custom_extra_params
    with_activity_filters(chart_params, @activity_filters)
  end

  # Hidden fields the chart-view select submits with the view, as
  # [name, value] pairs: a range dragged on the chart (a custom period, which
  # unlike a preset is not remembered for the user) and the activity feed's
  # filters, so switching between balance, holdings, cash and gains keeps the
  # selection and the activity it filters.
  def chart_view_hidden_fields
    fields = custom_range_params
    fields[:q] = @activity_filters if @activity_filters.present?
    flatten_params(fields)
  end

  # A saved period the loan chart does not offer shows the whole life, so its
  # picker reads All.
  def period_picker_selected
    return period unless loan_chart?

    Loan::PayoffChart::WINDOW_KEYS.include?(period.key.to_s) ? period.key.to_s : "all_time"
  end

  # On a loan the change line compares today's balance with the amount
  # borrowed, whatever window is picked (owner review of #3474).
  def trend
    return series.trend unless loan_chart?

    Trend.new(current: account.balance_money, previous: account.loan.original_balance,
              favorable_direction: account.favorable_direction)
  end

  def comparison_label
    return I18n.t("UI.account.chart.loan.since_start") if loan_chart?

    start_date = series.start_date
    return period.comparison_label if start_date.blank?

    if start_date > period.start_date
      I18n.t("UI.account.chart.vs_available_history")
    else
      period.comparison_label
    end
  end

  private
    def build_net_contributions_comparison
      values_by_date = series.values.index_by(&:date)

      points = account.balance_series(period: period, view: :net_contributions, value_series: series).values.filter_map do |point|
        value_point = values_by_date[point.date]
        next unless value_point

        contributions = point.value.for_display
        {
          date: point.date,
          value: contributions,
          difference: comparison_difference(Trend.new(current: value_point.value.for_display, previous: contributions))
        }
      end

      {
        label: I18n.t("UI.account.chart.net_contributions.label"),
        difference_label: I18n.t("UI.account.chart.net_contributions.difference"),
        values: points
      }
    end

    # The Trend as the tooltip reads it, with its percentage signed and in the
    # page's locale. Zero over zero has no ratio, so no percentage, where
    # Trend#percent says 0.0, and neither has a negative base (more taken out
    # than put in), which Trend would divide by its magnitude. A zero base
    # under a non-zero value stays infinite: `percent` serializes as null and
    # the formatted text says so.
    def comparison_difference(trend)
      json = trend.as_json
      return json.merge(percent: nil, percent_formatted: nil) if trend.previous.negative? || (trend.previous.zero? && trend.current.zero?)
      return json unless trend.percent.finite?

      formatted = localized_percent(trend.percent)
      json.merge(percent_formatted: trend.percent.positive? ? "+#{formatted}" : formatted)
    end

    # The value line's point trend with its percentage in the page's locale,
    # unsigned as the tooltip has always shown it.
    def localized_trend(trend)
      return trend unless trend.respond_to?(:percent) && trend.percent.finite?

      trend.as_json.merge(percent_formatted: localized_percent(trend.percent))
    end

    def localized_percent(percent)
      ActiveSupport::NumberHelper.number_to_percentage(percent, precision: 1, locale: I18n.locale)
    end

    def chart_params
      return { chart_view: view } if account.supports_trades?

      params = {}
      params[:balance_view] = "projected" if projected_balance_view?
      params.merge!(tab: "extra_repayments", extra_payment: @extra_repayment.to_params) if @extra_repayment&.applied?
      params
    end

    # A range dragged on the chart. Unlike a preset it is not remembered for
    # the user, so a link that reloads the chart has to carry it.
    def custom_range_params
      return {} unless @period && @period.key.blank?

      { start_date: @period.start_date.iso8601, end_date: @period.end_date.iso8601 }
    end

    def with_activity_filters(params, filters)
      filters.present? ? params.merge(q: filters) : params
    end

    def activity_filters_outliving_range
      return @activity_filters if period.key.present?

      @activity_filters.reject do |key, value|
        (key == "start_date" && value == period.start_date.iso8601) ||
          (key == "end_date" && value == period.end_date.iso8601)
      end
    end

    # Prefixes positive gains with "+"; other views keep plain Money formatting.
    def signed_format(money)
      return money.format unless view == "gains" && money.amount.positive?

      "+#{money.format}"
    end
end
