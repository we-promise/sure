# frozen_string_literal: true

# Maps an on-chain asset symbol onto a Security.
#
# The ticker is bound straight to the crypto price provider instead of going
# through Security::Resolver's provider search: a search for "USDC" can come
# back as a EUR- or TRY-quoted pair, which would silently value the holding in
# the wrong currency and then need FX to repair. A "CRYPTO:<SYMBOL>" ticker is
# understood by the crypto provider as the USD-quoted asset, full stop.
class Onchain::SecurityResolver
  TICKER_PREFIX = "CRYPTO:"

  # The only securities provider that prices bare crypto symbols.
  PRICE_PROVIDER = "binance_public"
  EXCHANGE_MIC = Provider::BinancePublic::BINANCE_MIC

  # Tickers we are willing to create. Spam airdrops routinely use their symbol
  # as an advertisement ("Visit site to claim", emoji, URLs); those resolve to
  # nil rather than polluting the securities table.
  SYMBOL_PATTERN = /\A[A-Z0-9][A-Z0-9.\-]{0,11}\z/

  class << self
    # @return [Security, nil] nil when the symbol cannot be a ticker
    def resolve(symbol:, name: nil, canonicalize: true)
      new(symbol: symbol, name: name, canonicalize: canonicalize).resolve
    end

    # Whether this symbol resolves to something the price provider can quote.
    # Used to decide which detected tokens are pre-checked for import.
    def priceable?(symbol)
      new(symbol: symbol).ticker_symbol.present?
    end

    # Orders securities sharing a ticker under different MICs: an online row
    # first, since an offline one is never priced, then our own row, so the
    # choice does not depend on row order.
    def by_preference(securities)
      securities.order(
        :offline,
        Arel.sql(Security.sanitize_sql_array([ "CASE WHEN UPPER(exchange_operating_mic) = ? THEN 0 ELSE 1 END", EXCHANGE_MIC ])),
        :created_at
      )
    end

    # Whether anything is configured that can price crypto at all. When it is
    # not, every on-chain holding is valued at zero — which users report as a
    # sync bug — so the UI says so before they link rather than after.
    def price_provider_enabled?
      Setting.enabled_securities_providers.include?(PRICE_PROVIDER)
    end

    # Adds the crypto provider to the enabled securities providers, leaving the
    # others alone — enabling crypto prices must not turn off whatever is pricing
    # the user's equities. Returns true only when this call turned it on: crypto
    # holdings in every family are then priceable, so the caller should queue a
    # MarketDataRefreshJob.
    def enable_price_provider!
      return false if price_provider_enabled?

      Setting.securities_providers = (Setting.enabled_securities_providers + [ PRICE_PROVIDER ]).uniq.join(",")
      # SECURITIES_PROVIDERS in the environment overrides the saved setting.
      price_provider_enabled?
    end
  end

  def initialize(symbol:, name: nil, canonicalize: true)
    @symbol = symbol
    @name = name
    @canonicalize = canonicalize
  end

  def resolve
    return nil if ticker_symbol.blank?

    existing_security || create_security
  end

  # The canonical symbol this asset is tracked under, or nil when unusable.
  def ticker_symbol
    return @ticker_symbol if defined?(@ticker_symbol)

    candidate = @canonicalize ? Onchain::AssetSymbol.canonical(symbol) : symbol.to_s.strip.upcase
    @ticker_symbol = SYMBOL_PATTERN.match?(candidate) ? candidate : nil
  end

  private
    attr_reader :symbol, :name

    def ticker
      "#{TICKER_PREFIX}#{ticker_symbol}"
    end

    # Deliberately ignores exchange_operating_mic. A Security for this ticker may
    # already exist under another MIC (an exchange provider created it first);
    # reusing it keeps one asset in one record instead of splitting holdings
    # across two rows for the same coin.
    def existing_security
      security = self.class.by_preference(Security.where(ticker: ticker)).first
      return nil if security.nil?

      # A blank price_provider falls back to whichever provider happens to be
      # enabled first, and only the crypto one quotes a bare coin symbol — so a
      # reused row would price at zero and read as a broken sync. A provider
      # another integration deliberately chose is left alone: the CRYPTO: prefix
      # is shared with the exchange integrations, and stomping their choice would
      # break their pricing to fix ours.
      #
      # A row without a provider that was stored offline is a fallback written
      # when an earlier resolution failed, not a decision that it has no price:
      # adopting it without bringing it back online would never price it.
      if security.price_provider.blank?
        attributes = { price_provider: PRICE_PROVIDER }
        attributes.merge!(offline: false, offline_reason: nil, failed_fetch_count: 0, failed_fetch_at: nil) if security.offline?
        security.update!(attributes)
      end

      security
    end

    def create_security
      Security.transaction(requires_new: true) do
        Security.create!(
          ticker: ticker,
          name: name.presence || ticker_symbol,
          exchange_operating_mic: EXCHANGE_MIC,
          price_provider: PRICE_PROVIDER
        )
      end
    rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid => error
      if error.is_a?(ActiveRecord::RecordInvalid)
        details = error.record.errors.details
        raise unless details.keys == [ :ticker ] && details[:ticker].all? { |detail| detail[:error] == :taken }
      end
      existing_security || raise(error)
    end
end
