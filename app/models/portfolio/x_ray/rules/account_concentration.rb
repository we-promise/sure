# Fails when any one account holds more than `max_share` of the portfolio.
class Portfolio::XRay::Rules::AccountConcentration < Portfolio::XRay::AllocationRule
  GROUPING = "account".freeze
  DEFAULTS = { "max_share" => 50 }.freeze

  private
    def check(segments, total)
      largest = segments.max_by { |segment| segment.amount.amount }
      verdict = above?(largest.amount.amount, total, thresholds["max_share"]) ? :fail : :pass
      result(verdict, figure: share(largest.amount.amount, total), threshold: thresholds["max_share"], detail: largest.name)
    end
end
