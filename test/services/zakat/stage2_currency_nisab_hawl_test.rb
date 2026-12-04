require "minitest/autorun"
require_relative "../../../app/models/zakat/currency_converter"
require_relative "../../../app/models/zakat/currency_converter"
require_relative "../../../app/services/zakat/rules/shafii"
require_relative "../../../app/services/zakat/nisab_calculator"
require_relative "../../../app/services/zakat/hawl_calculator"
require_relative "../../../app/services/zakat/official_hijri_calendar"

class ZakatStage2CurrencyNisabHawlTest < Minitest::Test
  FX = Zakat::CurrencyConverter
  Gold = Zakat::NisabCalculator
  Calendar = Zakat::OfficialHijriCalendar
  Hawl = Zakat::HawlCalculator

  def setup
    @start = Date.new(2025, 6, 1)
    @anniversary = @start + 355
    @rules = Zakat::Rules::Shafii.new
    @converter = FX.new(rate_lookup: ->(from, to, date) {
      rate = { "ILS" => "3.60", "JOD" => "0.709" }[to]
      if rate && from == "USD" && date == @start
        { rate: rate, from: from, to: to, date: date, source: "TEST_ONLY" }
      end
    })
  end

  def test_equivalent_values_across_all_three_currencies
    { "USD" => "250", "ILS" => "900", "JOD" => "177.250" }.each do |target, expected|
      converted = @converter.convert(amount: "250", from: "USD", to: target, date: @start)
      assert_equal BigDecimal(expected), converted.amount
      assert_equal @start, converted.date
      assert_equal target == "USD" ? "identity" : "TEST_ONLY", converted.source
    end
  end

  def test_display_and_aggregation_have_separate_policies
    input = { amount: "100", from: "USD", to: "ILS", date: @start }
    assert_equal :display, @converter.convert(**input).purpose
    assert_raises(FX::AggregationPolicyRequired) { @converter.convert(**input, purpose: :aggregation) }
    result = @converter.convert(**input, purpose: :aggregation, aggregation_policy: "TEST_ONLY")
    assert_equal "TEST_ONLY", result.aggregation_policy
    assert_equal BigDecimal("360"), result.amount
    assert_equal({ from: "USD", to: "ILS", fx_rate: "3.6", fx_date: "2025-06-01",
      fx_source: "TEST_ONLY", purpose: "aggregation", aggregation_policy: "TEST_ONLY" }, result.evidence)
  end

  def test_applies_minor_units_only_at_explicit_rounding_step
    { "USD" => "1.24", "ILS" => "1.24", "JOD" => "1.235" }.each do |currency, expected|
      assert_equal BigDecimal(expected), @converter.rounded_amount(amount: "1.235", currency: currency, rounding: :half_up)
    end
  end

  def test_rejects_missing_or_wrong_date_fx
    assert_raises(FX::MissingRate) { @converter.convert(amount: 100, from: "USD", to: "ILS", date: @start + 1) }
    stale = FX.new(rate_lookup: ->(from, to, date) { { rate: "3.60", from: from, to: to, date: date - 1, source: "TEST_ONLY" } })
    assert_raises(FX::MissingRate) { stale.convert(amount: 100, from: "USD", to: "ILS", date: @start) }
  end

  def test_sh02_nisab_for_gold_at_100_usd_per_gram
    calculator = Gold.new(rules: @rules, converter: @converter)
    quote = Gold::GoldQuote.new(price_per_gram: "100", currency: "USD", date: @start, source: "TEST_ONLY")
    { "USD" => "8500", "ILS" => "30600", "JOD" => "6026.500" }.each do |currency, expected|
      result = calculator.calculate(quote: quote, currency: currency, date: @start)
      assert_equal BigDecimal(expected), result.amount
      assert_equal BigDecimal("85"), result.gold_grams
      assert_equal "TEST_ONLY", result.gold_quote.source
      assert_equal :nisab_valuation, result.fx.purpose
    end
    assert_raises(ArgumentError) { calculator.calculate(quote: quote, currency: "ILS", date: @start + 1) }
  end

  def test_sh03_exact_nisab_completes_on_confirmed_hijri_anniversary
    assert_equal :tracking, evaluate(history(@anniversary - 1)).status
    result = evaluate(history(@anniversary))
    assert_equal :completed, result.status
    assert_equal @anniversary, result.due_date
    assert_equal 4, result.calendar_evidence.size
  end

  def test_sh10_shortfall_restarts_hawl_on_next_crossing
    rows = history(@anniversary)
    rows[0].wealth = "30599"
    result = evaluate(rows)
    assert_equal :tracking, result.status
    assert_equal @start + 1, result.start_date
    assert_equal @anniversary + 1, result.due_date
  end

  def test_incomplete_balance_gaps_and_midyear_acquisition_require_review
    rows = history(@anniversary)
    rows[10].acquisition = :independent
    assert_equal :acquisition_requires_review, evaluate(rows).reason
    rows[10].wealth = nil
    assert_equal :missing_balance_or_nisab, evaluate(rows).reason
    rows.delete_at(10)
    assert_equal :incomplete_daily_history, evaluate(rows).reason
  end

  def test_first_observed_balance_above_nisab_does_not_establish_start
    rows = history(@anniversary)
    result = Hawl.new(rules: @rules, calendar: calendar).calculate(history: rows, as_of: @anniversary)
    assert_equal :unknown_crossing_date, result.reason
  end

  def test_country_coverage_and_day_30
    assert_equal :official_calendar_unavailable, evaluate(history(@anniversary), calendar("JO")).reason
    assert_equal :anniversary_day_requires_policy, calendar.anniversary(@start + 29).reason
  end

  private

    def calendar(country = "PS")
      month_starts = [[1446, 12, @start], [1447, 1, @start + 30],
        [1447, 12, @anniversary], [1448, 1, @anniversary + 29]].map do |year, month, date|
        Calendar::MonthStart.new(country: "PS", year: year, month: month, date: date, source: "TEST_ONLY")
      end
      Calendar.new(country: country, month_starts: month_starts)
    end

    def history(last_date)
      (@start..last_date).map do |date|
        Hawl::Observation.new(date: date, wealth: "30600", nisab: "30600", acquisition: :none)
      end
    end

    def evaluate(rows, source = calendar)
      Hawl.new(rules: @rules, calendar: source).calculate(history: rows, as_of: rows.last.date,
        history_starts_at_crossing: true)
    end
end
