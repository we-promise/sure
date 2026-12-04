# Gold and silver prices per gram in the family currency, from stored XAU/XAG
# exchange rates only: the page never asks the provider, and
# Zakah::PriceHistoryImportJob downloads what is missing.
class Zakah::MetalPrice
  METALS = { gold: "XAU", silver: "XAG" }.freeze
  # Rates quote a troy ounce.
  TROY_OUNCE_GRAMS = BigDecimal("31.1034768")

  # per_gram is Money or nil; quoted_on is the date of the rate used.
  Quote = Data.define(:metal, :per_gram, :quoted_on, :gaps)

  attr_reader :family

  def initialize(family)
    @family = family
  end

  def on(metal, date) = between(metal, date, date).fetch(date)

  def all_on(date) = METALS.keys.map { |metal| on(metal, date) }

  # One Quote per day, from one query.
  def between(metal, from, to)
    stored_rates_between(METALS.fetch(metal), from, to).to_h do |date, (quoted_on, rate)|
      [ date, quoted_on ? quote(metal, rate, quoted_on) : missing(metal, date) ]
    end
  end

  def self.max_quote_age_days = Rails.configuration.x.zakah.max_quote_age_days

  private
    def currency = family.primary_currency_code

    def max_age = self.class.max_quote_age_days

    # { date => [quoted_on, rate] }, or [nil, nil] when no rate is usable: the
    # latest stored rate on or before the date, at most max_age days old, and
    # never a later one (ExchangeRate.find_stored_rate and rates_for fall back
    # to a later rate, so they are not used). Zakah::Rates from #8 has the
    # same rule; this is the one method to switch to it.
    def stored_rates_between(code, from, to)
      rates = ExchangeRate.where(from_currency: code, to_currency: currency, date: (from - max_age)..to)
        .where("exchange_rates.rate > 0")
        .order(:date)
        .pluck(:date, :rate)
      index = -1

      (from..to).index_with do |date|
        index += 1 while index + 1 < rates.size && rates[index + 1].first <= date
        quoted_on, rate = rates[index] if index >= 0
        quoted_on && quoted_on >= date - max_age ? [ quoted_on, rate ] : [ nil, nil ]
      end
    end

    def quote(metal, rate, quoted_on)
      Quote.new(metal: metal, per_gram: Money.new(BigDecimal(rate.to_s) / TROY_OUNCE_GRAMS, currency),
                quoted_on: quoted_on, gaps: [])
    end

    def missing(metal, date)
      Quote.new(metal: metal, per_gram: nil, quoted_on: nil,
                gaps: [ Zakah::Gap.new(reason: :missing_metal_quote, subject: metal, on: date) ])
    end
end
