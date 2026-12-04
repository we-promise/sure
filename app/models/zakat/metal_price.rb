class Zakat::MetalPrice < ApplicationRecord
  METALS = %w[gold silver].freeze
  SOURCES = %w[manual yahoo_finance twelve_data].freeze
  STALE_AFTER_DAYS = 7

  belongs_to :family, optional: true

  validates :metal, inclusion: { in: METALS }
  validates :source, inclusion: { in: SOURCES }
  validates :date, :currency, presence: true
  validates :price_per_gram, numericality: { greater_than: 0 }

  scope :shared, -> { where(family_id: nil) }

  # A family's manual price for the day wins over provider data; otherwise the
  # nearest earlier price is carried forward. Returns nil when nothing exists.
  def self.price_on(metal, date, family:)
    base = where(metal: metal).where("date <= ?", date)
    manual = family ? base.where(family_id: family.id).order(date: :desc).first : nil
    provider = base.shared.order(date: :desc).first

    return manual if manual && (provider.nil? || manual.date >= provider.date)

    provider || manual
  end

  def stale_on?(on_date)
    (on_date - date).to_i > STALE_AFTER_DAYS
  end
end
