# Keeps zakat_metal_prices filled with daily gold and silver prices per gram.
#
# Two kinds of provider row, kept apart by `source`:
#   - "frankfurter": the daily reference price (Frankfurter v2, keyless, Sure's
#     default FX provider). XAU/XAG per troy ounce, directly in the target
#     currency, daily since 1999. Used for every past day: the hawl window,
#     the monthly breakdown and missed years.
#   - "gold_api": the live spot price (gold-api.com, keyless) for today only,
#     refreshed every few minutes. It never replaces a reference row; when the
#     reference price for a day is published it replaces that day's live row.
# A family's manual price is a separate row (family_id set) and always wins
# for its own date, for that family only.
#
# Every row keeps the price as the source gave it (original_price,
# original_unit), when the provider observed it and when it was fetched.
# price_per_gram = price per troy ounce / 31.1034768, kept to 6 decimals.
class Zakat::MetalPriceSync
  METALS = { "gold" => "XAU", "silver" => "XAG" }.freeze
  TROY_OUNCE_GRAMS = Zakat::Profile::TROY_OUNCE_GRAMS
  REFERENCE_SOURCE = "frankfurter".freeze
  LIVE_SOURCE = "gold_api".freeze

  Summary = Data.define(:currency, :inserted, :sources, :errors, :max_age) do
    def ok? = errors.empty?
  end

  def initialize(frankfurter: Provider::Frankfurter.new, gold_api: Provider::GoldApi.new)
    @frankfurter = frankfurter
    @gold_api = gold_api
  end

  # Reference history for [start_date, end_date], then (optionally) today's
  # live price when the reference has nothing for today yet.
  def sync(currency:, start_date:, end_date: Date.current, include_live: true)
    currency = currency.to_s.upcase
    errors = []
    inserted = 0
    sources = Set.new

    METALS.each do |metal, symbol|
      rows = history_rows(metal, symbol, currency, start_date, end_date, errors)
      next if rows.empty?

      sources << REFERENCE_SOURCE
      inserted += upsert_reference(rows)
    end

    summary = Summary.new(currency: currency, inserted: inserted, sources: sources.to_a, errors: errors, max_age: nil)
    return summary unless include_live && end_date >= Date.current

    live = refresh_live(currency: currency)
    Summary.new(currency: currency, inserted: inserted + live.inserted, sources: (sources.to_a + live.sources).uniq,
                errors: errors + live.errors, max_age: live.max_age)
  end

  # Fill only the part of the window that has no reference rows yet, so a
  # re-run fetches a few recent days instead of the whole history.
  def backfill(currency:, start_date:, end_date: Date.current)
    currency = currency.to_s.upcase
    earliest = ZakatMetalPrice.provider.where(currency: currency, source: REFERENCE_SOURCE, date: start_date..end_date)
      .group(:metal).minimum(:date)
    covered = METALS.keys.all? { |m| earliest[m] && earliest[m] <= start_date + 7 }
    from = covered ? [ (latest_reference_date(currency) || start_date) - 3, start_date ].max : start_date
    sync(currency: currency, start_date: from, end_date: end_date)
  end

  # Today's live spot price for both metals. Writes today's row unless a
  # reference row for today already exists.
  def refresh_live(currency:)
    currency = currency.to_s.upcase
    errors = []
    rows = []
    max_ages = []

    METALS.each do |metal, symbol|
      response = gold_api.fetch_spot(symbol: symbol, currency: currency)
      unless response.success?
        errors << { source: LIVE_SOURCE, metal: metal, code: response.error.try(:failure_code), message: response.error&.message }
        next
      end

      quote = response.data
      if quote.currency.to_s.upcase != currency
        errors << { source: LIVE_SOURCE, metal: metal, code: :currency_mismatch, message: "asked #{currency}, got #{quote.currency}" }
        next
      end

      max_ages << quote.max_age if quote.max_age
      rows << row(metal, currency, Date.current, quote.price_per_ounce, LIVE_SOURCE, observed_at: quote.updated_at)
    end

    inserted = upsert_live(rows)
    Summary.new(currency: currency, inserted: inserted, sources: rows.any? ? [ LIVE_SOURCE ] : [], errors: errors, max_age: max_ages.min)
  end

  private
    attr_reader :frankfurter, :gold_api

    def latest_reference_date(currency)
      ZakatMetalPrice.provider.where(currency: currency, source: REFERENCE_SOURCE).maximum(:date)
    end

    # Frankfurter's XAU->CUR rate is the price of one troy ounce in CUR (for
    # example XAU->USD 3,643.10 on 2026-12-01), not its inverse.
    def history_rows(metal, symbol, currency, start_date, end_date, errors)
      response = frankfurter.fetch_exchange_rates(from: symbol, to: currency, start_date: start_date, end_date: end_date)
      unless response.success?
        errors << { source: REFERENCE_SOURCE, metal: metal, code: response.error.try(:failure_code), message: response.error&.message }
        return []
      end

      Array(response.data).filter_map do |rate|
        price_per_ounce = BigDecimal(rate.rate.to_s, exception: false)
        next unless price_per_ounce&.positive?

        row(metal, currency, rate.date.to_date, price_per_ounce, REFERENCE_SOURCE, observed_at: nil)
      end
    end

    def row(metal, currency, date, price_per_ounce, source, observed_at:)
      now = Time.current
      {
        metal: metal, currency: currency, date: date, family_id: nil, source: source,
        price_per_gram: (price_per_ounce / TROY_OUNCE_GRAMS).round(6),
        original_price: price_per_ounce.round(6), original_unit: "troy_ounce", purity: 1,
        provider_observed_at: observed_at, fetched_at: now, created_at: now, updated_at: now
      }
    end

    # updated_at is set by upsert_all itself (record_timestamps).
    UPDATED_COLUMNS = %i[price_per_gram source original_price original_unit purity provider_observed_at fetched_at].freeze

    # The reference price for a day replaces whatever provider row that day had.
    def upsert_reference(rows)
      return 0 if rows.empty?

      unique = rows.index_by { |r| [ r[:metal], r[:currency], r[:date] ] }.values
      ZakatMetalPrice.upsert_all(unique, unique_by: :index_zakat_metal_prices_provider_unique, update_only: UPDATED_COLUMNS)
      unique.size
    end

    # A live quote only replaces an earlier live quote, never a reference row.
    def upsert_live(rows)
      return 0 if rows.empty?

      table = ZakatMetalPrice.quoted_table_name
      live = ZakatMetalPrice.connection.quote(LIVE_SOURCE)
      assignments = (UPDATED_COLUMNS + %i[updated_at]).map do |column|
        "#{column} = CASE WHEN #{table}.source = #{live} THEN EXCLUDED.#{column} ELSE #{table}.#{column} END"
      end

      ZakatMetalPrice.upsert_all(rows, unique_by: :index_zakat_metal_prices_provider_unique, on_duplicate: Arel.sql(assignments.join(", ")), record_timestamps: false)
      rows.size
    end
end
