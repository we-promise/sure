# frozen_string_literal: true

# Resolve the asset itself so a provider search cannot substitute a trading pair.
# Resolution makes no provider call, so an error here comes from storing the
# security, which an offline fallback would hit too. It propagates on purpose: trades
# are cached only once processed, so the next sync retries them instead of
# losing them for good.
#
# A symbol that cannot be a ticker resolves to nil and its trade or holding is
# skipped. That is reported once a day per account and symbol, since retrying
# cannot change the outcome.
#
# The asset security is bound to the crypto price provider, so it is only used
# while that provider is enabled. Without it (an operator who left it out of
# SECURITIES_PROVIDERS, for example) the security could never be priced, and
# the provider search below keeps working as it did.
class BinanceAccount::SecurityResolver
  UNRESOLVABLE_MESSAGE = "Binance asset cannot be tracked as a security"
  FALLBACK_EXCHANGE_MIC = "XBNC"

  def self.resolve(ticker, symbol, binance_account: nil)
    symbol = symbol.presence || ticker.to_s.delete_prefix("CRYPTO:")
    return resolve_by_search(ticker, symbol) unless canonical?

    security = Onchain::SecurityResolver.resolve(symbol: symbol, canonicalize: false)
    report_unresolvable(symbol, binance_account) if security.nil?
    security
  end

  # Whether assets resolve to their own crypto-priced security.
  def self.canonical?
    Onchain::SecurityResolver.price_provider_enabled?
  end

  # On failure, saves an offline security so syncs are not blocked by provider
  # outages.
  def self.resolve_by_search(ticker, symbol)
    Security::Resolver.new(ticker).resolve
  rescue StandardError => e
    Rails.logger.warn "BinanceAccount::SecurityResolver - resolver failed for #{ticker}: #{e.message}"
    Security.find_or_initialize_by(ticker: ticker, exchange_operating_mic: FALLBACK_EXCHANGE_MIC).tap do |sec|
      sec.name = symbol if sec.name.blank?
      sec.offline = true unless sec.offline
      sec.save! if sec.changed?
    end
  end

  def self.report_unresolvable(symbol, binance_account)
    reported = binance_account&.reported_unresolvable_symbols
    return if reported&.include?(symbol.to_s)

    account_provider = binance_account&.account_provider
    already_reported = DebugLogEntry.where(provider_key: "binance", message: UNRESOLVABLE_MESSAGE, account_provider: account_provider)
      .where(created_at: Time.current.beginning_of_day..)
      .where("metadata ->> 'symbol' = ?", symbol.to_s)
      .exists?

    unless already_reported
      DebugLogEntry.capture(
        category: "provider_sync", level: "warn", message: UNRESOLVABLE_MESSAGE,
        source: name, provider_key: "binance",
        family: binance_account&.binance_item&.family, account_provider: account_provider,
        metadata: { symbol: symbol.to_s }
      )
    end
    reported&.add(symbol.to_s)
  end
  private_class_method :resolve_by_search, :report_unresolvable
end
