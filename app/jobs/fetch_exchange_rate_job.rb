# Fetches and stores a rate a page did without (DefersExchangeRates).
class FetchExchangeRateJob < ApplicationJob
  queue_as :low_priority

  # Queued at most once in five minutes for a rate, as every view of a page asks
  # for it until it is there. The page renders without it if it cannot be queued.
  def self.enqueue(from:, to:, date:)
    key = [ "fetch_exchange_rate", from, to, date ]
    # false when the key is there; nil when the cache cannot be reached, and then
    # queueing is worth a try.
    return if Rails.cache.write(key, true, expires_in: 5.minutes, unless_exist: true) == false

    # As in ExchangeRate::BalanceRefresh.enqueue: some queue failures make
    # perform_later return false instead of raising, so the job says.
    attempted_job = nil
    perform_later(from: from, to: to, date: date) { |job| attempted_job = job }
    if attempted_job && !attempted_job.successfully_enqueued?
      raise attempted_job.enqueue_error || ActiveJob::EnqueueError.new("FetchExchangeRateJob was not enqueued")
    end
  rescue StandardError => e
    Rails.logger.error("Could not queue the #{from}/#{to} exchange rate for #{date}: #{e.message}")
    Rails.cache.delete(key)
    DebugLogEntry.capture(
      category: "exchange_rates",
      level: "error",
      message: "Could not queue an exchange rate a page did without: #{e.class} - #{e.message}",
      source: name,
      family: Current.family,
      metadata: { from: from, to: to, date: date }
    )
  end

  def perform(from:, to:, date:)
    ExchangeRate.find_or_fetch_rate(from: from, to: to, date: date)
  end
end
