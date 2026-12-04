# Daily refresh of gold and silver prices for every currency a family uses
# (plus USD, the provider base), and on-demand backfill of the look-back window
# when a user opens zakat for the first time in a new currency.
class ZakatMetalPricesSyncJob < ApplicationJob
  queue_as :scheduled

  RECENT_DAYS = 10

  def perform(currency = nil, backfill: false)
    sync = Zakat::MetalPriceSync.new

    if currency
      start_date = Date.current - (backfill ? Zakat::Dataset::LOOKBACK_DAYS : RECENT_DAYS)
      return log(sync.backfill(currency: currency, start_date: start_date)) if backfill

      return log(sync.sync(currency: currency, start_date: start_date))
    end

    currencies.each do |code|
      log(sync.sync(currency: code, start_date: Date.current - RECENT_DAYS))
    end
  end

  private
    def currencies
      used = Family.joins(:users).where(users: { id: ZakatProfile.select(:user_id) }).distinct.pluck(:currency)
      ([ "USD" ] + used).compact.map(&:upcase).uniq
    end

    def log(summary)
      if summary.errors.any?
        Rails.logger.warn("ZakatMetalPricesSyncJob #{summary.currency}: #{summary.errors.to_json}")
      end
      summary
    end
end
