# Fails when emerging markets hold more than `max_share` of the portfolio.
#
# A security's development status is that of the country it is listed in, so it
# is read only where the listing says where the holding is (PLACED_BY_LISTING).
class Portfolio::XRay::Rules::EmergingMarkets < Portfolio::XRay::GeographyRule
  DEFAULTS = { "max_share" => 30 }.freeze

  private
    def check(segments, total)
      amounts = amounts_by(segments) { |security| security.development_status if placed_by_listing?(security) }
      return no_data if amounts.keys.none?

      verdict = verdict_for(amounts["emerging"], amounts[nil], total, thresholds["max_share"])
      return no_data if verdict == :no_data

      result(verdict, figure: share(amounts["emerging"], total), threshold: thresholds["max_share"], breached: (:max if verdict == :fail), detail: "emerging", partial: amounts[nil].positive?)
    end
end
