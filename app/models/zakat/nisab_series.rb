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
      before = rows.select { |r| r.date < @dates.first }
      last = before.select(&:family_id).last.then { |m| m && m.date == before.last.date ? m : before.last }

      @dates.to_h do |date|
        row = manual[date] || shared[date]
        last = row if row
        [ date, last && to_price(last, fx, date) ]
      end
    end

    def to_price(row, fx, date)
      per_gram = fx.convert(row.price_per_gram, row.currency, date)
      per_gram && Price.new(per_gram: per_gram, date: row.date, source: row.source)
    end
end
