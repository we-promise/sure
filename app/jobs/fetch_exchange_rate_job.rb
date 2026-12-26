# Fetches and stores a rate a page did without (DefersExchangeRates).
class FetchExchangeRateJob < ApplicationJob
  queue_as :low_priority

  # Queued at most once in five minutes for a rate, as every view of a page asks
  # for it until it is there. The page renders without it if it cannot be queued.
  def self.enqueue(from:, to:, date:)
    key = [ "fetch_exchange_rate", from, to, date ]
    perform_later(from: from, to: to, date: date) if Rails.cache.write(key, true, expires_in: 5.minutes, unless_exist: true)
  rescue StandardError => e
    Rails.logger.error("Could not queue the #{from}/#{to} exchange rate for #{date}: #{e.message}")
    Rails.cache.delete(key)
  end

  def perform(from:, to:, date:)
    ExchangeRate.find_or_fetch_rate(from: from, to: to, date: date)
  end
end
