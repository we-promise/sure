class Zakat::HawlChartComponent < ApplicationComponent
  attr_reader :result

  def initialize(result:)
    @result = result
  end

  def render?
    chart_points.any?
  end

  def chart_points
    result.series.select { |point| point.nisab.present? }
  end

  def chart_data
    {
      series: [
        { name: I18n.t("zakat.show.chart.base"), color: "var(--color-violet-500)", values: chart_points.map { |point| chart_value(point, point.base) } },
        { name: I18n.t("zakat.show.chart.nisab"), color: "var(--color-amber-500)", values: chart_points.map { |point| chart_value(point, point.nisab) } }
      ],
      granularity: "week"
    }
  end

  def currency
    result.base.currency
  end

  private
    def chart_value(point, money)
      {
        date: point.date.iso8601,
        label: helpers.format_date(point.date, :long),
        short_label: I18n.l(point.date, format: :short),
        value: money.amount.to_f
      }
    end
end
