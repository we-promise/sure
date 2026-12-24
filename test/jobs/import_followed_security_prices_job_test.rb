require "test_helper"
require "ostruct"

class ImportFollowedSecurityPricesJobTest < ActiveJob::TestCase
  include ProviderTestHelper

  setup do
    # A Wednesday, so the last day of the window can hold a real quote.
    travel_to Time.zone.local(2026, 12, 16, 22)

    @family = families(:empty)
    @security = Security.create!(ticker: "FLWD", name: "Followed", logo_url: "logo", exchange_operating_mic: "XNAS")
    @provider = capable_provider("provider")
    Security.any_instance.stubs(:price_data_provider).returns(@provider)
    @requests = []
  end

  test "adding a benchmark enqueues one import" do
    assert_enqueued_with(job: ImportFollowedSecurityPricesJob, args: [ @security.id ]) do
      @benchmark = @family.benchmarks.create!(security: @security)
    end

    assert_no_enqueued_jobs(only: ImportFollowedSecurityPricesJob) { @benchmark.make_primary! }
  end

  test "adding a watchlist item enqueues one import" do
    assert_enqueued_with(job: ImportFollowedSecurityPricesJob, args: [ @security.id ]) do
      @family.watchlist_items.create!(security: @security)
    end
  end

  test "a follow that rolls back enqueues nothing" do
    assert_no_enqueued_jobs(only: ImportFollowedSecurityPricesJob) do
      FamilyBenchmark.transaction do
        @family.benchmarks.create!(security: @security)
        raise ActiveRecord::Rollback
      end
    end
  end

  test "the job and the nightly import request the same range" do
    @family.benchmarks.create!(security: @security)
    answer_with { [] }

    ImportFollowedSecurityPricesJob.perform_now(@security.id)
    Security.where.not(id: @security.id).update_all(offline: true)
    Security.stubs(:providers).returns([ @provider ])
    MarketDataImporter.new(mode: :full).import_security_prices

    assert_equal 2, @requests.size
    assert_equal 1, @requests.uniq.size
  end

  test "running the job twice asks the provider once when the last day has a quote" do
    @family.benchmarks.create!(security: @security)
    answer_with { |dates| dates.to_a }

    2.times { ImportFollowedSecurityPricesJob.perform_now(@security.id) }

    assert_equal 1, @requests.size
    assert_equal Date.new(2016, 12, 14), @security.prices.minimum(:date)
    assert_equal Date.new(2026, 12, 16), @security.prices.maximum(:date)
  end

  # Jobs run on the UTC date; a page counts its periods from the family's.
  test "the window holds the base day of ten years for a family still on the day before" do
    travel_to Time.utc(2026, 12, 16, 2)
    @family.benchmarks.create!(security: @security)
    answer_with { |dates| dates.to_a }

    ImportFollowedSecurityPricesJob.perform_now(@security.id)

    period = Time.use_zone("America/Los_Angeles") { Period.from_key("last_10_years") }
    assert_equal Date.new(2016, 12, 15), period.start_date
    assert @security.prices.exists?(date: period.start_date - 1)
  end

  # Yahoo's limit is ten years, so the first import cannot reach the base day
  # of ten years. The rows it stores are kept while the period moves on.
  test "a history limit of ten years delays the base day of ten years until the period passes the first quote" do
    @provider.stubs(:max_history_days).returns(3652)
    travel_to Time.utc(2026, 12, 24, 22) # ten years after a Saturday
    @family.benchmarks.create!(security: @security)
    answer_with { |dates| dates.select(&:on_weekday?) }
    base_day_stored = -> { @security.prices.exists?(date: ..Period.from_key("last_10_years").start_date - 1) }

    ImportFollowedSecurityPricesJob.perform_now(@security.id)
    assert_equal Date.new(2016, 12, 26), @security.prices.minimum(:date)
    assert_not base_day_stored.call

    travel_to Time.utc(2026, 12, 26, 22)
    ImportFollowedSecurityPricesJob.perform_now(@security.id)
    assert_not base_day_stored.call

    travel_to Time.utc(2026, 12, 27, 22)
    ImportFollowedSecurityPricesJob.perform_now(@security.id)
    assert base_day_stored.call
  end

  test "a last day carried forward is asked for again" do
    @family.benchmarks.create!(security: @security)
    answer_with { |dates| dates.to_a - [ Date.new(2026, 12, 16) ] }

    2.times { ImportFollowedSecurityPricesJob.perform_now(@security.id) }

    assert_equal 2, @requests.size
  end

  test "a security the provider has no prices for stays without any" do
    @family.watchlist_items.create!(security: @security)
    answer_with { [] }

    ImportFollowedSecurityPricesJob.perform_now(@security.id)

    assert_equal 1, @requests.size
    assert_empty @security.prices
  end

  test "asks for nothing once the security is unfollowed, offline or deleted" do
    answer_with { |dates| dates.to_a }

    benchmark = @family.benchmarks.create!(security: @security)
    benchmark.destroy!
    ImportFollowedSecurityPricesJob.perform_now(@security.id)

    @family.benchmarks.create!(security: @security)
    @security.update!(offline: true)
    ImportFollowedSecurityPricesJob.perform_now(@security.id)

    Security::Merger.new(from: @security, into: securities(:msft)).merge!
    ImportFollowedSecurityPricesJob.perform_now(@security.id)

    assert_empty @requests
  end

  private
    # Records each request and quotes the dates the block picks from its range.
    def answer_with(&dates)
      requests = @requests
      @provider.define_singleton_method(:fetch_security_prices) do |symbol:, start_date:, end_date:, **|
        requests << [ symbol, start_date, end_date ]
        quotes = dates.call(start_date..end_date).map { |date| OpenStruct.new(date: date, price: 7, currency: "USD") }
        Provider::Response.new(success?: true, data: quotes, error: nil)
      end
    end
end
