class ZakahController < ApplicationController
  include ZakahFeatureGuardable

  def show
    today = Date.current
    @rules = zakah_setting.rules
    @hawl = Zakah::Hawl.new(Current.user).status(today)
    @valued_on = valuation_date(@hawl, today)
    @preparing_prices = Zakah::PriceHistory.new(Current.user, today: today, hawl_start_on: @hawl.confirmed_start_on)
                                           .import_if_missing
    @breakdown = Zakah::NetWealth.new(Current.user).on(@valued_on)
    metal_prices = Zakah::MetalPrice.new(Current.family, today: today)
    @nisab = Zakah::Nisab.new(Current.user, prices: metal_prices).on(@valued_on)
    @metal_quotes = metal_prices.all_on(@valued_on)
    @net = Zakah::Calculator.net(@breakdown, rules: @rules)
    @comparison = Zakah::Calculator.compare(net: @net.net, nisab: @nisab)
    @result = Zakah::Calculator.result(hawl: @hawl, comparison: @comparison, net: @net.net, rules: @rules)
  end

  private
    # Zakah is owed on what is held the day the hawl completes, so a completed
    # hawl is valued on its anniversary; otherwise the page shows today.
    def valuation_date(hawl, today)
      anniversary = hawl.anniversary_on
      return anniversary if hawl.complete && anniversary.present? && anniversary <= today

      today
    end
end
