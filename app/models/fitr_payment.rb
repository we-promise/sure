# A Zakat al-Fitr payment: a food quantity or a cash amount, never both. It
# must match its season's method, and cash must be in the season's currency.
class FitrPayment < ApplicationRecord
  include Fitr::Validations

  belongs_to :season, class_name: "FitrSeason", foreign_key: :fitr_season_id, inverse_of: :payments

  normalizes :currency, with: ->(code) { code.strip.upcase.presence }
  normalizes :unit, with: ->(unit) { unit.strip.presence }

  validates :paid_on, presence: true
  validates_fitr_positive :quantity, :amount
  validates :unit, inclusion: { in: Fitr::Units::ALL }, if: :food?
  validates :unit, absence: true, unless: :food?
  validates_fitr_currency :currency, if: :cash?
  validates :currency, absence: true, unless: :cash?
  validate :food_or_cash
  validate :matches_season, if: -> { season && food? ^ cash? }

  def food? = !quantity.nil?
  def cash? = !amount.nil?

  private
    def food_or_cash
      errors.add(:base, :food_or_cash) unless food? ^ cash?
    end

    def matches_season
      same_method = food? ? season.food? : season.cash?
      if !same_method
        errors.add(:base, :method_mismatch)
      elsif cash? && currency != season.currency
        errors.add(:currency, :season_currency)
      end
    end
end
