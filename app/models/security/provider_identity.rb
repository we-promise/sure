# Whether a provider's data for a security's ticker is for the same instrument
# Sure already tracks. Tickers are reused after renames (FB now belongs to a
# ProShares ETF, not Meta), so a provider asked for a stored ticker can return
# another instrument's prices without any error.
#
# A security with a stored CUSIP is verified by comparing it with the CUSIP the
# provider lists for the ticker now. That does not depend on where the stored
# prices came from, so it still holds once the provider has supplied them.
#
# A security without one is verified once by comparing the provider's closes
# with Sure's recent closes on the same days; on a match, the provider's CUSIP
# is stored and later checks use it.
#
# Results are cached per security and provider. A check that cannot be made
# (the request failed, or Sure has no prices to compare against) is not cached:
# it is retried after a short backoff, once prices may have arrived.
class Security::ProviderIdentity
  # Largest relative difference between two closes on the same day.
  TOLERANCE = 0.15
  LOOKBACK = 30.days
  REFERENCE_DAYS = 5
  CACHE_TTL = 7.days
  RETRY_AFTER = 5.minutes

  def initialize(security, provider, provider_key:)
    @security = security
    @provider = provider
    @provider_key = provider_key
  end

  def verified?
    cached = Rails.cache.read(cache_key)
    return cached unless cached.nil?
    return false if Rails.cache.exist?(retry_key)

    result = check
    if result.nil?
      Rails.cache.write(retry_key, true, expires_in: RETRY_AFTER)
      return false
    end

    Rails.cache.write(cache_key, result, expires_in: CACHE_TTL)
    result
  end

  private
    attr_reader :security, :provider, :provider_key

    # true or false, or nil when it cannot be decided yet.
    def check
      security.cusip.present? ? check_cusip : check_prices
    end

    def check_cusip
      theirs = provider_cusip
      return nil if theirs.nil? || theirs == :unknown
      return true if theirs.casecmp?(security.cusip)

      log_mismatch("The ticker now belongs to another instrument; it may have been renamed", provider_cusip: theirs)
      false
    end

    def check_prices
      return nil if reference_prices.empty?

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
      return nil if pairs.empty?

      if pairs.all? { |ours, other| ours.positive? && ((other / ours) - 1).abs <= TOLERANCE }
        pin_cusip
        true
      else
        log_mismatch("Provider prices do not match this security's; its ticker may have changed")
        false
      end
    end

    # The provider's CUSIP for the ticker; :unknown when it lists none or cannot
    # look one up, nil when the request failed.
    def provider_cusip
      return :unknown unless provider.respond_to?(:fetch_security_cusip)

      response = provider.fetch_security_cusip(symbol: security.ticker, exchange_operating_mic: security.exchange_operating_mic)
      return nil unless response.success?

      response.data.presence || :unknown
    end

    def pin_cusip
      cusip = provider_cusip
      security.update_column(:cusip, cusip) if cusip.is_a?(String)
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

    def retry_key
      "#{cache_key}:retry"
    end

    def log_mismatch(message, **metadata)
      DebugLogEntry.capture(
        category: "security_price_fetch",
        level: "warn",
        message: message,
        source: self.class.name,
        provider_key: provider_key,
        metadata: {
          security_id: security.id,
          ticker: security.ticker,
          stored_cusip: security.cusip,
          reference_dates: reference_prices.map(&:date)
        }.merge(metadata)
      )
    end
end
