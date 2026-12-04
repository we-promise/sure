# The price per gram of gold or silver on one date, entered by the user or
# (later) fetched from a provider. Each day's nisab is read from these (R1a).
class ZakatMetalPrice < ApplicationRecord
  include Monetizable

  SOURCES = %w[manual provider].freeze

  belongs_to :family

  monetize :price_per_gram

  normalizes :currency, with: ->(currency) { currency.to_s.strip.upcase }

  validates :date, :currency, presence: true
  validates :metal, inclusion: { in: Zakat::Rules::METALS.map(&:to_s) }
  validates :source, inclusion: { in: SOURCES }
  validates :price_per_gram, numericality: { greater_than: 0 }
  validates :date, uniqueness: { scope: [ :family_id, :metal, :currency ] }

  scope :for_metal, ->(metal) { where(metal: metal.to_s) }
end
