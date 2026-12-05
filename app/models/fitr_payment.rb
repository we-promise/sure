# A Zakat al-Fitr payment: a food quantity or a cash amount, never both. It
# belongs to a season with a rate applied, must match that season's method,
# and cash must be in the season's currency. Adding, editing or deleting a
# payment never changes the season's rate copy or people.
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
  validate :matches_season, if: :season

  def food? = !quantity.nil?
  def cash? = !amount.nil?

  private
    # Both is always wrong. Neither is reported against the season's own
    # field when there is a season with a method, which says more on a form.
    def food_or_cash
      return errors.add(:base, :food_or_cash) if food? && cash?

      errors.add(:base, :food_or_cash) if !food? && !cash? && season&.giving_method.nil?
    end

    def matches_season
      return errors.add(:base, :no_rate) unless season.rate_applied?

      if season.food?
        errors.add(:quantity, :blank) unless food? || cash?
        errors.add(:base, :method_mismatch) if cash?
      else
        errors.add(:amount, :blank) unless food? || cash?
        errors.add(:base, :method_mismatch) if food?
        errors.add(:currency, :season_currency) if cash? && !currency.nil? && currency != season.currency
      end
    end
end
