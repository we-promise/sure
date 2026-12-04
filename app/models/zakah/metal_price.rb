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

  # One Quote per day, from one query. Zakah::Rates gives the latest stored
  # rate on or before each date, at most max_quote_age_days old, never a
  # later one.
  def between(metal, from, to)
    code = METALS.fetch(metal)
    rates = Zakah::Rates.load({ [ code, currency ] => [ from..to ] })

    (from..to).index_with do |date|
      rate = rates.find_or_fetch_rate(from: code, to: currency, date: date)
      rate ? quote(metal, rate.rate, rate.date) : missing(metal, date)
    end
  end

  def self.max_quote_age_days = Zakah::Rates::LOOKBACK_DAYS

  private
    def currency = family.primary_currency_code

    def quote(metal, rate, quoted_on)
      Quote.new(metal: metal, per_gram: Money.new(BigDecimal(rate.to_s) / TROY_OUNCE_GRAMS, currency),
                quoted_on: quoted_on, gaps: [])
    end

    def missing(metal, date)
      Quote.new(metal: metal, per_gram: nil, quoted_on: nil,
                gaps: [ Zakah::Gap.new(reason: :missing_metal_quote, subject: metal, on: date) ])
    end
end
