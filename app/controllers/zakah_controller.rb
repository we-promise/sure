class ZakahController < ApplicationController
  include ZakahFeatureGuardable

  def show
    today = Date.current
    @rules = zakah_setting.rules
    @hawl = Zakah::Hawl.new(Current.user).status(today)
    @valued_on = valuation_date(@hawl, today)
    net_wealth = Zakah::NetWealth.new(Current.user, rules: @rules)
    @preparing_prices = Zakah::PriceHistory.new(net_wealth, today: today, valued_on: @valued_on,
                                               hawl_start_on: @hawl.confirmed_start_on)
                                           .import_if_missing
    @breakdown = net_wealth.on(@valued_on)
    @hawl_history = hawl_history(net_wealth, @hawl)
    @nisab = Zakah::Nisab.new(Current.user).on(@valued_on)
    @net = Zakah::Calculator.net(@breakdown, rules: @rules)
    @comparison = Zakah::Calculator.compare(net: @net.net, nisab: @nisab)
    @result = Zakah::Calculator.result(hawl: @hawl, comparison: @comparison, net: @net.net, rules: @rules)
  end

  private
    def hawl_history(net_wealth, hawl)
      start_on = hawl.confirmed_start_on || hawl.found_start_on
      return if start_on.nil?

      breakdown = start_on == @valued_on ? @breakdown : net_wealth.on(start_on)
      Zakah::Hawl.history_check(breakdown, on: start_on)
    end

    # Zakah is owed on what is held the day the hawl completes, so a completed
    # hawl is valued on its anniversary; otherwise the page shows today.
    def valuation_date(hawl, today)
      anniversary = hawl.anniversary_on
      return anniversary if hawl.complete && anniversary.present? && anniversary <= today

      today
    end
end
