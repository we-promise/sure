# Imports the metal and FX history the Zakah page needs (Zakah::PriceHistory).
class Zakah::PriceHistoryImportJob < ApplicationJob
  queue_as :low_priority

  # pending_key is the page's "importing" marker; it is cleared when the job
  # ends, so the next visit shows what was imported.
  def perform(family, codes, start_date, end_date, pending_key = nil)
    currency = family.primary_currency_code

    codes.each do |code|
      ExchangeRate.import_provider_rates(from: code, to: currency, start_date: start_date, end_date: end_date)
    rescue StandardError => e
      DebugLogEntry.capture(
        category: "zakah", level: "error", source: "zakah_price_history",
        message: "Zakah price history #{code}/#{currency} #{start_date}..#{end_date}: #{e.class}: #{e.message}",
        family: family, provider_key: ExchangeRate.provider_name,
        metadata: { pair: "#{code}/#{currency}", from_date: start_date, to_date: end_date }
      )
    end
  ensure
    Rails.cache.delete(pending_key) if pending_key
  end
end
