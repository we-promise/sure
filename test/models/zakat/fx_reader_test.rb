require "test_helper"

class Zakat::FxReaderTest < ActiveSupport::TestCase
  test "uses identity or the exact stored direction and date without fetching" do
    date = Date.current - 14
    ExchangeRate.create!(date: date - 1, from_currency: "EUR", to_currency: "USD", rate: "1.1")
    ExchangeRate.create!(date: date + 1, from_currency: "EUR", to_currency: "USD", rate: "1.2")
    ExchangeRate.expects(:find_or_fetch_rate).never
    reader = Zakat::FxReader.new(dates: [ date ], target: "USD")
    assert_equal :stale, reader.call(from: "EUR", on: date).validation
    assert_nil reader.convert(BigDecimal("1000"), reader.call(from: "EUR", on: date))
    assert_equal :identity, reader.call(from: "USD", on: date).kind

    row = ExchangeRate.create!(date: date, from_currency: "EUR", to_currency: "USD", rate: "1.125")
    reader = Zakat::FxReader.new(dates: [ date ], target: "USD")
    evidence = reader.call(from: "EUR", on: date)
    assert_equal row.id, evidence.row_id
    assert_equal BigDecimal("1125.01125"), reader.convert(BigDecimal("1000.01"), evidence)
  end

  test "a future-only quote has provenance but cannot convert money" do
    date = Date.current - 5
    row = ExchangeRate.create!(date: date + 1, from_currency: "MGA", to_currency: "USD", rate: "0.00025")
    reader = Zakat::FxReader.new(dates: [ date ], target: "USD")
    evidence = reader.call(from: "MGA", on: date)
    assert_equal :future, evidence.validation
    assert_equal row.id, evidence.row_id
    assert_nil reader.convert(BigDecimal("4000"), evidence)
  end
end
