# A user-provided Zakat al-Fitr rate for one region and Hijri year: a food
# quantity, a cash amount, or both. Not verified by Islamweb and not an
# official ruling; seasons copy it after the user confirms that.
class FitrRate < ApplicationRecord
  include Fitr::Validations

  belongs_to :user
  has_many :seasons, class_name: "FitrSeason", inverse_of: :rate, dependent: :nullify

  normalizes :region, :currency, with: ->(code) { code.strip.upcase.presence }
  normalizes :unit, :food_type, :source_url, with: ->(value) { value.strip.presence }

  validates :hijri_year, numericality: { only_integer: true, greater_than: 0 }
  validates_fitr_region :region
  validates_fitr_positive :quantity_per_person, :cash_per_person
  validates :unit, inclusion: { in: Fitr::Units::ALL }, if: :food?
  validates :unit, absence: true, unless: :food?
  validates_fitr_currency :currency, if: :cash?
  validates :currency, absence: true, unless: :cash?
  validate :food_or_cash_given
  validate :source_url_is_web_address, unless: -> { source_url.nil? }

  # Only that region's rates for that year; never another country's.
  scope :for_season, ->(region:, hijri_year:) { where(region: region, hijri_year: hijri_year) }

  def food? = !quantity_per_person.nil?
  def cash? = !cash_per_person.nil?

  private
    def food_or_cash_given
      errors.add(:base, :food_or_cash_required) unless food? || cash?
    end

    def source_url_is_web_address
      uri = URI.parse(source_url)
      errors.add(:source_url, :invalid) unless uri.is_a?(URI::HTTP) && uri.host.present?
    rescue URI::InvalidURIError
      errors.add(:source_url, :invalid)
    end
end
