# The madhabs a user can follow. A ruling's value is one of a closed set of
# options the code reading it implements; a new madhab is a class choosing
# among them plus an entry here:
#   debts[:method]           :surplus_first, :full, :none     (Zakah::Calculator.net)
#   nisab[:basis]            :lower, :gold, :silver
#   hawl[:calendar]          a Zakah::Calendar key, such as :umm_al_qura
#   hawl[:break_below_nisab] :any_day, :ends_only
#   hawl[:missing_day]       :last_day_of_month             (Zakah::Calendars::Base#anniversary)
#   hawl[:anniversary_check] :on_anniversary                (Zakah::Hawl#status)
#   assets[key]              :full_balance, :pure_gold_weight, :market_value,
#                            :cash_only, :exempt, :review
module Zakah::Madhab
  REGISTRY = { "islamweb" => "Zakah::Madhabs::Islamweb" }.freeze

  def self.keys = REGISTRY.keys
  def self.for(key) = REGISTRY.fetch(key).constantize.new
end
