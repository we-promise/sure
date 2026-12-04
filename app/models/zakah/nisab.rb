# The nisab threshold on a date, from the madhab's grams of gold and silver
# and the metals' prices that day.
class Zakah::Nisab
  # threshold, gold and silver are Money or nil; basis is the basis applied
  # (:gold or :silver); *_quote_on is the date of the XAU/XAG quote.
  Value = Data.define(:threshold, :basis, :gold, :silver, :gold_quote_on, :silver_quote_on, :gaps)

  CACHE_TTL = 1.hour

  attr_reader :user

  # prices is a Zakah::MetalPrice; pass the page's own so today's price is
  # fetched at most once per request.
  def initialize(user, prices: nil, today: Date.current)
    @user = user
    @prices = prices || Zakah::MetalPrice.new(user.family, today: today)
  end

  def on(date) = between(date, date).fetch(date)

  # One Value per day, from one price query per metal. Cached until a rate
  # for these pairs is stored or changed, or the madhab changes.
  def between(from, to)
    Rails.cache.fetch(cache_key(from, to), expires_in: CACHE_TTL) do
      quotes = metals.index_with { |metal| @prices.between(metal, from, to) }
      (from..to).index_with { |date| value(quotes.transform_values { |by_date| by_date.fetch(date) }) }
    end
  end

  private
    def setting = @setting ||= user.zakah_setting || ZakahSetting.new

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
      amounts = quotes.to_h { |metal, quote| [ metal, quote.per_gram && quote.per_gram * ruling.fetch(grams_key(metal)) ] }
      gaps = needed.flat_map { |metal| quotes.fetch(metal).gaps }
      # min_by keeps the first of equal amounts, so a tie names the first metal.
      basis, threshold = needed.map { |metal| [ metal, amounts[metal] ] }.min_by(&:last) if gaps.empty?

      Value.new(threshold: threshold, basis: basis, gold: amounts[:gold], silver: amounts[:silver],
                gold_quote_on: quotes[:gold]&.quoted_on, silver_quote_on: quotes[:silver]&.quoted_on, gaps: gaps)
    end

    def cache_key(from, to)
      codes = metals.map { |metal| Zakah::MetalPrice::METALS.fetch(metal) }
      rates_version = ExchangeRate.where(from_currency: codes, to_currency: currency).updated_at_version
      [ "zakah_nisab", currency, setting.madhab, ruling.to_s, from, to, @prices.today, rates_version,
        Zakah::MetalPrice.max_quote_age_days ]
    end
end
