# Gold and silver prices per gram in the family currency, from stored XAU/XAG
# exchange rates. A quote may be up to Rails.configuration.x.zakah.max_quote_age_days
# older than the date it prices, and never newer: ExchangeRate.find_stored_rate
# and rates_for fall back to a later rate, so they are not used here.
class Zakah::MetalPrice
  METALS = { gold: "XAU", silver: "XAG" }.freeze
  # Rates quote a troy ounce.
  TROY_OUNCE_GRAMS = BigDecimal("31.1034768")

  # per_gram is Money or nil; quoted_on is the date of the rate used.
  Quote = Data.define(:metal, :per_gram, :quoted_on, :gaps)

  attr_reader :family, :today

  # today is a Date in the family's time zone (Date.current in a request).
  def initialize(family, today: Date.current)
    @family = family
    @today = today
    @fetched = {}
  end

  def on(metal, date) = between(metal, date, date).fetch(date)

  def all_on(date) = METALS.keys.map { |metal| on(metal, date) }

  # One Quote per day. Reads stored rates in one query, and asks the provider
  # only for today's price, at most once per metal; past dates never fetch.
  def between(metal, from, to)
    code = METALS.fetch(metal)
    rates = stored_rates(code, from, to)
    index = -1

    (from..to).index_with do |date|
      index += 1 while index + 1 < rates.size && rates[index + 1].first <= date
      quoted_on, rate = rates[index] if index >= 0
      quoted_on, rate = fetched_rate(code) if date == today && !usable?(quoted_on, date)

      usable?(quoted_on, date) ? quote(metal, rate, quoted_on) : missing(metal, date)
    end
  end

  def self.max_quote_age_days = Rails.configuration.x.zakah.max_quote_age_days

  private
    def currency = family.primary_currency_code

    def max_age = self.class.max_quote_age_days

    def stored_rates(code, from, to)
      ExchangeRate.where(from_currency: code, to_currency: currency, date: (from - max_age)..to)
        .where("exchange_rates.rate > 0")
        .order(:date)
        .pluck(:date, :rate)
    end

    def usable?(quoted_on, date) = quoted_on.present? && quoted_on <= date && quoted_on >= date - max_age

    def quote(metal, rate, quoted_on)
      Quote.new(metal: metal, per_gram: Money.new(BigDecimal(rate.to_s) / TROY_OUNCE_GRAMS, currency),
                quoted_on: quoted_on, gaps: [])
    end

    def missing(metal, date)
      Quote.new(metal: metal, per_gram: nil, quoted_on: nil,
                gaps: [ Zakah::Gap.new(reason: :missing_metal_quote, subject: metal, on: date) ])
    end

    # [date, rate] from the provider for today, or nil. The page must render
    # when the provider is down, so a failure is logged and becomes a gap.
    def fetched_rate(code)
      return @fetched[code] if @fetched.key?(code)

      @fetched[code] = begin
        rate = ExchangeRate.find_or_fetch_rate(from: code, to: currency, date: today)
        log_failure(code, "no quote returned") if rate.nil?
        rate && [ rate.date.to_date, rate.rate ]
      rescue StandardError => e
        log_failure(code, "#{e.class}: #{e.message}")
        nil
      end
    end

    def log_failure(code, reason)
      DebugLogEntry.capture(
        category: "zakah", level: "warn", source: "zakah_metal_price",
        message: "Zakah metal price #{code}/#{currency} on #{today}: #{reason}",
        family: family, provider_key: ExchangeRate.provider_name,
        metadata: { pair: "#{code}/#{currency}", from_date: today, to_date: today }
      )
    end
end
