# The velocity and momentum figures beside the dashboard's net worth. Each is
# left out when BalanceSheet::NetWorthVelocity withholds it for want of history,
# and there is no momentum without a velocity.
class UI::NetWorthPace < ApplicationComponent
  attr_reader :pace

  def initialize(balance_sheet:, period:)
    @pace = BalanceSheet::NetWorthVelocity.new(balance_sheet, period: period)
  end

  def render?
    pace.velocity.present?
  end

  def velocity_label
    per_month(pace.velocity)
  end

  def momentum?
    pace.momentum.present?
  end

  def momentum_label
    per_month(pace.momentum)
  end

  private
    def per_month(money)
      I18n.t("UI.net_worth_pace.per_month", amount: signed(money))
    end

    # Sign follows what is printed: an amount that rounds to zero carries none,
    # rather than a minus in front of $0.00. U+2212 is the app's minus.
    def signed(money)
      shown = money.for_display
      return shown.format if shown.zero?

      shown.negative? ? "−#{shown.abs.format}" : "+#{shown.format}"
    end
end
