# Daily metal prices and nisab in the family currency. A family's manual price
# wins over provider data for the same or a later day; otherwise the latest
# earlier price is carried forward.
class Zakat::NisabSeries
  GOLD_GRAMS = 85
  SILVER_GRAMS = 595

  Price = Data.define(:per_gram, :date, :source)

  def initialize(family:, currency:, dates:, fx: nil)
    @family = family
    @currency = currency
    @dates = dates
    @fx = fx
    @prices = {}
  end

  def price(metal, date)
    prices_for(metal)[date]
  end

  def nisab(standard, date)
    p = price(standard, date)
    p && p.per_gram * grams(standard)
  end

  def grams(standard)
    standard.to_s == "silver" ? SILVER_GRAMS : GOLD_GRAMS
  end

  def stale?(metal, date)
    p = price(metal, date)
    p.nil? || (date - p.date).to_i > Zakat::MetalPrice::STALE_AFTER_DAYS
  end

  def missing?(metal, date)
    price(metal, date).nil?
  end

  private
    def prices_for(metal)
      @prices[metal.to_s] ||= build(metal.to_s)
    end

    def build(metal)
      return {} if @dates.empty?

      rows = Zakat::MetalPrice.where(metal: metal)
                              .where(family_id: [ nil, @family&.id ])
                              .where(date: ..@dates.last)
                              .order(:date)
                              .to_a
      fx = @fx || Zakat::FxTable.new(rows.map(&:currency), to: @currency, start_date: @dates.first, end_date: @dates.last)

      manual = rows.select(&:family_id).index_by(&:date)
      shared = rows.reject(&:family_id).group_by(&:date).transform_values(&:first)
      # A price that cannot be converted into the family currency is skipped,
      # so the last usable price carries forward instead of leaving a gap.
      # On the same day the family's own price is preferred.
      last_price = nil
      rows.select { |r| r.date < @dates.first }
          .sort_by { |r| [ r.date, r.family_id ? 1 : 0 ] }
          .each { |r| last_price = to_price(r, fx, @dates.first) || last_price }
      @dates.to_h do |date|
        [ manual[date], shared[date] ].compact.each do |row|
          converted = to_price(row, fx, date)
          if converted
            last_price = converted
            break
          end
        end
        [ date, last_price ]
      end
    end

    def to_price(row, fx, date)
      per_gram = fx.convert(row.price_per_gram, row.currency, date)
      per_gram && Price.new(per_gram: per_gram, date: row.date, source: row.source)
    end
end
