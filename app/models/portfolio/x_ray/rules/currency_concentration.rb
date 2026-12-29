# Fails when the family currency holds less than `min_family_share`, or any
# other single currency more than `max_other_share`.
class Portfolio::XRay::Rules::CurrencyConcentration < Portfolio::XRay::AllocationRule
  GROUPING = "currency".freeze
  DEFAULTS = { "min_family_share" => 50, "max_other_share" => 50 }.freeze

  private
    def check(segments, total)
      family_currency = statement.family.currency
      other = segments.reject { |segment| segment.id == family_currency }.max_by { |segment| segment.amount.amount }

      if other && above?(other.amount.amount, total, thresholds["max_other_share"])
        return result(:fail, figure: share(other.amount.amount, total), threshold: thresholds["max_other_share"], breached: :max, detail: other.id)
      end

      family_amount = amount_of(segments, family_currency)
      breached = :min if below?(family_amount, total, thresholds["min_family_share"])
      result(breached ? :fail : :pass, figure: share(family_amount, total), threshold: thresholds["min_family_share"], breached: breached, detail: family_currency)
    end
end
