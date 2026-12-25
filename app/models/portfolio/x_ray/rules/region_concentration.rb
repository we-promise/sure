# Fails when any one region holds more than `max_share` of the portfolio.
#
# A fund's stored region comes from what it holds, so it counts. A region equal
# to the listing country's on a security with no sub-class was derived from the
# listing, before anything said whether it is a fund, so it does not.
class Portfolio::XRay::Rules::RegionConcentration < Portfolio::XRay::GeographyRule
  DEFAULTS = { "max_share" => 70 }.freeze

  private
    def check(segments, total)
      amounts = amounts_by(segments) { |security| region_of(security) }
      region, amount = amounts.except(nil).max_by { |_, value| value }
      return no_data if region.nil?

      verdict = verdict_for(amount, amounts[nil], total, thresholds["max_share"])
      return no_data if verdict == :no_data

      result(verdict, figure: share(amount, total), threshold: thresholds["max_share"], detail: region)
    end

    def region_of(security)
      return if security.asset_sub_class.blank? && security.region == listing_region(security)

      security.region.presence
    end

    def listing_region(security)
      Security::REGIONS.dig(security.country_code.to_s.upcase, "region")
    end
end
