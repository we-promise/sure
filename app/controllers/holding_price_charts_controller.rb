# The price history chart in a holding's drawer: the security's stored closes
# over the picked period. It renders in its own frame, so picking a period
# reloads the chart and leaves the rest of the drawer as it is.
class HoldingPriceChartsController < ApplicationController
  include Periodable

  before_action :set_holding

  def show
    @series = @holding.security.price_series(period: @period)
    if @series
      @split = latest_split_within(@series)
      @chart = @split ? without_changes(@series.as_json) : @series.as_json
    end
    # Prices are only stored from when the security was first held, so a
    # long period can start before the first close.
    @comparison_label = if @series && @series.start_date > @period.start_date
      t(".vs_available_history")
    else
      @period.comparison_label
    end
  end

  private
    # A period picked on one security's chart is not the user's default for the
    # Dashboard, the account charts and Reports.
    def remember_period?
      false
    end

    # A split leaves closes in different shares: a stored close is not
    # restated, and one fetched after the split is restated by some providers
    # and not by others, so a change cannot be told from the split itself. That
    # holds for closes before the split too, since a refresh refetches only the
    # recent ones, so every split up to today counts. A first close that repeats
    # an earlier quote is in the shares of that quote's day.
    def latest_split_within(series)
      security = @holding.security
      first_close = series.first.value
      quoted_on = security.prices
        .where(currency: first_close.currency.iso_code, price: first_close.amount, date: ..series.start_date, carried_forward: false)
        .maximum(:date) || series.start_date

      security.splits.where(ex_date: quoted_on.next_day..Date.current).order(:ex_date).last
    end

    # The same line with no change on it: the chart colours the line by the
    # overall change and gives each point's own in its tooltip.
    def without_changes(chart)
      flat = ->(price) { Trend.new(current: price, previous: price) }

      chart.merge(
        trend: flat.call(chart[:trend].current),
        values: chart[:values].map { |point| point.merge(trend: flat.call(point[:value])) }
      )
    end

    def set_holding
      @holding = Current.family.holdings
                   .joins(:account)
                   .merge(Account.accessible_by(Current.user))
                   .find(params[:holding_id])
    end
end
