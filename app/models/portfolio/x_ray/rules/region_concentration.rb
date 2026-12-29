# Fails when any one region holds more than `max_share` of the portfolio.
#
# Nothing records where a security's region came from. Security derives it from
# the listing country for all but an ETF or a mutual fund, so one that differs
# from the listing's, or is on such a fund, was set by a person or a provider
# and counts. One equal to the listing's counts only where the listing says
# where the holding is.
class Portfolio::XRay::Rules::RegionConcentration < Portfolio::XRay::GeographyRule
  NO_DERIVED_REGION = %w[etf mutual_fund].freeze
  DEFAULTS = { "max_share" => 70 }.freeze

  private
    def check(segments, total)
      amounts = amounts_by(segments) { |security| region_of(security) }
      region, amount = amounts.except(nil).max_by { |_, value| value }
      return no_data if region.nil?

      verdict = verdict_for(amount, amounts[nil], total, thresholds["max_share"])
      return no_data if verdict == :no_data

      result(verdict, figure: share(amount, total), threshold: thresholds["max_share"], breached: (:max if verdict == :fail), detail: region, partial: amounts[nil].positive?)
    end

    def region_of(security)
      return if maybe_derived?(security) && !placed_by_listing?(security)

      security.region.presence
    end

    def maybe_derived?(security)
      !security.asset_sub_class.in?(NO_DERIVED_REGION) &&
        security.region == Security::REGIONS.dig(security.country_code.to_s.upcase, "region")
    end
end
