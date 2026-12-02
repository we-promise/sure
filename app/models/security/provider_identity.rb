# Whether a provider's prices for a security's ticker are for the same
# instrument Sure already prices. Tickers are reused after renames (FB now
# belongs to a ProShares ETF, not Meta), so a provider asked for a stored ticker
# can return another security's prices without any error.
#
# The check compares the provider's closes with Sure's own recent closes on the
# same dates. With nothing to compare against, the provider is not trusted.
# Results are cached per security and provider; a failed request is not cached,
# so it does not count against the security.
class Security::ProviderIdentity
  # Largest relative difference between two closes on the same day.
  TOLERANCE = 0.15
  LOOKBACK = 30.days
  REFERENCE_DAYS = 5
  CACHE_TTL = 7.days

  def initialize(security, provider, provider_key:)
    @security = security
    @provider = provider
    @provider_key = provider_key
  end

  def verified?
    cached = Rails.cache.read(cache_key)
    return cached unless cached.nil?

    result = check
    return false if result.nil?

    Rails.cache.write(cache_key, result, expires_in: CACHE_TTL)
    log_mismatch unless result
    result
  end

  private
    attr_reader :security, :provider, :provider_key

    # true or false, or nil when the provider could not be asked.
    def check
      return false if reference_prices.empty?

      response = provider.fetch_security_prices(
        symbol: security.ticker,
        exchange_operating_mic: security.exchange_operating_mic,
        start_date: reference_prices.last.date,
        end_date: reference_prices.first.date
      )
      return nil unless response.success?

      theirs = response.data.index_by(&:date)
      pairs = reference_prices.filter_map do |ours|
        [ ours.price.to_f, theirs[ours.date].price.to_f ] if theirs[ours.date]
      end
      return false if pairs.empty?

      pairs.all? { |ours, other| ours.positive? && ((other / ours) - 1).abs <= TOLERANCE }
    end

    def reference_prices
      @reference_prices ||= security.prices
        .where(date: LOOKBACK.ago.to_date.., carried_forward: false, provisional: false)
        .order(date: :desc)
        .limit(REFERENCE_DAYS)
        .to_a
    end

    def cache_key
      "security_provider_identity:#{provider_key}:#{security.id}"
    end

    def log_mismatch
      DebugLogEntry.capture(
        category: "security_price_fetch",
        level: "warn",
        message: "Provider prices do not match this security's; its ticker may have changed",
        source: self.class.name,
        provider_key: provider_key,
        metadata: {
          security_id: security.id,
          ticker: security.ticker,
          reference_dates: reference_prices.map(&:date)
        }
      )
    end
end
