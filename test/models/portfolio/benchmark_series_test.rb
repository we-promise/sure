require "test_helper"

class Portfolio::BenchmarkSeriesTest < ActiveSupport::TestCase
  MONDAY = Date.new(2026, 3, 30)
  BASE_DAY = MONDAY - 1

  setup do
    @security = Security.create!(ticker: "BNCH", name: "Benchmark", exchange_operating_mic: "XNAS")
  end

  test "levels rebase to 100 on the day before the first date" do
    closes BASE_DAY => 50, MONDAY => 55, MONDAY + 1 => 60

    assert_equal [ [ MONDAY, 110 ], [ MONDAY + 1, 120 ] ], series(MONDAY..MONDAY + 1).levels
  end

  test "a missing close carries the previous close forward" do
    closes BASE_DAY => 100, MONDAY => 104, MONDAY + 3 => 106

    assert_equal [ 104, 104, 104, 106 ], series(MONDAY..MONDAY + 3).levels.map(&:last)
  end

  test "a close on a date outside the grid is carried to the next date" do
    closes BASE_DAY => 100, MONDAY => 104, MONDAY + 1 => 108

    assert_equal [ [ MONDAY, 104 ], [ MONDAY + 2, 108 ] ], series([ MONDAY, MONDAY + 2 ]).levels
  end

  test "the base is the last close on or before the base day" do
    closes BASE_DAY - 9 => 40, BASE_DAY - 2 => 100, MONDAY => 105

    assert_equal [ [ MONDAY, 105 ] ], series([ MONDAY ]).levels
  end

  test "a base quoted up to ten days before the base day is used, and an older one is not" do
    closes MONDAY => 105
    base = @security.prices.create!(date: BASE_DAY - 10, price: 100, currency: "USD")

    assert_equal [ [ MONDAY, 105 ] ], series([ MONDAY ]).levels

    base.update!(date: BASE_DAY - 11)
    assert_nil series([ MONDAY ]).levels
    assert_nil series([ MONDAY ]).period_return
  end

  test "a last quote up to ten days before the last date is used, and an older one is not" do
    closes BASE_DAY => 100, MONDAY => 105

    assert_equal 105, series(MONDAY..MONDAY + 10).levels.last.last
    assert_nil series(MONDAY..MONDAY + 11).levels
    assert_nil series(MONDAY..MONDAY + 11).period_return
  end

  # The importer stores a row for every day, repeating the last quote.
  test "closes the importer carried forward do not make an old quote recent" do
    closes BASE_DAY => 100, MONDAY => 105
    (1..11).each { |n| carried MONDAY + n => 105 }

    assert_equal 105, series(MONDAY..MONDAY + 10).levels.last.last
    assert_nil series(MONDAY..MONDAY + 11).levels
  end

  # An import that starts on a day without a quote carries one it does not
  # store, so nothing says how old that quote is.
  test "carried closes with no stored quote before them give no base" do
    (0..9).each { |n| carried BASE_DAY - n => 100 }
    closes MONDAY => 105

    assert_nil series([ MONDAY ]).levels
    assert_nil series([ MONDAY ]).period_return

    closes BASE_DAY - 10 => 100
    assert_equal [ [ MONDAY, 105 ] ], series([ MONDAY ]).levels
  end

  test "a split between the base quote and the last date gives no levels and no return" do
    closes BASE_DAY - 2 => 100, MONDAY => 105, MONDAY + 1 => 53, MONDAY + 2 => 54
    split = @security.splits.create!(ex_date: MONDAY + 1, numerator: 2, denominator: 1, source: "manual")

    assert_equal [ [ MONDAY, 105 ] ], series([ MONDAY ]).levels
    assert_nil series(MONDAY..MONDAY + 1).levels
    assert_nil series(MONDAY..MONDAY + 2).period_return

    split.update!(ex_date: BASE_DAY - 1)
    assert_nil series([ MONDAY ]).levels

    split.update!(ex_date: BASE_DAY - 2)
    assert_equal [ [ MONDAY, 105 ] ], series([ MONDAY ]).levels
  end

  test "another security's split does not withhold the series" do
    closes BASE_DAY => 100, MONDAY => 105
    securities(:aapl).splits.create!(ex_date: MONDAY, numerator: 2, denominator: 1, source: "manual")

    assert_equal [ [ MONDAY, 105 ] ], series([ MONDAY ]).levels
  end

  test "no close on or before the base day gives no levels and no return" do
    closes MONDAY => 100, MONDAY + 1 => 105

    assert_nil series(MONDAY..MONDAY + 1).levels
    assert_nil series(MONDAY..MONDAY + 1).period_return
  end

  test "a security without prices, or no dates, gives no levels, return or currency" do
    assert_nil series([ MONDAY ]).levels
    assert_nil series([ MONDAY ]).period_return
    assert_nil series([ MONDAY ]).currency

    closes BASE_DAY => 100, MONDAY => 105
    assert_nil series([]).levels
    assert_nil series([]).period_return
    assert_nil series([]).currency
  end

  test "period_return is the last level over the base, minus one" do
    closes BASE_DAY => 100, MONDAY + 2 => BigDecimal("111.2")

    assert_equal BigDecimal("0.112"), series(MONDAY..MONDAY + 2).period_return
  end

  test "levels and period_return keep every decimal" do
    closes BASE_DAY => 100, MONDAY => BigDecimal("111.234")

    assert_equal [ [ MONDAY, BigDecimal("111.234") ] ], series([ MONDAY ]).levels
    assert_equal BigDecimal("0.11234"), series([ MONDAY ]).period_return

    @security.prices.find_by!(date: BASE_DAY).update!(price: 64)
    benchmark = series([ MONDAY ])
    level = benchmark.levels.last.last

    assert_equal BigDecimal("173.803125"), level
    assert_equal BigDecimal("0.73803125"), benchmark.period_return
    # A float can equal the decimal it was rounded from.
    assert_instance_of BigDecimal, level
    assert_instance_of BigDecimal, benchmark.period_return
  end

  test "a first in-period close that differs from the base is not used as the base" do
    closes BASE_DAY => 100, MONDAY => 105, MONDAY + 2 => BigDecimal("111.2")

    assert_equal BigDecimal("0.112"), series(MONDAY..MONDAY + 2).period_return
  end

  test "closes in an older currency are ignored" do
    closes BASE_DAY - 1 => 100, MONDAY => 104, MONDAY + 1 => 108
    closes({ BASE_DAY - 1 => 900, BASE_DAY => 1000, MONDAY => 1, MONDAY + 1 => 1 }, "GBP")
    closes MONDAY + 2 => 110

    benchmark = series(MONDAY..MONDAY + 2)

    assert_equal "USD", benchmark.currency
    assert_equal [ 104, 108, 110 ], benchmark.levels.map(&:last)
  end

  test "a currency that starts within the period has no base" do
    closes({ BASE_DAY => 1000, MONDAY => 1010 }, "GBX")
    closes({ MONDAY + 1 => 10 }, "GBP")

    assert_nil series(MONDAY..MONDAY + 1).levels
  end

  test "closes after the last date are ignored, whatever their currency" do
    closes({ BASE_DAY => 1000, MONDAY => 1010 }, "GBX")
    closes({ MONDAY + 1 => 10 }, "GBP")

    benchmark = series([ MONDAY ])

    assert_equal "GBX", benchmark.currency
    assert_equal [ [ MONDAY, 101 ] ], benchmark.levels
  end

  test "a last date with closes in two currencies takes the one stored last" do
    closes BASE_DAY => 100, MONDAY => 104
    travel(1.minute) { closes({ BASE_DAY => 1000, MONDAY => 1010 }, "GBX") }

    assert_equal "GBX", series([ MONDAY ]).currency
  end

  test "a zero close is read as missing" do
    closes BASE_DAY - 1 => 100, BASE_DAY => 0, MONDAY => 104, MONDAY + 1 => 0

    assert_equal [ 104, 104 ], series(MONDAY..MONDAY + 1).levels.map(&:last)
  end

  test "another security's closes are not used" do
    closes BASE_DAY => 100, MONDAY => 104
    securities(:aapl).prices.create!(date: MONDAY + 1, price: 500, currency: "USD")

    assert_equal [ 104, 104 ], series(MONDAY..MONDAY + 1).levels.map(&:last)
  end

  private
    def series(dates)
      Portfolio::BenchmarkSeries.new(security: @security, dates: dates.to_a)
    end

    def closes(prices, currency = "USD")
      prices.each { |date, price| @security.prices.create!(date: date, price: price, currency: currency) }
    end

    def carried(prices)
      prices.each { |date, price| @security.prices.create!(date: date, price: price, currency: "USD", carried_forward: true) }
    end
end
