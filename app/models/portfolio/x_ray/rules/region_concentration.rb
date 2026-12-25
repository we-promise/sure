# Fails when any one region holds more than `max_share` of the portfolio.
class Portfolio::XRay::Rules::RegionConcentration < Portfolio::XRay::GeographyRule
  GROUPING = "region".freeze
  DEFAULTS = { "max_share" => 70 }.freeze

  private
    def check(segments, total)
      largest = segments.reject { |segment| segment.id == InvestmentStatement::UNCLASSIFIED }.max_by { |segment| segment.amount.amount }
      return no_data if largest.nil?

      amount = largest.amount.amount
      unplaced = amounts_by { |security| security.region.presence }[nil]
      verdict = verdict_for(amount, unplaced, total, thresholds["max_share"])
      return no_data if verdict == :no_data

      result(verdict, figure: share(amount, total), threshold: thresholds["max_share"], detail: largest.id)
    end
end
