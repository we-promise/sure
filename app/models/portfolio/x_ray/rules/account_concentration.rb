# Fails when any one account holds more than `max_share` of the portfolio.
class Portfolio::XRay::Rules::AccountConcentration < Portfolio::XRay::AllocationRule
  GROUPING = "account".freeze
  DEFAULTS = { "max_share" => 50 }.freeze

  private
    def check(segments, total)
      largest = segments.max_by { |segment| segment.amount.amount }
      breached = :max if above?(largest.amount.amount, total, thresholds["max_share"])
      result(breached ? :fail : :pass, figure: share(largest.amount.amount, total), threshold: thresholds["max_share"], breached: breached, detail: largest.name)
    end
end
