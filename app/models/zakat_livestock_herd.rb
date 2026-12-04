# A herd of one species. Livestock zakat is assessed on the head count by the
# prophetic schedule (Zakat::Livestock), not on value, unless the herd is held
# for trade, in which case it is valued like trade goods.
class ZakatLivestockHerd < ApplicationRecord
  SPECIES = %w[sheep_goat cattle camel].freeze
  PURPOSES = %w[grazing fed working trade].freeze

  belongs_to :user

  validates :species, inclusion: { in: SPECIES }
  validates :purpose, inclusion: { in: PURPOSES }
  validates :held_since, presence: true
  validates :head_count, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :price_per_head, numericality: { greater_than_or_equal_to: 0 }, allow_nil: true
  validates :ownership_percent, numericality: { greater_than: 0, less_than_or_equal_to: 100 }
  validates :currency, presence: true, if: -> { price_per_head.present? }
end
