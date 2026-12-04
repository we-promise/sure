# Zakat paid outside the accounts Sure tracks (cash handed over, a payment
# from an unlinked account). Payments made from tracked accounts are found from
# transactions instead; see Zakat::PaymentLedger.
class ZakatPayment < ApplicationRecord
  include Monetizable

  # The eight recipients named in Qur'an 9:60.
  RECIPIENT_CATEGORIES = %w[poor needy collectors reconciliation captives debtors cause_of_allah wayfarer].freeze

  belongs_to :user

  enum :recipient_category, RECIPIENT_CATEGORIES.index_by(&:itself), validate: { allow_nil: true }

  validates :paid_on, :currency, presence: true
  validates :amount, numericality: { greater_than: 0 }

  monetize :amount
end
