# A limit on the share held in one kind of place, a region or the emerging
# markets.
#
# Not every holding says where it is. One that does not counts in no place, so
# it never causes a :fail, but it could belong to the place the limit is on. So
# the verdict is :pass only when the limit would hold with all of them counted
# there, and :no_data otherwise. Cash has no place and is not one of them.
#
# A share is placed by where it is listed, as Security derives its region, so
# an ADR or a cross-listed share counts at its listing and not at the company's
# home: Alibaba in New York is North America, and developed.
class Portfolio::XRay::GeographyRule < Portfolio::XRay::AllocationRule
  GROUPING = "security".freeze

  # The sub-classes whose listing country says where the holding is. A fund's
  # says nothing about what it holds, and a fund can carry the sub-class of its
  # holdings (bond, commodity, real_estate, precious_metal) or none at all.
  PLACED_BY_LISTING = %w[stock].freeze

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

    def placed_by_listing?(security)
      security.asset_sub_class.in?(PLACED_BY_LISTING)
    end
end
