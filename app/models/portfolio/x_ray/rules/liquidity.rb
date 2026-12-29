# Fails when cash -- account cash and cash securities, the `liquidity` asset
# class -- is below `min_share`. :no_data while any non-cash holding is
# unclassified, since an unclassified money-market fund could be the cash.
class Portfolio::XRay::Rules::Liquidity < Portfolio::XRay::AllocationRule
  GROUPING = "asset_class".freeze
  DEFAULTS = { "min_share" => 5 }.freeze

  private
    def check(segments, total)
      return no_data if amount_of(segments, InvestmentStatement::UNCLASSIFIED).positive?

      cash = amount_of(segments, InvestmentStatement::CASH_ASSET_CLASS)
      breached = :min if below?(cash, total, thresholds["min_share"])
      result(breached ? :fail : :pass, figure: share(cash, total), threshold: thresholds["min_share"], breached: breached, detail: InvestmentStatement::CASH_ASSET_CLASS)
    end
end
