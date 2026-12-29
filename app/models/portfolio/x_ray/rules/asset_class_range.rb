# Fails when equity sits outside `equity_min`..`equity_max`, or fixed income
# outside `fixed_income_min`..`fixed_income_max`.
#
# :no_data while any non-cash holding is unclassified: its value sits in the
# UNCLASSIFIED segment, so the equity share would read low for want of data.
class Portfolio::XRay::Rules::AssetClassRange < Portfolio::XRay::AllocationRule
  GROUPING = "asset_class".freeze
  DEFAULTS = { "equity_min" => 40, "equity_max" => 80, "fixed_income_min" => 0, "fixed_income_max" => 50 }.freeze

  private
    def check(segments, total)
      return no_data if amount_of(segments, InvestmentStatement::UNCLASSIFIED).positive?

      ranges = %w[equity fixed_income].map do |asset_class|
        [ asset_class, amount_of(segments, asset_class), thresholds["#{asset_class}_min"], thresholds["#{asset_class}_max"] ]
      end
      outside = ranges.find { |_, amount, min, max| below?(amount, total, min) || above?(amount, total, max) }
      asset_class, amount, min, max = outside || ranges.first
      breached = below?(amount, total, min) ? :min : :max if outside

      result(outside ? :fail : :pass, figure: share(amount, total), threshold: [ min, max ], breached: breached, detail: asset_class)
    end
end
