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

  def between(metal, from, to) = between_metals([ metal ], from, to).fetch(metal)

  def all_between(from, to) = between_metals(METALS.keys, from, to)

  def self.max_quote_age_days = Zakah::Rates::LOOKBACK_DAYS

  private
    def currency = family.primary_currency_code

    # Quotes are keyed by metal and date. One query loads all the requested pairs.
    def between_metals(metals, from, to)
      dates = from..to
      target = currency
      windows = metals.to_h { |metal| [ [ METALS.fetch(metal), target ], [ dates ] ] }
      rates = Zakah::Rates.load(windows)

      metals.index_with do |metal|
        code = METALS.fetch(metal)
        dates.index_with do |date|
          rate = rates.find_or_fetch_rate(from: code, to: target, date: date)
          rate ? quote(metal, rate.rate, rate.date) : missing(metal, date)
        end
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
