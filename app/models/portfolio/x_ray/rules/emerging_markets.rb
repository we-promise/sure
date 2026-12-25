# Fails when emerging markets hold more than `max_share` of the portfolio.
#
# A security's development status is that of the country it is listed in. A
# fund's listing says nothing about what it holds, the rule by which Security
# derives no region from it, so a fund's status is not known here.
class Portfolio::XRay::Rules::EmergingMarkets < Portfolio::XRay::GeographyRule
  GROUPING = "security".freeze
  DEFAULTS = { "max_share" => 30 }.freeze
  FUND_SUB_CLASSES = %w[etf mutual_fund].freeze

  private
    def check(_segments, total)
      amounts = amounts_by { |security| security.development_status unless security.asset_sub_class.in?(FUND_SUB_CLASSES) }
      return no_data if amounts.keys.none?

      verdict = verdict_for(amounts["emerging"], amounts[nil], total, thresholds["max_share"])
      return no_data if verdict == :no_data

      result(verdict, figure: share(amounts["emerging"], total), threshold: thresholds["max_share"], detail: "emerging")
    end
end
