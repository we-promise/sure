require "test_helper"

class Security::PriceChartTest < ActiveSupport::TestCase
  # A market data reset can delete prices while the drawer is loading.
  test "a first close deleted after it was read does not stop the chart" do
    security = Security.create!(ticker: "GONE", name: "Gone")
    { 3 => 100, 1 => 50 }.each { |days, price| security.prices.create!(date: days.days.ago.to_date, price: price, currency: "USD") }
    chart = Security::PriceChart.new(security, period: Period.last_30_days)
    security.prices.delete_all

    assert_nil chart.split
    assert_equal(-50, chart.trend.value.amount)
  end
end
