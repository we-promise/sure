require "test_helper"
require "ostruct"

class ExchangeRate::ImporterTest < ActiveSupport::TestCase
  include ProviderTestHelper

  setup do
    @provider = mock
  end

  test "syncs missing rates from provider" do
    ExchangeRate.delete_all

    provider_response = provider_success_response([
      OpenStruct.new(from: "USD", to: "EUR", date: 2.days.ago.to_date, rate: 1.3),
      OpenStruct.new(from: "USD", to: "EUR", date: 1.day.ago.to_date, rate: 1.4),
      OpenStruct.new(from: "USD", to: "EUR", date: Date.current, rate: 1.5)
    ])

    @provider.expects(:fetch_exchange_rates)
             .with(from: "USD", to: "EUR", start_date: get_provider_fetch_start_date(2.days.ago.to_date), end_date: Date.current)
             .returns(provider_response)

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: 2.days.ago.to_date,
      end_date: Date.current
    ).import_provider_rates

    db_rates = ExchangeRate.where(from_currency: "USD", to_currency: "EUR", date: 2.days.ago.to_date..Date.current)
                           .order(:date)

    assert_equal 3, db_rates.count
    assert_equal 1.3, db_rates[0].rate
    assert_equal 1.4, db_rates[1].rate
    assert_equal 1.5, db_rates[2].rate
    assert_not ExchangeRatePair.find_by!(from_currency: "USD", to_currency: "EUR").quoted_directly?
  end

  test "records that the provider answered a pair with neither side USD" do
    ExchangeRate.delete_all
    ExchangeRatePair.delete_all

    @provider.expects(:fetch_exchange_rates)
             .with(from: "KZT", to: "RUB", start_date: get_provider_fetch_start_date(Date.current), end_date: Date.current)
             .returns(provider_success_response([ OpenStruct.new(from: "KZT", to: "RUB", date: Date.current, rate: 0.16) ]))

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "KZT",
      to: "RUB",
      start_date: Date.current,
      end_date: Date.current
    ).import_provider_rates

    assert ExchangeRatePair.find_by!(from_currency: "KZT", to_currency: "RUB").quoted_directly?
  end

  test "syncs diff when some rates already exist" do
    ExchangeRate.delete_all

    # Pre-populate DB with the first two days
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: 3.days.ago.to_date, rate: 1.2)
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: 2.days.ago.to_date, rate: 1.25)

    provider_response = provider_success_response([
      OpenStruct.new(from: "USD", to: "EUR", date: 1.day.ago.to_date, rate: 1.3)
    ])

    @provider.expects(:fetch_exchange_rates)
             .with(from: "USD", to: "EUR", start_date: get_provider_fetch_start_date(1.day.ago.to_date), end_date: Date.current)
             .returns(provider_response)

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: 3.days.ago.to_date,
      end_date: Date.current
    ).import_provider_rates

    forward_rates = ExchangeRate.where(from_currency: "USD", to_currency: "EUR").order(:date)
    assert_equal 4, forward_rates.count
    assert_equal [ 1.2, 1.25, 1.3, 1.3 ], forward_rates.map(&:rate)
  end

  # A rate stored where there was none is one a balance may have had to do
  # without, so it is passed to the balance refresh. A row that already
  # existed was usable, whether the import leaves it or corrects it, so it is
  # not.
  test "passes only the rates it newly stored to the balance refresh" do
    ExchangeRate.delete_all
    yesterday = 1.day.ago.to_date
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: yesterday, rate: 1.3)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: yesterday, rate: (BigDecimal("1") / BigDecimal("1.3")).round(12))

    @provider.expects(:fetch_exchange_rates)
             .with(from: "USD", to: "EUR", start_date: get_provider_fetch_start_date(yesterday), end_date: Date.current)
             .returns(provider_success_response([
               OpenStruct.new(from: "USD", to: "EUR", date: yesterday, rate: 1.35),
               OpenStruct.new(from: "USD", to: "EUR", date: Date.current, rate: 1.4)
             ]))

    refreshed = nil
    ExchangeRateBalanceRefreshJob.expects(:perform_later).with { |rates| refreshed = rates }.once

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: yesterday,
      end_date: Date.current,
      clear_cache: true
    ).import_provider_rates

    assert_equal [ [ "EUR", "USD", Date.current ], [ "USD", "EUR", Date.current ] ],
                 refreshed.map { |rate| [ rate[:from], rate[:to], rate[:date] ] }.sort
    assert_equal BigDecimal("1.35"), ExchangeRate.find_by(from_currency: "USD", to_currency: "EUR", date: yesterday).rate,
                 "precondition: the existing row was corrected, not left alone"
    refreshed.each do |rate|
      stored = ExchangeRate.find_by!(from_currency: rate[:from], to_currency: rate[:to], date: rate[:date])
      assert_equal stored.created_at, rate[:stored_at], "each rate carries the time it was stored"
    end
  end

  # The rates are stored either way; a queue that cannot take the refresh is
  # recorded for support rather than failing the import.
  test "a refresh that cannot be queued is logged and the import completes" do
    ExchangeRate.delete_all
    @provider.expects(:fetch_exchange_rates)
             .returns(provider_success_response([ OpenStruct.new(from: "USD", to: "EUR", date: Date.current, rate: 1.4) ]))
    ExchangeRateBalanceRefreshJob.expects(:perform_later).raises(StandardError, "queue unavailable")

    assert_difference -> { DebugLogEntry.where(category: "exchange_rates").count }, 1 do
      ExchangeRate::Importer.new(
        exchange_rate_provider: @provider,
        from: "USD",
        to: "EUR",
        start_date: Date.current,
        end_date: Date.current,
        clear_cache: true
      ).import_provider_rates
    end

    assert ExchangeRate.exists?(from_currency: "USD", to_currency: "EUR", date: Date.current)
  end

  test "no provider calls when all rates exist" do
    ExchangeRate.delete_all

    (3.days.ago.to_date..Date.current).each_with_index do |date, idx|
      ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date:, rate: 1.2 + idx * 0.01)
    end

    @provider.expects(:fetch_exchange_rates).never

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: 3.days.ago.to_date,
      end_date: Date.current
    ).import_provider_rates
  end

  # A helpful "reset" option for when we need to refresh provider data
  test "full upsert if clear_cache is true" do
    ExchangeRate.delete_all

    # Seed DB with stale data
    (2.days.ago.to_date..Date.current).each do |date|
      ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date:, rate: 1.0)
    end

    provider_response = provider_success_response([
      OpenStruct.new(from: "USD", to: "EUR", date: 2.days.ago.to_date, rate: 1.3),
      OpenStruct.new(from: "USD", to: "EUR", date: 1.day.ago.to_date, rate: 1.4),
      OpenStruct.new(from: "USD", to: "EUR", date: Date.current,        rate: 1.5)
    ])

    @provider.expects(:fetch_exchange_rates)
             .with(from: "USD", to: "EUR", start_date: get_provider_fetch_start_date(2.days.ago.to_date), end_date: Date.current)
             .returns(provider_response)

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: 2.days.ago.to_date,
      end_date: Date.current,
      clear_cache: true
    ).import_provider_rates

    db_rates = ExchangeRate.where(from_currency: "USD", to_currency: "EUR").order(:date)
    assert_equal [ 1.3, 1.4, 1.5 ], db_rates.map(&:rate)
  end

  test "clear_cache carries the provider rate over the dates it skips instead of keeping stale rates" do
    ExchangeRate.delete_all

    (2.days.ago.to_date..Date.current).each do |date|
      ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date:, rate: 1.0)
    end

    # The provider skips yesterday (a weekend or holiday)
    provider_response = provider_success_response([
      OpenStruct.new(from: "USD", to: "EUR", date: 2.days.ago.to_date, rate: 1.3),
      OpenStruct.new(from: "USD", to: "EUR", date: Date.current,        rate: 1.5)
    ])

    @provider.expects(:fetch_exchange_rates)
             .with(from: "USD", to: "EUR", start_date: get_provider_fetch_start_date(2.days.ago.to_date), end_date: Date.current)
             .returns(provider_response)

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: 2.days.ago.to_date,
      end_date: Date.current,
      clear_cache: true
    ).import_provider_rates

    db_rates = ExchangeRate.where(from_currency: "USD", to_currency: "EUR").order(:date)
    assert_equal [ 1.3, 1.3, 1.5 ], db_rates.map(&:rate)
  end

  test "clear_cache keeps stored rates from before the provider's first rate" do
    ExchangeRate.delete_all

    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: 10.days.ago.to_date, rate: 0.9)
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: 9.days.ago.to_date, rate: 0.95)
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: 1.day.ago.to_date, rate: 1.0)

    # The provider's history starts later than the stored history
    provider_response = provider_success_response([
      OpenStruct.new(from: "USD", to: "EUR", date: 1.day.ago.to_date, rate: 1.3),
      OpenStruct.new(from: "USD", to: "EUR", date: Date.current, rate: 1.5)
    ])

    @provider.expects(:fetch_exchange_rates)
             .with(from: "USD", to: "EUR", start_date: get_provider_fetch_start_date(10.days.ago.to_date), end_date: Date.current)
             .returns(provider_response)

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: 10.days.ago.to_date,
      end_date: Date.current,
      clear_cache: true
    ).import_provider_rates

    rates = ExchangeRate.where(from_currency: "USD", to_currency: "EUR").order(:date).pluck(:date, :rate).to_h
    assert_equal 0.9, rates[10.days.ago.to_date]
    assert_equal 0.95, rates[9.days.ago.to_date]
    assert_equal 0.95, rates[8.days.ago.to_date]
    assert_equal 1.3, rates[1.day.ago.to_date]
    assert_equal 1.5, rates[Date.current]
  end

  test "clamps end_date to today when future date is provided" do
    ExchangeRate.delete_all

    future_date = Date.current + 3.days

    provider_response = provider_success_response([
      OpenStruct.new(from: "USD", to: "EUR", date: Date.current, rate: 1.6)
    ])

    @provider.expects(:fetch_exchange_rates)
             .with(from: "USD", to: "EUR", start_date: get_provider_fetch_start_date(Date.current), end_date: Date.current)
             .returns(provider_response)

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: Date.current,
      end_date: future_date
    ).import_provider_rates

    # 1 forward rate + 1 inverse rate
    assert_equal 2, ExchangeRate.count
  end

  test "upserts inverse rates alongside forward rates" do
    ExchangeRate.delete_all

    provider_response = provider_success_response([
      OpenStruct.new(from: "USD", to: "EUR", date: Date.current, rate: 0.85)
    ])

    @provider.expects(:fetch_exchange_rates)
             .with(from: "USD", to: "EUR", start_date: get_provider_fetch_start_date(Date.current), end_date: Date.current)
             .returns(provider_response)

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: Date.current,
      end_date: Date.current
    ).import_provider_rates

    forward = ExchangeRate.find_by(from_currency: "USD", to_currency: "EUR", date: Date.current)
    inverse = ExchangeRate.find_by(from_currency: "EUR", to_currency: "USD", date: Date.current)

    assert_not_nil forward, "Forward rate should be stored"
    assert_not_nil inverse, "Inverse rate should be computed and stored"
    assert_in_delta 0.85, forward.rate.to_f, 0.0001
    assert_in_delta (1.0 / 0.85), inverse.rate.to_f, 0.0001
  end

  test "fresh provider values overwrite stale DB rows within the sync window" do
    ExchangeRate.delete_all

    # Day 1: correct, Day 2: missing (gap), Day 3: stale/wrong, Today: missing.
    # The gap at day 2 causes effective_start_date = day 2, so the LOCF loop
    # covers days 2-4. Day 3's stale value should be overwritten by the
    # provider's fresh value (provider wins over DB).
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: 3.days.ago.to_date, rate: 0.86)
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: 1.day.ago.to_date, rate: 0.9253)

    provider_response = provider_success_response([
      OpenStruct.new(from: "USD", to: "EUR", date: 2.days.ago.to_date, rate: 0.87),
      OpenStruct.new(from: "USD", to: "EUR", date: 1.day.ago.to_date, rate: 0.88),
      OpenStruct.new(from: "USD", to: "EUR", date: Date.current,        rate: 0.89)
    ])

    @provider.expects(:fetch_exchange_rates)
             .with(from: "USD", to: "EUR", start_date: get_provider_fetch_start_date(2.days.ago.to_date), end_date: Date.current)
             .returns(provider_response)

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: 3.days.ago.to_date,
      end_date: Date.current
    ).import_provider_rates

    db_rates = ExchangeRate.where(from_currency: "USD", to_currency: "EUR").order(:date)
    assert_equal 4, db_rates.count
    assert_equal [ 0.86, 0.87, 0.88, 0.89 ], db_rates.map(&:rate)
  end

  test "backfills missing inverse rates when forward rates already exist" do
    ExchangeRate.delete_all

    # Create forward rates without inverses (simulating pre-inverse-computation data)
    (2.days.ago.to_date..Date.current).each_with_index do |date, idx|
      ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: date, rate: 0.85 + idx * 0.01)
    end

    # All forward rates exist, so no provider call — but inverse backfill should fire
    @provider.expects(:fetch_exchange_rates).never

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: 2.days.ago.to_date,
      end_date: Date.current
    ).import_provider_rates

    inverse_rates = ExchangeRate.where(from_currency: "EUR", to_currency: "USD").order(:date)
    assert_equal 3, inverse_rates.count

    inverse_rates.each do |inv|
      forward = ExchangeRate.find_by(from_currency: "USD", to_currency: "EUR", date: inv.date)
      assert_in_delta (1.0 / forward.rate.to_f), inv.rate.to_f, 0.0001
    end
  end

  test "logs error and imports nothing when provider returns only zero and nil rates" do
    ExchangeRate.delete_all
    ExchangeRatePair.delete_all

    provider_response = provider_success_response([
      OpenStruct.new(from: "USD", to: "EUR", date: 2.days.ago.to_date, rate: 0),
      OpenStruct.new(from: "USD", to: "EUR", date: 1.day.ago.to_date,  rate: nil),
      OpenStruct.new(from: "USD", to: "EUR", date: Date.current,        rate: 0)
    ])

    @provider.expects(:fetch_exchange_rates).returns(provider_response)

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: 2.days.ago.to_date,
      end_date: Date.current
    ).import_provider_rates

    assert_equal 0, ExchangeRate.where(from_currency: "USD", to_currency: "EUR").count
  end

  test "skips inverse rates that would round to zero" do
    ExchangeRate.delete_all

    provider_response = provider_success_response([
      OpenStruct.new(from: "BTC", to: "XYZ", date: Date.current, rate: 2e13)
    ])

    @provider.expects(:fetch_exchange_rates).returns(provider_response)

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "BTC",
      to: "XYZ",
      start_date: Date.current,
      end_date: Date.current
    ).import_provider_rates

    assert_equal 2e13, ExchangeRate.find_by!(from_currency: "BTC", to_currency: "XYZ", date: Date.current).rate
    assert_not ExchangeRate.exists?(from_currency: "XYZ", to_currency: "BTC")
  end

  test "imports a cross from same-day USD legs and carries the cross over a gap" do
    ExchangeRate.delete_all
    window = { start_date: get_provider_fetch_start_date(1.day.ago.to_date), end_date: Date.current }

    @provider.expects(:fetch_exchange_rates).with(from: "KZT", to: "RUB", **window)
             .returns(provider_error_response(StandardError.new("no KZT/RUB")))
    @provider.expects(:fetch_exchange_rates).with(from: "KZT", to: "USD", **window)
             .returns(provider_success_response([
               OpenStruct.new(from: "KZT", to: "USD", date: 1.day.ago.to_date, rate: 0.002),
               OpenStruct.new(from: "KZT", to: "USD", date: Date.current, rate: 0.0022)
             ]))
    @provider.expects(:fetch_exchange_rates).with(from: "USD", to: "RUB", **window)
             .returns(provider_success_response([ OpenStruct.new(from: "USD", to: "RUB", date: 1.day.ago.to_date, rate: 80) ]))

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "KZT",
      to: "RUB",
      start_date: 1.day.ago.to_date,
      end_date: Date.current
    ).import_provider_rates

    rates = ExchangeRate.where(from_currency: "KZT", to_currency: "RUB").order(:date).pluck(:rate).map(&:to_f)
    assert_equal [ 0.16, 0.16 ], rates
    assert_equal 2, ExchangeRate.where(from_currency: "RUB", to_currency: "KZT").count
  end

  test "derives a pair from its USD legs when the provider answers it with no rates" do
    ExchangeRate.delete_all
    window = { start_date: get_provider_fetch_start_date(Date.current), end_date: Date.current }

    @provider.expects(:fetch_exchange_rates).with(from: "KZT", to: "RUB", **window).returns(provider_success_response([]))
    @provider.expects(:fetch_exchange_rates).with(from: "KZT", to: "USD", **window)
             .returns(provider_success_response([ OpenStruct.new(from: "KZT", to: "USD", date: Date.current, rate: 0.002) ]))
    @provider.expects(:fetch_exchange_rates).with(from: "USD", to: "RUB", **window)
             .returns(provider_success_response([ OpenStruct.new(from: "USD", to: "RUB", date: Date.current, rate: 80) ]))

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "KZT",
      to: "RUB",
      start_date: Date.current,
      end_date: Date.current
    ).import_provider_rates

    assert_equal 0.16, ExchangeRate.find_by!(from_currency: "KZT", to_currency: "RUB", date: Date.current).rate.to_f
  end

  test "reports the direct failure when a USD leg fails too" do
    ExchangeRate.delete_all
    window = { start_date: get_provider_fetch_start_date(Date.current), end_date: Date.current }

    @provider.expects(:fetch_exchange_rates).with(from: "KZT", to: "RUB", **window)
             .returns(provider_error_response(StandardError.new("no KZT/RUB")))
    @provider.expects(:fetch_exchange_rates).with(from: "KZT", to: "USD", **window)
             .returns(provider_error_response(StandardError.new("no KZT/USD")))
    Sentry.expects(:capture_exception).with do |error, options|
      error.is_a?(ExchangeRate::Importer::MissingExchangeRateError) &&
        error.message.include?("Provider error: no KZT/RUB") &&
        options == { level: :warning }
    end

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "KZT",
      to: "RUB",
      start_date: Date.current,
      end_date: Date.current
    ).import_provider_rates

    assert_equal 0, ExchangeRate.count
  end

  test "does not derive a pair the provider has quoted before from its USD legs" do
    ExchangeRate.delete_all
    ExchangeRatePair.record_direct_quote(from: "KZT", to: "RUB")

    @provider.expects(:fetch_exchange_rates).once.returns(provider_error_response(StandardError.new("timeout")))

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "KZT",
      to: "RUB",
      start_date: Date.current,
      end_date: Date.current
    ).import_provider_rates

    assert_equal 0, ExchangeRate.count
  end

  test "handles rate limit error gracefully" do
    ExchangeRate.delete_all

    rate_limit_error = Provider::TwelveData::RateLimitError.new("Rate limit exceeded")

    @provider.expects(:fetch_exchange_rates).once.returns(
      provider_error_response(rate_limit_error)
    )

    # Should not raise — logs warning and returns without importing
    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: Date.current,
      end_date: Date.current
    ).import_provider_rates

    assert_equal 0, ExchangeRate.count, "No rates should be imported on rate limit error"
  end

  # === Clamping tests (Phase 2) ===

  test "advances gapfill start when pair predates provider history" do
    ExchangeRate.delete_all
    ExchangeRatePair.delete_all

    # Provider only returns rates starting 5 days ago (simulating limited history).
    # start_date is 30 days ago — provider can't serve anything before 5 days ago.
    provider_response = provider_success_response([
      OpenStruct.new(from: "USD", to: "EUR", date: 5.days.ago.to_date, rate: 1.1),
      OpenStruct.new(from: "USD", to: "EUR", date: 4.days.ago.to_date, rate: 1.2),
      OpenStruct.new(from: "USD", to: "EUR", date: 3.days.ago.to_date, rate: 1.3),
      OpenStruct.new(from: "USD", to: "EUR", date: 2.days.ago.to_date, rate: 1.4),
      OpenStruct.new(from: "USD", to: "EUR", date: 1.day.ago.to_date,  rate: 1.5),
      OpenStruct.new(from: "USD", to: "EUR", date: Date.current,        rate: 1.6)
    ])

    @provider.expects(:fetch_exchange_rates).returns(provider_response)

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: 30.days.ago.to_date,
      end_date: Date.current
    ).import_provider_rates

    forward_rates = ExchangeRate.where(from_currency: "USD", to_currency: "EUR").order(:date)
    assert_equal 6, forward_rates.count
    assert_equal 5.days.ago.to_date, forward_rates.first.date

    pair = ExchangeRatePair.find_by(from_currency: "USD", to_currency: "EUR")
    assert_equal 5.days.ago.to_date, pair.first_provider_rate_on
  end

  test "pre-coverage fallback picks earliest valid provider row, skipping zero leaders" do
    ExchangeRate.delete_all
    ExchangeRatePair.delete_all

    provider_response = provider_success_response([
      OpenStruct.new(from: "USD", to: "EUR", date: 4.days.ago.to_date, rate: 0),
      OpenStruct.new(from: "USD", to: "EUR", date: 3.days.ago.to_date, rate: nil),
      OpenStruct.new(from: "USD", to: "EUR", date: 2.days.ago.to_date, rate: 1.3),
      OpenStruct.new(from: "USD", to: "EUR", date: 1.day.ago.to_date,  rate: 1.4),
      OpenStruct.new(from: "USD", to: "EUR", date: Date.current,        rate: 1.5)
    ])

    @provider.expects(:fetch_exchange_rates).returns(provider_response)

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: 30.days.ago.to_date,
      end_date: Date.current
    ).import_provider_rates

    pair = ExchangeRatePair.find_by(from_currency: "USD", to_currency: "EUR")
    assert_equal 2.days.ago.to_date, pair.first_provider_rate_on
  end

  test "first_provider_rate_on is moved earlier when provider extends backward coverage" do
    ExchangeRate.delete_all
    ExchangeRatePair.delete_all

    ExchangeRatePair.create!(
      from_currency: "USD", to_currency: "EUR",
      first_provider_rate_on: 3.days.ago.to_date,
      provider_name: ExchangeRate.provider_name
    )

    # Provider now returns an earlier date with clear_cache
    provider_response = provider_success_response([
      OpenStruct.new(from: "USD", to: "EUR", date: 10.days.ago.to_date, rate: 1.0),
      OpenStruct.new(from: "USD", to: "EUR", date: 9.days.ago.to_date,  rate: 1.1),
      OpenStruct.new(from: "USD", to: "EUR", date: Date.current,         rate: 1.5)
    ])

    @provider.expects(:fetch_exchange_rates).returns(provider_response)

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: 30.days.ago.to_date,
      end_date: Date.current,
      clear_cache: true
    ).import_provider_rates

    pair = ExchangeRatePair.find_by!(from_currency: "USD", to_currency: "EUR")
    assert_equal 10.days.ago.to_date, pair.first_provider_rate_on
  end

  test "first_provider_rate_on is reset when Frankfurter replaces a keyless Twelve Data" do
    ExchangeRate.delete_all
    ExchangeRatePair.delete_all
    Setting.stubs(:exchange_rate_provider).returns("twelve_data")
    Setting.stubs(:twelve_data_api_key).returns(nil)

    ExchangeRatePair.create!(
      from_currency: "USD", to_currency: "EUR",
      first_provider_rate_on: 10.days.ago.to_date,
      provider_name: "twelve_data"
    )

    provider_response = provider_success_response([
      OpenStruct.new(from: "USD", to: "EUR", date: 3.days.ago.to_date, rate: 1.3),
      OpenStruct.new(from: "USD", to: "EUR", date: Date.current,        rate: 1.5)
    ])

    @provider.expects(:fetch_exchange_rates).returns(provider_response)

    with_env_overrides("EXCHANGE_RATE_PROVIDER" => nil, "TWELVE_DATA_API_KEY" => nil) do
      ExchangeRate::Importer.new(
        exchange_rate_provider: @provider,
        from: "USD",
        to: "EUR",
        start_date: 30.days.ago.to_date,
        end_date: Date.current,
        clear_cache: true
      ).import_provider_rates
    end

    pair = ExchangeRatePair.find_by!(from_currency: "USD", to_currency: "EUR")
    assert_equal "frankfurter", pair.provider_name
    assert_equal 3.days.ago.to_date, pair.first_provider_rate_on
  end

  test "pair metadata keeps the name of the provider that fetched, even if settings change mid-import" do
    ExchangeRate.delete_all
    ExchangeRatePair.delete_all
    Setting.stubs(:exchange_rate_provider).returns("twelve_data")
    Setting.stubs(:twelve_data_api_key).returns(nil)

    provider_response = provider_success_response([
      OpenStruct.new(from: "USD", to: "EUR", date: 3.days.ago.to_date, rate: 1.3),
      OpenStruct.new(from: "USD", to: "EUR", date: Date.current,        rate: 1.5)
    ])

    with_env_overrides("EXCHANGE_RATE_PROVIDER" => nil, "TWELVE_DATA_API_KEY" => nil) do
      # A Twelve Data key is saved while the keyless Frankfurter fallback is fetching.
      Provider::Frankfurter.any_instance.expects(:fetch_exchange_rates)
        .with { ENV["TWELVE_DATA_API_KEY"] = "new-key" }.returns(provider_response)

      ExchangeRate.import_provider_rates(from: "USD", to: "EUR", start_date: 30.days.ago.to_date, end_date: Date.current, clear_cache: true)
    end

    assert_equal "frankfurter", ExchangeRatePair.find_by!(from_currency: "USD", to_currency: "EUR").provider_name
  end

  test "first_provider_rate_on is NOT moved forward when provider shrinks coverage" do
    ExchangeRate.delete_all
    ExchangeRatePair.delete_all

    ExchangeRatePair.create!(
      from_currency: "USD", to_currency: "EUR",
      first_provider_rate_on: 10.days.ago.to_date,
      provider_name: ExchangeRate.provider_name
    )

    # Provider now only returns from 3 days ago (shrunk window)
    provider_response = provider_success_response([
      OpenStruct.new(from: "USD", to: "EUR", date: 3.days.ago.to_date, rate: 1.3),
      OpenStruct.new(from: "USD", to: "EUR", date: Date.current,        rate: 1.5)
    ])

    @provider.expects(:fetch_exchange_rates).returns(provider_response)

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: 30.days.ago.to_date,
      end_date: Date.current,
      clear_cache: true
    ).import_provider_rates

    pair = ExchangeRatePair.find_by!(from_currency: "USD", to_currency: "EUR")
    assert_equal 10.days.ago.to_date, pair.first_provider_rate_on
  end

  test "incremental sync on pre-coverage pair skips pre-coverage window" do
    ExchangeRate.delete_all
    ExchangeRatePair.delete_all

    start_date = 30.days.ago.to_date
    clamp_date = 5.days.ago.to_date
    ExchangeRatePair.create!(
      from_currency: "USD", to_currency: "EUR",
      first_provider_rate_on: clamp_date,
      provider_history_checked_from: start_date,
      provider_name: ExchangeRate.provider_name
    )

    # Seed DB with rates from clamp to yesterday
    (clamp_date..1.day.ago.to_date).each_with_index do |date, idx|
      ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: date, rate: 1.0 + idx * 0.01)
    end

    # Provider returns today's rate
    provider_response = provider_success_response([
      OpenStruct.new(from: "USD", to: "EUR", date: Date.current, rate: 1.5)
    ])

    @provider.expects(:fetch_exchange_rates)
             .with(from: "USD", to: "EUR",
                   start_date: get_provider_fetch_start_date(Date.current),
                   end_date: Date.current)
             .returns(provider_response)

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: start_date,
      end_date: Date.current
    ).import_provider_rates

    assert_equal 1.5, ExchangeRate.find_by(from_currency: "USD", to_currency: "EUR", date: Date.current).rate
  end

  test "skips provider call when all rates exist in clamped range" do
    ExchangeRate.delete_all
    ExchangeRatePair.delete_all

    clamp_date = 3.days.ago.to_date
    ExchangeRatePair.create!(
      from_currency: "USD", to_currency: "EUR",
      first_provider_rate_on: clamp_date,
      provider_history_checked_from: 30.days.ago.to_date,
      provider_name: ExchangeRate.provider_name
    )

    (clamp_date..Date.current).each_with_index do |date, idx|
      ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: date, rate: 1.0 + idx * 0.01)
    end

    @provider.expects(:fetch_exchange_rates).never

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: 30.days.ago.to_date,
      end_date: Date.current
    ).import_provider_rates
  end

  test "backfills older history once when account history predates the first rate marker" do
    ExchangeRate.delete_all
    ExchangeRatePair.delete_all

    start_date = 30.days.ago.to_date
    first_provider_rate_on = 10.days.ago.to_date
    previously_checked_from = first_provider_rate_on
    ExchangeRatePair.create!(
      from_currency: "USD",
      to_currency: "EUR",
      first_provider_rate_on: first_provider_rate_on,
      provider_history_checked_from: previously_checked_from,
      provider_name: ExchangeRate.provider_name
    )

    (first_provider_rate_on..Date.current).each do |date|
      ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date:, rate: 1.0)
    end

    fetch_start = get_provider_fetch_start_date(start_date)
    provider_response = provider_success_response(
      (fetch_start..Date.current).map do |date|
        OpenStruct.new(from: "USD", to: "EUR", date:, rate: 1.0 + (date - fetch_start).to_i / 1000.0)
      end
    )

    @provider.expects(:fetch_exchange_rates)
             .once
             .with(from: "USD", to: "EUR", start_date: fetch_start, end_date: Date.current)
             .returns(provider_response)

    2.times do
      ExchangeRate::Importer.new(
        exchange_rate_provider: @provider,
        from: "USD",
        to: "EUR",
        start_date: start_date,
        end_date: Date.current
      ).import_provider_rates
    end

    pair = ExchangeRatePair.find_by!(from_currency: "USD", to_currency: "EUR")
    assert_equal fetch_start, pair.first_provider_rate_on
    assert_equal fetch_start, pair.provider_history_checked_from
    forward_dates = ExchangeRate.where(from_currency: "USD", to_currency: "EUR").pluck(:date)
    inverse_dates = ExchangeRate.where(from_currency: "EUR", to_currency: "USD").pluck(:date)
    assert_includes forward_dates, start_date
    assert_includes inverse_dates, start_date
  end

  test "tracks the queried boundary when the database already contains a continuous prefix" do
    ExchangeRate.delete_all
    ExchangeRatePair.delete_all

    start_date = 30.days.ago.to_date
    prefetched_through = start_date + 7.days
    first_provider_rate_on = 10.days.ago.to_date
    ExchangeRatePair.create!(
      from_currency: "USD",
      to_currency: "EUR",
      first_provider_rate_on: first_provider_rate_on,
      provider_history_checked_from: first_provider_rate_on,
      provider_name: ExchangeRate.provider_name
    )

    (start_date..prefetched_through).each do |date|
      ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date:, rate: 1.0)
    end
    (first_provider_rate_on..Date.current).each do |date|
      ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date:, rate: 1.0)
    end

    first_missing_date = prefetched_through + 1.day
    fetch_start = get_provider_fetch_start_date(first_missing_date)
    assert_operator fetch_start, :>, start_date
    provider_response = provider_success_response(
      (fetch_start..Date.current).map do |date|
        OpenStruct.new(from: "USD", to: "EUR", date:, rate: 1.1 + (date - fetch_start).to_i / 1000.0)
      end
    )

    @provider.expects(:fetch_exchange_rates)
             .once
             .with(from: "USD", to: "EUR", start_date: fetch_start, end_date: Date.current)
             .returns(provider_response)

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: start_date,
      end_date: Date.current
    ).import_provider_rates

    pair = ExchangeRatePair.find_by!(from_currency: "USD", to_currency: "EUR")
    assert_equal fetch_start, pair.provider_history_checked_from
    assert_equal Date.current, ExchangeRate.where(from_currency: "USD", to_currency: "EUR").maximum(:date)
    assert_equal (Date.current - start_date).to_i + 1, ExchangeRate.where(from_currency: "USD", to_currency: "EUR", date: start_date..Date.current).count
  end

  test "retries earlier history when a successful response does not establish earlier coverage" do
    ExchangeRate.delete_all
    ExchangeRatePair.delete_all

    start_date = 30.days.ago.to_date
    first_provider_rate_on = 10.days.ago.to_date
    previously_checked_from = first_provider_rate_on
    ExchangeRatePair.create!(
      from_currency: "USD",
      to_currency: "EUR",
      first_provider_rate_on: first_provider_rate_on,
      provider_history_checked_from: previously_checked_from,
      provider_name: ExchangeRate.provider_name
    )

    (first_provider_rate_on..Date.current).each do |date|
      ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date:, rate: 1.0)
    end

    fetch_start = get_provider_fetch_start_date(start_date)
    provider_response = provider_success_response(
      (first_provider_rate_on..Date.current).map do |date|
        OpenStruct.new(from: "USD", to: "EUR", date:, rate: 1.0 + (date - first_provider_rate_on).to_i / 1000.0)
      end
    )

    @provider.expects(:fetch_exchange_rates)
             .twice
             .with(from: "USD", to: "EUR", start_date: fetch_start, end_date: Date.current)
             .returns(provider_response)

    2.times do
      ExchangeRate::Importer.new(
        exchange_rate_provider: @provider,
        from: "USD",
        to: "EUR",
        start_date: start_date,
        end_date: Date.current
      ).import_provider_rates
    end

    pair = ExchangeRatePair.find_by!(from_currency: "USD", to_currency: "EUR")
    assert_equal first_provider_rate_on, pair.first_provider_rate_on
    assert_equal first_provider_rate_on, pair.provider_history_checked_from
    assert_not ExchangeRate.exists?(from_currency: "USD", to_currency: "EUR", date: start_date)
  end

  test "incomplete history probes cool down without suppressing earlier requests or later retries" do
    travel_to Time.current.change(hour: 12)
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    ExchangeRate.delete_all
    ExchangeRatePair.delete_all
    end_date = Date.current
    start_date = end_date - 30.days
    first_date = end_date - 10.days
    ExchangeRatePair.create!(from_currency: "USD", to_currency: "EUR",
      first_provider_rate_on: first_date, provider_history_checked_from: first_date,
      provider_name: ExchangeRate.provider_name)
    response = provider_success_response(
      (first_date..end_date).map { |date| OpenStruct.new(from: "USD", to: "EUR", date: date, rate: 1.1) }
    )
    @provider.expects(:fetch_exchange_rates).times(3)
      .with(from: "USD", to: "EUR", start_date: get_provider_fetch_start_date(start_date), end_date: end_date)
      .returns(response)
    @provider.expects(:fetch_exchange_rates).once
      .with(from: "USD", to: "EUR", start_date: get_provider_fetch_start_date(start_date - 1.day), end_date: end_date)
      .returns(response)
    import = ->(requested_start) {
      ExchangeRate::Importer.new(exchange_rate_provider: @provider, from: "USD", to: "EUR",
        start_date: requested_start, end_date: end_date).import_provider_rates
    }

    import.call(start_date)
    assert_nil import.call(start_date), "cached complete dates should skip another historical probe during cooldown"
    import.call(start_date - 1.day)
    ExchangeRate::Importer.new(exchange_rate_provider: @provider, from: "USD", to: "EUR",
      start_date: start_date, end_date: end_date, clear_cache: true).import_provider_rates
    travel 23.hours do
      next_date = end_date + 1.day
      @provider.expects(:fetch_exchange_rates).once
        .with(from: "USD", to: "EUR", start_date: get_provider_fetch_start_date(next_date), end_date: next_date) do |*|
          travel 2.hours # The incremental response arrives after the historical cooldown expires.
          true
        end.returns(provider_success_response([
          OpenStruct.new(from: "USD", to: "EUR", date: next_date, rate: 1.2)
        ]))
      ExchangeRate::Importer.new(exchange_rate_provider: @provider, from: "USD", to: "EUR",
        start_date: start_date, end_date: next_date).import_provider_rates
    end
    travel 1.day + 1.second do
      import.call(start_date)
    end
    pair = ExchangeRatePair.find_by!(from_currency: "USD", to_currency: "EUR")
    assert_equal first_date, pair.provider_history_checked_from
    assert_not ExchangeRate.exists?(from_currency: "USD", to_currency: "EUR", date: start_date)
  end

  test "empty successful history does not prevent a later complete backfill" do
    ExchangeRate.delete_all
    ExchangeRatePair.delete_all
    start_date = 30.days.ago.to_date
    previous_boundary = 10.days.ago.to_date
    pair = ExchangeRatePair.create!(from_currency: "USD", to_currency: "EUR",
      first_provider_rate_on: previous_boundary, provider_history_checked_from: previous_boundary,
      provider_name: ExchangeRate.provider_name)
    @provider.expects(:fetch_exchange_rates).returns(provider_success_response([]))
    importer = -> {
      ExchangeRate::Importer.new(exchange_rate_provider: @provider, from: "USD", to: "EUR",
        start_date: start_date, end_date: Date.current)
    }
    importer.call.import_provider_rates
    assert_equal previous_boundary, pair.reload.provider_history_checked_from

    fetch_start = get_provider_fetch_start_date(start_date)
    @provider.expects(:fetch_exchange_rates).returns(provider_success_response(
      (fetch_start..Date.current).map { |date| OpenStruct.new(from: "USD", to: "EUR", date: date, rate: 1.1) }
    ))
    importer.call.import_provider_rates
    assert_equal fetch_start, pair.reload.provider_history_checked_from
    assert ExchangeRate.exists?(from_currency: "USD", to_currency: "EUR", date: start_date)
    assert ExchangeRate.exists?(from_currency: "EUR", to_currency: "USD", date: start_date)
  end

  test "does not advance checked history boundary when provider request fails" do
    ExchangeRate.delete_all
    ExchangeRatePair.delete_all

    start_date = 30.days.ago.to_date
    previously_checked_from = 10.days.ago.to_date
    ExchangeRatePair.create!(
      from_currency: "USD",
      to_currency: "EUR",
      first_provider_rate_on: 10.days.ago.to_date,
      provider_history_checked_from: previously_checked_from,
      provider_name: ExchangeRate.provider_name
    )

    @provider.expects(:fetch_exchange_rates).once.returns(
      provider_error_response(Provider::TwelveData::RateLimitError.new("Rate limit exceeded"))
    )

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: start_date,
      end_date: Date.current
    ).import_provider_rates

    pair = ExchangeRatePair.find_by!(from_currency: "USD", to_currency: "EUR")
    assert_equal previously_checked_from, pair.provider_history_checked_from
  end

  test "discards a provider response when the configured provider changes in flight" do
    Setting.stubs(:twelve_data_api_key).returns("test-key")
    ExchangeRate.delete_all
    ExchangeRatePair.delete_all

    original_provider = Setting.exchange_rate_provider
    original_env_provider = ENV["EXCHANGE_RATE_PROVIDER"]
    begin
      ENV.delete("EXCHANGE_RATE_PROVIDER")
      Setting.exchange_rate_provider = "twelve_data"
      pair = ExchangeRatePair.for_pair(from: "USD", to: "EUR")
      pair.update!(
        first_provider_rate_on: 2.days.ago.to_date,
        provider_history_checked_from: 2.days.ago.to_date
      )

      response = provider_success_response([
        OpenStruct.new(from: "USD", to: "EUR", date: Date.current, rate: 1.2)
      ])
      provider = Object.new
      provider.define_singleton_method(:fetch_exchange_rates) do |**_arguments|
        Setting.exchange_rate_provider = "yahoo_finance"
        ExchangeRatePair.for_pair(from: "USD", to: "EUR")
        response
      end

      result = ExchangeRate::Importer.new(
        exchange_rate_provider: provider,
        provider_name: "twelve_data",
        from: "USD",
        to: "EUR",
        start_date: Date.current,
        end_date: Date.current
      ).import_provider_rates

      pair.reload
      assert_equal 0, result
      assert_equal "yahoo_finance", pair.provider_name
      assert_nil pair.first_provider_rate_on
      assert_nil pair.provider_history_checked_from
      assert_equal 0, ExchangeRate.count
    ensure
      ENV["EXCHANGE_RATE_PROVIDER"] = original_env_provider
      Setting.exchange_rate_provider = original_provider
    end
  end

  test "rolls back both rate directions when the provider changes between upserts" do
    Setting.stubs(:twelve_data_api_key).returns("test-key")
    ExchangeRate.delete_all
    ExchangeRatePair.delete_all

    original_env_provider = ENV["EXCHANGE_RATE_PROVIDER"]
    begin
      start_date = 3.days.ago.to_date
      end_date = Date.current
      fetch_start = get_provider_fetch_start_date(start_date)
      response = provider_success_response(
        (fetch_start..end_date).map do |date|
          OpenStruct.new(from: "USD", to: "EUR", date:, rate: 1.1 + (date - fetch_start).to_i / 1000.0)
        end
      )

      @provider.expects(:fetch_exchange_rates)
               .twice
               .with(from: "USD", to: "EUR", start_date: fetch_start, end_date: end_date)
               .returns(response)

      ENV["EXCHANGE_RATE_PROVIDER"] = "twelve_data"
      importer = ExchangeRate::Importer.new(
        exchange_rate_provider: @provider,
        provider_name: "twelve_data",
        from: "USD",
        to: "EUR",
        start_date: start_date,
        end_date: end_date
      )
      original_upsert_rows = importer.method(:upsert_rows)
      upsert_calls = 0
      importer.define_singleton_method(:upsert_rows) do |rows|
        result = original_upsert_rows.call(rows)
        upsert_calls += 1
        ENV["EXCHANGE_RATE_PROVIDER"] = "yahoo_finance" if upsert_calls == 1
        result
      end

      ExchangeRate::BalanceRefresh.expects(:enqueue).never
      assert_equal 0, importer.import_provider_rates
      ExchangeRate::BalanceRefresh.unstub(:enqueue)
      assert_equal 1, upsert_calls
      assert_equal 0, ExchangeRate.count

      pair = ExchangeRatePair.find_by!(from_currency: "USD", to_currency: "EUR")
      assert_equal "twelve_data", pair.provider_name
      assert_nil pair.first_provider_rate_on
      assert_nil pair.provider_history_checked_from

      ExchangeRate::Importer.new(
        exchange_rate_provider: @provider,
        provider_name: "yahoo_finance",
        from: "USD",
        to: "EUR",
        start_date: start_date,
        end_date: end_date
      ).import_provider_rates

      pair.reload
      assert_equal "yahoo_finance", pair.provider_name
      assert_equal fetch_start, pair.first_provider_rate_on
      assert_equal fetch_start, pair.provider_history_checked_from
      assert_equal (end_date - start_date).to_i + 1, ExchangeRate.where(from_currency: "USD", to_currency: "EUR").count
      assert_equal (end_date - start_date).to_i + 1, ExchangeRate.where(from_currency: "EUR", to_currency: "USD").count
    ensure
      ENV["EXCHANGE_RATE_PROVIDER"] = original_env_provider
    end
  end

  test "clamps provider fetch to max_history_days when provider exposes limit" do
    ExchangeRate.delete_all
    ExchangeRatePair.delete_all

    @provider.stubs(:max_history_days).returns(10)

    provider_response = provider_success_response([
      OpenStruct.new(from: "USD", to: "EUR", date: Date.current, rate: 1.5)
    ])

    expected_start = Date.current - 10.days
    @provider.expects(:fetch_exchange_rates)
             .with(from: "USD", to: "EUR",
                   start_date: expected_start,
                   end_date: Date.current)
             .returns(provider_response)

    ExchangeRate::Importer.new(
      exchange_rate_provider: @provider,
      from: "USD",
      to: "EUR",
      start_date: 60.days.ago.to_date,
      end_date: Date.current
    ).import_provider_rates

    pair = ExchangeRatePair.find_by!(from_currency: "USD", to_currency: "EUR")
    assert_equal Date.current, pair.provider_history_checked_from
  end

  private
    def get_provider_fetch_start_date(start_date)
      start_date - ExchangeRate::Importer::PROVISIONAL_LOOKBACK_DAYS.days
    end
end
