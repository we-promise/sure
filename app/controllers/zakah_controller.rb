class ZakahController < ApplicationController
  include ZakahFeatureGuardable

  def show
    today = Date.current
    @rules = zakah_setting.rules
    @breakdown = Zakah::NetWealth.new(Current.user, rules: @rules).on(today)
    @nisab = Zakah::Nisab.new(Current.user).on(today)
    @hawl = Zakah::Hawl.new(Current.user).status(today)
    @net = Zakah::Calculator.net(@breakdown, rules: @rules)
    @comparison = Zakah::Calculator.compare(net: @net.net, nisab: @nisab)
  end
end
