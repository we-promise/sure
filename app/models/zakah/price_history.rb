# The metal and FX rates the hawl needs, into the family currency. A normal
# sync only imports the pairs the accounts use, so XAU/XAG history, and the
# account currencies before the accounts' own history, may be missing; this
# notices that and imports it in the background.
class Zakah::PriceHistory
  # How long the page says "preparing" at most, and how long before a range
  # the provider couldn't fill is tried again: page loads never queue an
  # import each.
  PENDING_TTL = 15.minutes
  RETRY_AFTER = 6.hours

  attr_reader :user, :today

  # today is a Date in the family's time zone (Date.current in a request).
  def initialize(user, today:, hawl_start_on: nil)
    @user = user
    @today = today
    @hawl_start_on = hawl_start_on
  end

  # Enqueues the import, without waiting, when a pair lacks stored rates
  # over the range. True while that import is pending.
  def import_if_missing
    return false unless missing?

    if Rails.cache.write(key(:attempt), true, expires_in: RETRY_AFTER, unless_exist: true)
      Rails.cache.write(key(:pending), true, expires_in: PENDING_TTL)
      Zakah::PriceHistoryImportJob.perform_later(family, codes, from, today, key(:pending))
    end
    importing?
  end

  def importing? = Rails.cache.exist?(key(:pending))

  # From the hawl's start, or a solar year back so a Hijri year fits, minus
  # the quote age a lookup on the first day may reach back for.
  def from = [ @hawl_start_on, today - 1.year ].compact.min - Zakah::MetalPrice.max_quote_age_days

  # The metals, then the accounts' foreign currencies.
  def codes
    @codes ||= (Zakah::MetalPrice::METALS.values +
                user.accessible_accounts.distinct.pluck(:currency).compact.sort - [ currency ]).uniq
  end

  # A pair is missing when it has no stored rate near either end of the
  # range. Gaps inside the range are left to the lookups, which report them.
  def missing?
    spans = ExchangeRate.where(from_currency: codes, to_currency: currency, date: from..today)
      .where("exchange_rates.rate > 0")
      .group(:from_currency)
      .pluck(:from_currency, Arel.sql("MIN(date)"), Arel.sql("MAX(date)"))
      .to_h { |code, first, last| [ code, [ first, last ] ] }
    max_age = Zakah::MetalPrice.max_quote_age_days

    codes.any? do |code|
      first, last = spans[code]
      first.nil? || first > from + max_age || last < today - max_age
    end
  end

  private
    def family = user.family

    def currency = family.primary_currency_code

    def key(kind) = [ "zakah_price_history", kind, family.id, currency, from, today ].join(":")
end
