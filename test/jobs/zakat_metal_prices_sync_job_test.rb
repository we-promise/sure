require "test_helper"

class ZakatMetalPricesSyncJobTest < ActiveJob::TestCase
  KEYS = [ ZakatMetalPricesSyncJob::LIVE_FRESH_KEY, "zakat:metal_prices:live_requested", "zakat:metal_prices:backfill:EUR" ].freeze

  setup { clear }
  teardown { clear }

  test "a live refresh marks prices fresh for at least a minute and the next run skips the provider" do
    summary = Zakat::MetalPriceSync::Summary.new(currency: "USD", inserted: 2, sources: [ "gold_api" ], errors: [], max_age: 14)
    Zakat::MetalPriceSync.any_instance.expects(:refresh_live).returns(summary).at_least_once

    ZakatMetalPricesSyncJob.perform_now(live: true)

    ttl = Sidekiq.redis { |conn| conn.call("TTL", ZakatMetalPricesSyncJob::LIVE_FRESH_KEY) }
    assert_operator ttl, :>, 14                                   # max(60 s, provider max-age 14 s)
    assert_operator ttl, :<=, 60

    Zakat::MetalPriceSync.any_instance.expects(:refresh_live).never
    assert_equal :fresh, ZakatMetalPricesSyncJob.perform_now(live: true)
  end

  test "a failed live refresh does not mark prices fresh" do
    summary = Zakat::MetalPriceSync::Summary.new(currency: "USD", inserted: 0, sources: [], errors: [ { source: "gold_api" } ], max_age: nil)
    Zakat::MetalPriceSync.any_instance.stubs(:refresh_live).returns(summary)

    ZakatMetalPricesSyncJob.perform_now(live: true)

    assert_not ZakatMetalPricesSyncJob.live_fresh?
  end

  test "a run that cannot take the advisory lock does nothing" do
    ActiveRecord::Base.connection.stubs(:select_value).returns(false)
    Zakat::MetalPriceSync.any_instance.expects(:sync).never

    assert_equal :locked, ZakatMetalPricesSyncJob.perform_now("USD")
  end

  test "backfill requests for a currency are enqueued once per guard window" do
    assert_enqueued_jobs 1, only: ZakatMetalPricesSyncJob do
      assert ZakatMetalPricesSyncJob.request_backfill("eur")
      assert_not ZakatMetalPricesSyncJob.request_backfill("EUR")
    end
  end

  test "the queue is Sure's scheduled queue unless ZAKAT_PRICES_QUEUE is set" do
    assert_equal "scheduled", ZakatMetalPricesSyncJob.queue

    with_env("ZAKAT_PRICES_QUEUE" => "zakat_prices") do
      assert_equal "zakat_prices", ZakatMetalPricesSyncJob.queue
      assert_equal "zakat_prices", ZakatLiveMetalPricesJob.new.queue_name
    end
  end

  private
    def clear
      Sidekiq.redis { |conn| conn.call("DEL", *KEYS) }
    end

    def with_env(vars)
      old = vars.keys.to_h { |k| [ k, ENV[k] ] }
      vars.each { |k, v| ENV[k] = v }
      yield
    ensure
      old.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    end
end
