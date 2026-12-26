# Prices a security as soon as a family follows it, rather than at the next
# nightly import. The follow may be gone by the time this runs: a security
# nobody follows any more, or one deleted by a merge, is left alone.
class ImportFollowedSecurityPricesJob < ApplicationJob
  def perform(security_id)
    today = MarketDataImporter.new.end_date
    window = Security::Price::FollowedWindows.new(today: today, security_id: security_id).to_h[security_id]
    return unless window

    Security.online.find_by(id: security_id)
      &.import_provider_prices(start_date: window.start_date, end_date: window.end_date)
  end
end
