# A rule over one InvestmentStatement#allocation_by grouping.
#
# Shares are compared as amounts against threshold x total, never through a
# segment's weight, which is rounded to 2 dp: 50.004% must fail a 50% limit.
#
# Any currency without a rate is :no_data. allocation_by leaves those amounts
# out, so every remaining share would be overstated.
class Portfolio::XRay::AllocationRule < Portfolio::XRay::Rule
  def evaluate
    return no_data if statement.unconvertible_currencies.any?

    segments = statement.allocation_by(self.class::GROUPING)
    return no_data if segments.empty?

    check(segments, segments.sum { |segment| segment.amount.amount })
  end

  private
    def check(segments, total)
      raise NotImplementedError
    end

    def amount_of(segments, id)
      segments.find { |segment| segment.id == id }&.amount&.amount || 0
    end

    def above?(amount, total, percent)
      amount * 100 > total * percent
    end

    def below?(amount, total, percent)
      amount * 100 < total * percent
    end

    def share(amount, total)
      (amount / total * 100).round(2)
    end
end
