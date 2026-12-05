# Price of one gram of pure gold or silver on a date. Rows without a family are
# provider data shared by everyone; a family's own row for the same date (a
# price entered by hand) wins for that family.
class ZakatMetalPrice < ApplicationRecord
  METALS = %w[gold silver].freeze
  MANUAL_SOURCE = "manual".freeze

  belongs_to :family, optional: true

  validates :metal, inclusion: { in: METALS }
  validates :date, :currency, :source, presence: true
  validates :price_per_gram, numericality: { greater_than: 0 }

  scope :provider, -> { where(family_id: nil) }
  scope :visible_to, ->(family) { where(family_id: [ nil, family.id ]) }

  def manual?
    family_id.present?
  end

  # Daily price series for a metal over [start_date, end_date], carrying the
  # last known price forward. Days before the first price have no quote: a
  # price is never taken from after the day it values. Returns { date => PriceQuote }, where a quote records
  # which stored row priced that day so receipts can show source and age.
  PriceQuote = Data.define(:date, :price_per_gram, :currency, :source, :priced_on) do
    def stale_days = (date - priced_on).to_i.abs
  end

  def self.daily_series(family:, metal:, currency:, start_date:, end_date:)
    rows = visible_to(family)
      .where(metal: metal, currency: currency)
      .where(date: ..end_date)
      .order(:date, Arel.sql("family_id IS NULL"))
      .pluck(:date, :price_per_gram, :source, :family_id)

    # Manual rows sort before provider rows on the same date, so keep the first.
    by_date = rows.each_with_object({}) { |(date, price, source, _), h| h[date] ||= [ price, source ] }
    return {} if by_date.empty?

    dates = by_date.keys.sort
    series = {}
    pointer = 0
    current = nil

    (start_date..end_date).each do |day|
      while pointer < dates.size && dates[pointer] <= day
        current = dates[pointer]
        pointer += 1
      end
      next unless current

      priced_on = current
      price, source = by_date.fetch(priced_on)
      series[day] = PriceQuote.new(date: day, price_per_gram: price, currency: currency, source: source, priced_on: priced_on)
    end

    series
  end

  def self.latest_for(family:, metal:, currency:, on: Date.current)
    daily_series(family:, metal:, currency:, start_date: on, end_date: on)[on]
  end
end
