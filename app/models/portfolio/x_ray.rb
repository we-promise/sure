# A static check over one InvestmentStatement: each enabled rule reads the
# statement's figures and returns a verdict against the user's threshold.
#
# Nothing is cached: settings and figures are read on every #results call, so
# a changed threshold shows on the next render.
class Portfolio::XRay
  RULES = [
    Portfolio::XRay::Rules::AccountConcentration,
    Portfolio::XRay::Rules::CurrencyConcentration,
    Portfolio::XRay::Rules::AssetClassRange,
    Portfolio::XRay::Rules::Liquidity
  ].freeze

  attr_reader :statement, :settings

  def initialize(statement, user:)
    @statement = statement
    @settings = Portfolio::XRay::Settings.new(user)
  end

  # One Rule::Result per enabled rule, in RULES order.
  def results
    RULES.filter_map do |rule|
      rule.new(statement, settings.thresholds_for(rule)).evaluate if settings.enabled?(rule)
    end
  end
end
