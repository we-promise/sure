# Zakatable base against nisab over the last two zakat years, for
# multi_series_chart_controller.js.
class Zakat::HawlChartComponent < ApplicationComponent
  attr_reader :result

  def initialize(result:)
    @result = result
  end

  def render?
    result.series.size > 1
  end

  def chart_data
    {
      granularity: "week",
      series: [
        { name: t("zakat.show.chart.base"), color: "var(--color-blue-500)", values: values_for(:base) },
        { name: t("zakat.show.chart.nisab"), color: "var(--color-warning)", values: values_for(:nisab) }
      ]
    }
  end

  def currency = result.base.currency.iso_code

  private
    def values_for(attribute)
      result.series.map do |point|
        money = point.public_send(attribute)
        {
          date: point.date.iso8601,
          value: money&.amount.to_f,
          label: I18n.l(point.date, format: :long),
          short_label: I18n.l(point.date, format: "%b %Y")
        }
      end
    end
end
