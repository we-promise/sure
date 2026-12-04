require "minitest/autorun"
require_relative "../../../app/services/zakat/calculator"
require_relative "../../../app/services/zakat/official_hijri_calendar"

class ZakatCalculatorTest < Minitest::Test
  def setup
    @date = Date.new(2026, 6, 1)
    @start = @date - 355
    months = [ [ 1446, 1, @start ], [ 1446, 2, @start + 30 ], [ 1447, 1, @date ], [ 1447, 2, @date + 30 ] ]
    @calendar = Zakat::OfficialHijriCalendar.new(country: "PS", month_starts: months.map do |year, month, date|
      Zakat::OfficialHijriCalendar::MonthStart.new(country: "PS", year: year, month: month, date: date, source: "TEST_ONLY")
    end)
    @fx = Zakat::CurrencyConverter.new(rate_lookup: ->(from, to, _) { { "ILS" => "3.6", "JOD" => "0.709" }[to] if from == "USD" })
    @asset = { id: "a", kind: "cash", balance: 40_000, fraction: "1", currency: "ILS" }
    @quote = { unit: "price_per_gram", currency: "USD", amount: "100", source_ref: "TEST_ONLY", observed_on: @date }
  end

  def evaluate(total = 40_000, threshold = 30_600, assets: [ @asset ], currency: "ILS", policy: nil, quote: @quote)
    days = (@start..@date).map do |date|
      Zakat::HawlCalculator::Observation.new(date: date, wealth: total, nisab: threshold, acquisition: :none)
    end
    yield days if block_given?
    Zakat::Calculator.new(calendar: @calendar, converter: @fx, aggregation_policy: policy).call(
      currency: currency, date: @date, assets: assets, threshold: quote, history: days, history_starts_at_crossing: true)
  end

  def test_sh01_sh02_sh05_thresholds
    { 0 => 0, 20_000 => 0, 30_599 => 0, 30_600 => 765, 40_000 => 1000 }.each do |amount, due|
      result = evaluate(amount, assets: [ @asset.merge(balance: amount) ])
      assert_equal 30_600, result[:nisab]
      assert_equal due, result[:zakat_due]
    end
  end

  def test_sh04_sh06_sh08_no_debt_deduction_or_personal_assets
    extras = %w[personal_loan_payable personal_car personal_house personal_jewelry].map do |kind|
      @asset.merge(id: kind, kind: kind, balance: 10_000, permissible_personal_use: true)
    end
    result = evaluate(assets: [ @asset ] + extras)
    assert_equal 1000, result[:zakat_due]
    assert_equal 4, result[:items].count { |i| i[:classification] == "excluded" }
    assert_equal 0, evaluate(0, assets: extras)[:zakat_due]
  end

  def test_sh07_sh09_owned_gold_and_joint_account
    %w[investment_gold bank_account savings_account].each do |kind|
      assert_equal 1000, evaluate(assets: [ @asset.merge(kind: kind, fraction: "0.5", balance: 80_000) ])[:zakat_due]
    end
  end

  def test_sh03_sh10_reset_and_incomplete_hawl
    result = evaluate { |days| days[3].wealth = 20_000 }
    assert_equal @start + 4, result[:hawl_start]
    assert_equal "tracking", result[:status]
    assert_equal 1000, result[:estimated_zakat]
    assert_equal 0, result[:zakat_due]
  end

  def test_uncertain_transfer_cannot_silently_reset_hawl
    result = evaluate do |days|
      days[3].wealth = 20_000
      days[3].acquisition = :uncertain_transfer
    end
    assert_nil result[:zakat_due]
    assert_equal [ "transfer_requires_review" ], result[:reasons]
  end

  def test_missing_history_or_changed_balance
    assert_nil evaluate { |days| days.clear }[:zakat_due]
    assert_nil evaluate { |days| days.delete_at(2) }[:zakat_due]
    assert_nil evaluate { |days| days.last.wealth = 0 }[:zakat_due]
    assert_nil evaluate { |days| days.last.acquisition = :unknown }[:zakat_due]
  end

  def test_missing_or_unsupported_assets_block_partial_totals
    [ { kind: "crypto" }, { kind: "personal_jewelry" }, { balance: nil }, { balance: -1 },
      { fraction: nil }, { fraction: "1.01" }, { currency: "EUR" } ].each do |change|
      result = evaluate(assets: [ @asset, @asset.merge(id: "b").merge(change) ])
      assert_equal "needs_review", result[:status]
      assert_nil result[:zakat_due]
    end
    assert_nil evaluate(assets: [])[:zakat_due]
    assert_raises(ArgumentError) { evaluate(assets: [ @asset, @asset ]) }
  end

  def test_currency_consistency_and_policy
    usd = @asset.merge(currency: "USD", balance: 10_000)
    assert_equal 250, evaluate(10_000, 8500, assets: [ usd ], currency: "USD")[:zakat_due]
    assert_nil evaluate(36_000, assets: [ usd ])[:zakat_due]
    assert_equal 900, evaluate(36_000, assets: [ usd ], policy: "TEST_ONLY")[:zakat_due]
    result = evaluate(7090, "6026.500", assets: [ usd ], currency: "JOD", policy: "TEST_ONLY")
    assert_equal BigDecimal("177.250"), result[:zakat_due]
    assert_equal "0.709", result[:items].first.dig(:evidence, :fx, :fx_rate)
  end

  def test_published_amount_and_missing_quotes
    published = { unit: "published_threshold", amount: 30_600, currency: "ILS", source_ref: "TEST_ONLY" }
    assert_equal 1000, evaluate(quote: published)[:zakat_due]
    assert_nil evaluate(quote: nil)[:zakat_due]
    result = evaluate(quote: published.merge(currency: "JOD"))
    assert_equal [ "missing_exchange_rate" ], result[:reasons]
    assert_nil result[:zakat_due]
  end

  def test_round_once_after_combining_accounts
    assets = [ @asset.merge(balance: "20000.20"), @asset.merge(id: "b", balance: "20000.20") ]
    assert_equal BigDecimal("1000.01"), evaluate("40000.40", assets: assets)[:zakat_due]
  end
end
