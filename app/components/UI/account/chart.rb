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
  def initialize(account:, period: nil, view: nil, loan_chart: nil, extra_repayment: nil, activity_filters: nil)
    @account = account
    @period = period
    @view = view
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
      account.balance_money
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

  def credit_limit?
    credit_limit_money&.positive? || false
  end

  def credit_limit_money
    return nil unless account.credit_card?

    @credit_limit_money ||= account.credit_card.credit_limit_money
  end

  def credit_limit_percent
    return BigDecimal("0") unless credit_limit?

    credit_limit_used_amount / credit_limit_amount * 100
  end

  def credit_limit_percent_label
    percent = credit_limit_percent
    if percent.positive? && percent < 1
      I18n.t("UI.account.chart.credit_limit.under_one_percent")
    else
      "#{percent.round}%"
    end
  end

  def credit_limit_aria_valuenow
    credit_limit_percent.round.clamp(0, 100)
  end

  def credit_limit_fill_percent
    value = credit_limit_percent.clamp(BigDecimal("0"), BigDecimal("100")).to_s("F")
    return value unless value.include?(".")

    value.sub(/0+\z/, "").sub(/\.\z/, "")
  end

  def credit_limit_used_amount
    [ account.balance.to_d, BigDecimal("0") ].max
  end

  def credit_limit_amount
    credit_limit_money.amount
  end

  def credit_limit_over_limit?
    credit_limit_used_amount > credit_limit_amount
  end

  # Signed balance, not the clamped used amount: an overpaid card holds credit
  # beyond its limit, so its available credit exceeds the limit rather than
  # stopping at it. The clamp stays on the used amount for the bar and %.
  def credit_limit_available_money
    Money.new(credit_limit_amount - account.balance.to_d, account.currency)
  end

  def credit_limit_over_limit_money
    Money.new(credit_limit_used_amount - credit_limit_amount, account.currency)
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
      base_money = view == "gains" ? gains_money : account.balance_money
      base_money.exchange_to(account.family.currency)
    rescue Money::ConversionError
      nil
    end
  end

  def view
    @view ||= "balance"
  end

  # Read by the trend, its comparison label and the chart mount; built once.
  def series
    @series ||= account.balance_series(period: period, view: view)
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
    fields = {}
    if @period && @period.key.blank?
      fields[:start_date] = @period.start_date.iso8601
      fields[:end_date] = @period.end_date.iso8601
    end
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
    def chart_params
      return { chart_view: view } if account.supports_trades?
      return {} unless @extra_repayment&.applied?

      { tab: "extra_repayments", extra_payment: @extra_repayment.to_params }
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
