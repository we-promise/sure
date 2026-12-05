# What the zakat page shows about gold and silver prices on the assessment
# date: for each metal the price per gram, where it came from and how old it
# is, the nisab it gives under the user's profile, and which one is applied.
# Reads stored rows only; it never calls a provider.
#
# Kinds:
#   live       gold-api spot price for today, fetched in the last 15 minutes
#   cached     gold-api spot price, but the last refresh is older than that
#   historical Frankfurter daily reference price
#   manual     a price the family entered by hand
class Zakat::PriceBoard
  LIVE_FRESH_FOR = 15.minutes

  Entry = Data.define(:metal, :price_per_gram, :currency, :priced_on, :kind, :source, :converted,
                      :original_price, :original_unit, :original_currency, :purity, :observed_at, :fetched_at,
                      :grams, :nisab, :applied, :counted, :stale) do
    def available? = !price_per_gram.nil?
  end

  attr_reader :family, :profile, :nisab_series, :as_of, :currency, :applied_nisab

  def initialize(family:, profile:, nisab_series:, as_of:, currency:, applied_nisab:)
    @family = family
    @profile = profile
    @nisab_series = nisab_series
    @as_of = as_of
    @currency = currency
    @applied_nisab = applied_nisab
  end

  def entries
    @entries ||= ZakatMetalPrice::METALS.map { |metal| entry_for(metal) }
  end

  def available?
    entries.any?(&:available?)
  end

  def last_updated_at
    entries.filter_map { |e| e.fetched_at || e.observed_at }.max
  end

  private
    def entry_for(metal)
      grams = profile.nisab_grams(metal)
      counted = profile.nisab_metals.include?(metal)
      quote = nisab_series.price_on(metal, as_of)
      unless quote
        return Entry.new(metal:, price_per_gram: nil, currency:, priced_on: nil, kind: nil, source: nil, converted: false,
                         original_price: nil, original_unit: nil, original_currency: nil, purity: nil, observed_at: nil,
                         fetched_at: nil, grams:, nisab: nil, applied: false, counted:, stale: false)
      end

      row = stored_row(metal, quote[:priced_on])
      price = quote[:price]
      Entry.new(
        metal:, price_per_gram: price, currency:, priced_on: quote[:priced_on],
        kind: kind_for(row), source: row&.source || quote[:source].to_s,
        converted: row.present? && row.currency != currency,
        original_price: row&.original_price, original_unit: row&.original_unit, original_currency: row&.currency,
        purity: row&.purity, observed_at: row&.provider_observed_at, fetched_at: row&.fetched_at || row&.updated_at,
        grams:, nisab: grams * price,
        applied: applied_nisab.present? && applied_nisab.metal == metal,
        counted:, stale: (as_of - quote[:priced_on]).to_i > Zakat::NisabSeries::STALE_AFTER_DAYS
      )
    end

    # The row that priced the day: the family's own price first, then a
    # provider price in the family's currency, then the USD one it converts.
    def stored_row(metal, date)
      ZakatMetalPrice.visible_to(family)
        .where(metal: metal, date: date, currency: [ currency, Zakat::NisabSeries::PROVIDER_CURRENCY ].uniq)
        .order(Arel.sql("family_id IS NULL"), Arel.sql("currency <> #{ZakatMetalPrice.connection.quote(currency)}"))
        .first
    end

    def kind_for(row)
      return :manual if row&.manual?
      return :historical unless row&.source == Zakat::MetalPriceSync::LIVE_SOURCE

      fresh = row.date == Date.current && (row.fetched_at || row.updated_at) >= LIVE_FRESH_FOR.ago
      fresh ? :live : :cached
    end
end
