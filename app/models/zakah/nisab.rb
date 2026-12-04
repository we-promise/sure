# The nisab threshold on a date, from the madhab's grams of gold and silver
# and the metals' prices that day.
class Zakah::Nisab
  MetalValue = Data.define(:metal, :per_gram, :grams, :amount, :quoted_on)

  # threshold, gold and silver are Money or nil; basis is the basis applied
  # (:gold or :silver); *_quote_on is the date of the XAU/XAG quote.
  Value = Data.define(:threshold, :basis, :gold, :silver, :gold_quote_on, :silver_quote_on, :gaps, :metal_values) do
    def initialize(metal_values: [], **) = super
  end

  CACHE_TTL = 1.hour

  attr_reader :user

  def initialize(user, prices: nil)
    @user = user
    @prices = prices || Zakah::MetalPrice.new(user.family)
  end

  def on(date) = between(date, date).fetch(date)

  # One Value per day, from one price query. Cached until a rate
  # for these pairs is stored or changed, or the madhab changes.
  def between(from, to)
    Rails.cache.fetch(cache_key(from, to), expires_in: CACHE_TTL) do
      quotes = @prices.all_between(from, to)
      (from..to).index_with { |date| value(quotes.transform_values { |by_date| by_date.fetch(date) }) }
    end
  end

  private
    def setting = @setting ||= user.zakah_setting_or_default

    def ruling = setting.rules.nisab.value

    def currency = user.family.primary_currency_code

    # The metals the madhab gives grams for, in Zakah::MetalPrice::METALS order.
    def metals = Zakah::MetalPrice::METALS.keys.select { |metal| ruling.key?(grams_key(metal)) }

    def grams_key(metal) = :"#{metal}_grams"

    # The metals the basis compares; a missing price for any of them leaves
    # the threshold unknown.
    def needed
      case ruling.fetch(:basis)
      when :lower then metals
      when *metals then [ ruling.fetch(:basis) ]
      else raise ArgumentError, "unknown nisab basis: #{ruling.fetch(:basis).inspect}"
      end
    end

    def value(quotes)
      metal_values = quotes.transform_values do |quote|
        grams = ruling[grams_key(quote.metal)]
        amount = quote.per_gram * grams if quote.per_gram && grams
        MetalValue.new(metal: quote.metal, per_gram: quote.per_gram, grams: grams, amount: amount, quoted_on: quote.quoted_on)
      end
      gaps = needed.flat_map { |metal| quotes.fetch(metal).gaps }
      # min_by keeps the first of equal amounts, so a tie names the first metal.
      basis, threshold = needed.map { |metal| [ metal, metal_values.fetch(metal).amount ] }.min_by(&:last) if gaps.empty?

      gold, silver = metal_values.values_at(:gold, :silver)
      Value.new(threshold: threshold, basis: basis, gold: gold.amount, silver: silver.amount,
                gold_quote_on: gold.quoted_on, silver_quote_on: silver.quoted_on,
                gaps: gaps, metal_values: metal_values.values)
    end

    def cache_key(from, to)
      codes = Zakah::MetalPrice::METALS.values
      rates_version = ExchangeRate.where(from_currency: codes, to_currency: currency).updated_at_version
      [ "zakah_nisab/v2", currency, setting.madhab, ruling.to_s, from, to, rates_version,
        Zakah::MetalPrice.max_quote_age_days ]
    end
end
