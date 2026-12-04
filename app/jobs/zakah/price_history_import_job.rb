# Imports the metal and FX history the Zakah page needs (Zakah::PriceHistory).
class Zakah::PriceHistoryImportJob < ApplicationJob
  queue_as :low_priority

  def perform(family, imports, token)
    imports.each do |request|
      pending_key = request.fetch(:pending_key)
      pair = "#{request.fetch(:from)}/#{request.fetch(:to)}"
      start_date, end_date = request.values_at(:start_date, :end_date)
      ExchangeRate.import_provider_rates(**request.except(:pending_key))
    rescue StandardError => error
      DebugLogEntry.capture(
        category: "zakah", level: "error", source: "zakah_price_history",
        message: "Zakah price history #{pair} #{start_date}..#{end_date}: #{error.class}: #{error.message}",
        family: family, provider_key: ExchangeRate.provider_name,
        metadata: { pair: pair, from_date: start_date, to_date: end_date }
      )
    ensure
      Rails.cache.delete(pending_key) if Rails.cache.read(pending_key) == token
    end
  end
end
