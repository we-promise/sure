# Keeps zakat_metal_prices filled with daily gold and silver prices per gram.
#
# Source chain:
#   1. Frankfurter v2 (keyless, already Sure's default FX provider) quotes XAU
#      and XAG per troy ounce, daily since 1999, directly in the target
#      currency, so history for the hawl window and missed years comes from it.
#   2. gold-api.com (keyless) supplies today's live spot when Frankfurter has
#      nothing yet for today.
#   3. A family's manual price always wins for its own date (entered in the UI).
class Zakat::MetalPriceSync
  METALS = { "gold" => "XAU", "silver" => "XAG" }.freeze
  TROY_OUNCE_GRAMS = Zakat::Profile::TROY_OUNCE_GRAMS

  Summary = Data.define(:currency, :inserted, :sources, :errors)

  def initialize(frankfurter: Provider::Frankfurter.new, gold_api: Provider::GoldApi.new)
    @frankfurter = frankfurter
    @gold_api = gold_api
  end

  def sync(currency:, start_date:, end_date: Date.current, include_live: true)
    currency = currency.to_s.upcase
    inserted = 0
    sources = Set.new
    errors = []

    METALS.each do |metal, symbol|
      rows = history_rows(metal, symbol, currency, start_date, end_date, errors)
      sources << "frankfurter" if rows.any?

      if include_live && end_date >= Date.current && rows.none? { |r| r[:date] == Date.current }
        live = live_row(metal, symbol, currency, errors)
        if live
          rows << live
          sources << "gold_api"
        end
      end

      inserted += upsert(rows)
    end

    Summary.new(currency: currency, inserted: inserted, sources: sources.to_a, errors: errors)
  end

  # Fill only the part of the window that has no provider rows yet.
  def backfill(currency:, start_date:, end_date: Date.current)
    earliest = ZakatMetalPrice.provider.where(currency: currency, date: start_date..end_date)
      .group(:metal).minimum(:date)
    covered = METALS.keys.all? { |m| earliest[m] && earliest[m] <= start_date + 7 }
    from = covered ? [ (latest_provider_date(currency) || start_date) - 3, start_date ].max : start_date
    sync(currency: currency, start_date: from, end_date: end_date)
  end

  private
    attr_reader :frankfurter, :gold_api

    def latest_provider_date(currency)
      ZakatMetalPrice.provider.where(currency: currency).maximum(:date)
    end

    def history_rows(metal, symbol, currency, start_date, end_date, errors)
      response = frankfurter.fetch_exchange_rates(from: symbol, to: currency, start_date: start_date, end_date: end_date)
      unless response.success?
        errors << { source: "frankfurter", metal: metal, message: response.error&.message }
        return []
      end

      Array(response.data).filter_map do |rate|
        value = rate.rate.to_d
        next unless value.positive?

        row(metal, currency, rate.date.to_date, value / TROY_OUNCE_GRAMS, "frankfurter")
      end
    end

    def live_row(metal, symbol, currency, errors)
      response = gold_api.fetch_spot(symbol: symbol, currency: currency)
      unless response.success?
        errors << { source: "gold_api", metal: metal, message: response.error&.message }
        return nil
      end

      quote = response.data
      return nil unless quote.currency.to_s.upcase == currency

      row(metal, currency, Date.current, quote.price_per_ounce / TROY_OUNCE_GRAMS, "gold_api")
    end

    def row(metal, currency, date, price_per_gram, source)
      now = Time.current
      { metal: metal, currency: currency, date: date, price_per_gram: price_per_gram.round(6),
        source: source, family_id: nil, created_at: now, updated_at: now }
    end

    def upsert(rows)
      return 0 if rows.empty?

      # One row per metal/currency/date; a later source in the list replaces an earlier one.
      unique = rows.index_by { |r| [ r[:metal], r[:currency], r[:date] ] }.values
      ZakatMetalPrice.upsert_all(
        unique,
        unique_by: :index_zakat_metal_prices_provider_unique,
        update_only: %i[price_per_gram source]
      )
      unique.size
    end
end
