# A limit on the share held in one kind of place, a region or the emerging
# markets.
#
# Not every holding says where it is. One that does not counts in no place, so
# it never causes a :fail, but it could belong to the place the limit is on. So
# the verdict is :pass only when the limit would hold with all of them counted
# there, and :no_data otherwise. Cash has no place and is not one of them.
class Portfolio::XRay::GeographyRule < Portfolio::XRay::AllocationRule
  GROUPING = "security".freeze
  FUND_SUB_CLASSES = %w[etf mutual_fund].freeze

  private
    def verdict_for(amount, unplaced, total, percent)
      return :fail if above?(amount, total, percent)

      above?(amount + unplaced, total, percent) ? :no_data : :pass
    end

    # The value of the non-cash holdings, summed by the block's answer for
    # each security: nil is the key of those it cannot place.
    def amounts_by(segments)
      securities = statement.current_holdings.map(&:security).index_by(&:id)

      segments.each_with_object(Hash.new(0)) do |segment, amounts|
        security = securities[segment.id]
        next if security.nil? || security.cash?

        amounts[yield(security)] += segment.amount.amount
      end
    end

    # A fund's listing country says nothing about what it holds. A security
    # with no sub-class may be a fund: only the providers that classify name a
    # share as one, and the others leave it blank.
    def placed_by_listing?(security)
      security.asset_sub_class.present? && !security.asset_sub_class.in?(FUND_SUB_CLASSES)
    end
end
