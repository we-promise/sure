require "test_helper"

class Zakah::RatesTest < ActiveSupport::TestCase
  setup do
    @day = Date.new(2026, 6, 1)
  end

  test "load normalises currency codes" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @day, rate: 1.1)

    rates = Zakah::Rates.load({
      [ "eur", "usd" ] => [ @day..@day ],
      [ "XYZ", "usd" ] => [ @day..@day ]
    })

    assert_equal 1.1, rates.find_or_fetch_rate(from: "EUR", to: "USD", date: @day).rate
  end

  test "uses the latest rate on or before the date within the lookback" do
    rates = Zakah::Rates.new([ [ "EUR", "USD", @day - 5, 1.1 ], [ "EUR", "USD", @day - 1, 1.2 ] ])

    assert_equal 1.2, rates.find_or_fetch_rate(from: "EUR", to: "USD", date: @day).rate
    assert_equal 1.1, rates.find_or_fetch_rate(from: "EUR", to: "USD", date: @day - 3).rate
    assert_equal @day - 1, rates.find_or_fetch_rate(from: "EUR", to: "USD", date: @day).date
    assert_nil rates.find_or_fetch_rate(from: "EUR", to: "USD", date: @day - 6)
  end

  test "never uses a later rate or one older than the lookback" do
    later = Zakah::Rates.new([ [ "EUR", "USD", @day + 1, 1.1 ] ])
    older = Zakah::Rates.new([ [ "EUR", "USD", @day - 6, 1.1 ] ])

    assert_nil later.find_or_fetch_rate(from: "EUR", to: "USD", date: @day)
    assert_nil older.find_or_fetch_rate(from: "EUR", to: "USD", date: @day)
  end

  test "exchange converts or raises" do
    rates = Zakah::Rates.new([ [ "EUR", "USD", @day, 1.2 ] ])

    assert_equal Money.new(120, "USD"), rates.exchange(Money.new(100, "EUR"), to: "USD", date: @day)
    assert_equal Money.new(100, "USD"), rates.exchange(Money.new(100, "USD"), to: "USD", date: @day)
    assert_raises(Money::ConversionError) do
      Zakah::Rates.new([]).exchange(Money.new(100, "EUR"), to: "USD", date: @day)
    end
  end

  test "load reads only the pairs and dates asked for, in one query" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @day - 35, rate: 1.1)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @day - 10, rate: 1.0)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: @day, rate: 1.2)
    ExchangeRate.create!(from_currency: "GBP", to_currency: "USD", date: @day, rate: 1.3)
    ExchangeRate.create!(from_currency: "GBP", to_currency: "JPY", date: @day, rate: 180)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "JPY", date: @day, rate: 170)

    rates = nil
    queries = capture_sql_queries do
      rates = Zakah::Rates.load({
        [ "EUR", "USD" ] => [ (@day - 30)..(@day - 30), @day..@day, (@day + 2)..(@day + 2) ],
        [ "GBP", "JPY" ] => [ @day..@day ]
      })
    end

    assert_equal 1, queries.size
    assert_equal 1.2, rates.find_or_fetch_rate(from: "EUR", to: "USD", date: @day).rate
    assert_nil rates.find_or_fetch_rate(from: "GBP", to: "USD", date: @day)
    assert_nil rates.find_or_fetch_rate(from: "EUR", to: "USD", date: @day - 10)
    assert_equal 1.1, rates.find_or_fetch_rate(from: "EUR", to: "USD", date: @day - 30).rate
    assert_equal 1.2, rates.find_or_fetch_rate(from: "EUR", to: "USD", date: @day + 2).rate
    assert_equal 180, rates.find_or_fetch_rate(from: "GBP", to: "JPY", date: @day).rate
    assert_nil rates.find_or_fetch_rate(from: "EUR", to: "JPY", date: @day)
  end
end
