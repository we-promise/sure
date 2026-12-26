require "test_helper"

class FetchExchangeRateJobTest < ActiveJob::TestCase
  RATE = { from: "EUR", to: "JPY", date: Date.new(2026, 5, 4) }.freeze

  test "stores the rate a page did without" do
    provider = mock
    provider.expects(:fetch_exchange_rate).with(**RATE).returns(Provider::Response.new(
      success?: true, error: nil, data: Provider::ExchangeRateConcept::Rate.new(date: RATE[:date], from: "EUR", to: "JPY", rate: 170)
    ))
    ExchangeRate.stubs(:provider).returns(provider)

    FetchExchangeRateJob.perform_now(**RATE)

    assert_equal 170, ExchangeRate.find_by!(from_currency: "EUR", to_currency: "JPY", date: RATE[:date]).rate
  end

  test "a page renders when the job cannot be queued, and the next view tries again" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    FetchExchangeRateJob.stubs(:perform_later).raises(RedisClient::CannotConnectError).then.returns(true)

    assert_nothing_raised { FetchExchangeRateJob.enqueue(**RATE) }
    FetchExchangeRateJob.expects(:perform_later).once
    FetchExchangeRateJob.enqueue(**RATE)
  end

  test "is queued once in five minutes for a rate, however often pages ask" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)

    assert_enqueued_jobs(1, only: FetchExchangeRateJob) { 3.times { FetchExchangeRateJob.enqueue(**RATE) } }
    assert_enqueued_jobs(1, only: FetchExchangeRateJob) { FetchExchangeRateJob.enqueue(**RATE, from: "CHF") }

    travel 6.minutes
    assert_enqueued_jobs(1, only: FetchExchangeRateJob) { FetchExchangeRateJob.enqueue(**RATE) }
  end
end
