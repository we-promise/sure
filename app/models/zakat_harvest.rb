# One harvest of a crop. Crop zakat is due at harvest with no year, so each
# row is assessed on its own (harvests of the same crop in one year are
# combined for nisab by Zakat::Crops).
class ZakatHarvest < ApplicationRecord
  CROPS = %w[olives wheat barley dates raisins rice corn lentils chickpeas sesame almonds vegetables fruit other].freeze
  IRRIGATIONS = %w[rain irrigated mixed].freeze

  belongs_to :user

  validates :crop, inclusion: { in: CROPS }
  validates :irrigation, inclusion: { in: IRRIGATIONS }
  validates :harvested_on, presence: true
  validates :quantity_kg, numericality: { greater_than: 0 }
  validates :output_kg, :costs_amount, :price_per_kg, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validates :ownership_percent, numericality: { greater_than: 0, less_than_or_equal_to: 100 }
  validates :currency, presence: true, if: -> { price_per_kg.present? || costs_amount.present? }
end
