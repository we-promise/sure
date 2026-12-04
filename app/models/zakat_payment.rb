# Zakat the family has paid, for the "paid / remaining" view of each year
# (R12). Paid Zakat is never subtracted from wealth: the money has already
# left the account, and the balances show that.
class ZakatPayment < ApplicationRecord
  include Monetizable

  belongs_to :family

  monetize :amount

  normalizes :currency, with: ->(currency) { currency.to_s.strip.upcase }

  validates :paid_on, :currency, presence: true
  validates :amount, numericality: { greater_than: 0 }

  scope :for_hawl, ->(due_date) { where(hawl_due_date: due_date) }

  # The sum of the payments in scope, each converted at the rate of the day it
  # was paid.
  def self.total_in(currency)
    all.sum(Money.new(0, currency)) { |payment| payment.amount_money.exchange_to(currency, date: payment.paid_on) }
  end
end
