class Zakat::MetalPrice < ApplicationRecord
  METALS = %w[gold silver].freeze
  SOURCES = %w[manual yahoo_finance twelve_data].freeze
  STALE_AFTER_DAYS = 7

  belongs_to :family, optional: true

  validates :metal, inclusion: { in: METALS }
  validates :source, inclusion: { in: SOURCES }
  validates :date, :currency, presence: true
  validates :price_per_gram, numericality: { greater_than: 0 }

  # Yahoo futures symbols, priced per troy ounce of pure metal.
  PROVIDER_SYMBOLS = { "gold" => "GC=F", "silver" => "SI=F" }.freeze
  GRAMS_PER_TROY_OUNCE = BigDecimal("31.1034768")

  scope :shared, -> { where(family_id: nil) }

  # Fetches daily prices from the market data provider and stores them as
  # shared rows. Returns { "gold" => count, "silver" => count }; a metal whose
  # fetch fails is logged and skipped so the other still lands.
  def self.sync_from_provider(start_date:, end_date: Date.current, provider: Provider::Registry.get_provider(:yahoo_finance))
    PROVIDER_SYMBOLS.to_h do |metal, symbol|
      response = provider.fetch_security_prices(symbol: symbol, start_date: start_date, end_date: end_date)

      unless response.success?
        DebugLogEntry.capture(
          category: "provider_sync", level: "error",
          message: "Zakat metal price fetch failed",
          source: name, provider_key: "yahoo_finance",
          metadata: { metal: metal, symbol: symbol, error: response.error&.message }
        )
        next [ metal, 0 ]
      end

      [ metal, store_ounce_prices(metal, response.data) ]
    end
  end

  def self.store_ounce_prices(metal, prices)
    now = Time.current
    rows = prices.filter_map do |p|
      next unless p.price.to_d.positive?

      { metal: metal, date: p.date, currency: p.currency.presence || "USD", source: "yahoo_finance",
        price_per_gram: (p.price.to_d / GRAMS_PER_TROY_OUNCE).round(6), family_id: nil,
        created_at: now, updated_at: now }
    end
    return 0 if rows.empty?

    upsert_all(rows, unique_by: :idx_zakat_metal_prices_provider_unique,
               update_only: %i[price_per_gram updated_at])
    rows.size
  end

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
