# Pages that never wait on the exchange rate provider, which can make its caller
# wait for a rate limit. While one renders, a rate with no recent one stored is
# fetched by a job instead, for the next view. Only for actions that save no
# converted figure.
module DefersExchangeRates
  extend ActiveSupport::Concern

  class_methods do
    def defer_exchange_rates(**options)
      around_action(**options) { |_controller, action| Current.set(defer_exchange_rates: true, &action) }
    end
  end
end
