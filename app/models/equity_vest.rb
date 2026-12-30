class EquityVest < ApplicationRecord
  include Monetizable

  belongs_to :equity_grant, inverse_of: :vests

  monetize :net_proceeds

  validates :vest_date, presence: true, uniqueness: { scope: :equity_grant_id }
  validates :units, numericality: { greater_than: 0, less_than: EquityGrant::AMOUNT_LIMIT }
  validates :units_withheld, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validates :net_proceeds, numericality: { greater_than: -EquityGrant::AMOUNT_LIMIT, less_than: EquityGrant::AMOUNT_LIMIT }, allow_nil: true
  validate :withheld_within_vested, :currency_is_known

  before_validation { self.currency ||= equity_grant&.account&.currency }

  def vested?(as_of: Date.current)
    vest_date <= as_of && !forfeited?
  end

  # A vest scheduled after the grant was forfeited never happens.
  def forfeited?
    equity_grant.forfeited_on.present? && vest_date > equity_grant.forfeited_on
  end

  # Value at the latest known price, for upcoming vests.
  def estimated_value
    unit_value = equity_grant.unit_value
    unit_value && unit_value * units
  end

  private
    def withheld_within_vested
      errors.add(:units_withheld, :exceeds_units) if units && units_withheld && units_withheld > units
    end

    # A backup file names it, and showing the proceeds in an unknown one raises.
    def currency_is_known
      errors.add(:currency, :inclusion) unless Money::Currency.all.key?(currency.to_s.downcase)
    end
end
