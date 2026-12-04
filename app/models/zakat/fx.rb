# Currency conversion for zakat figures using stored rates only. Never calls a
# provider, so it is safe while rendering; returns nil when no rate is stored.
module Zakat::Fx
  module_function

  def convert(amount, from, to, date)
    return nil if amount.nil?

    amount = BigDecimal(amount.to_s)
    return amount if from.to_s == to.to_s

    rate = ExchangeRate.find_stored_rate(from: from, to: to, date: date)&.rate
    rate ? amount * BigDecimal(rate.to_s) : nil
  end
end
