module TradeRepublicAccount::DataHelpers
  extend ActiveSupport::Concern

  # Timeline event classification lives in Provider::TradeRepublicTimelineEvent;
  # including it exposes the CATEGORY_* constants to the processors.
  include Provider::TradeRepublicTimelineEvent

  TRANSFER_EVENT_TYPES = %w[
    PAYMENT_INBOUND PAYMENT_OUTBOUND INCOMING_TRANSFER OUTGOING_TRANSFER
    INCOMING_TRANSFER_DELEGATION OUTGOING_TRANSFER_DELEGATION
    PAYMENT_INBOUND_SEPA_DIRECT_DEBIT PAYMENT_INBOUND_APPLE_PAY PAYMENT_INBOUND_GOOGLE_PAY
    PAYMENT_INBOUND_CREDIT_CARD
  ].freeze

  # Moves cash from the primary cash account into the PEA. Both accounts
  # book it: an outflow on the primary side, a contribution on the PEA.
  PEA_TRANSFER_EVENT_TYPES = %w[PEA_DEPOSIT_DEBIT].freeze

  class << self
    # Portfolio is the full timeline; cash is a filtered subset. Prefer portfolio
    # rows, then append cash-only events, deduped by event id.
    def unique_timeline_events(portfolio_events, cash_events = [])
      seen = {}
      result = []

      (Array(portfolio_events) + Array(cash_events)).each do |event|
        next unless event.is_a?(Hash)

        key = timeline_event_key(event)
        next if seen[key]

        seen[key] = true
        result << event
      end

      result
    end

    def timeline_event_key(event)
      event = event.with_indifferent_access
      return event[:id].to_s if event[:id].present?

      [ event[:timestamp], event[:eventType], event[:title], event[:subtitle] ].map(&:to_s).join("|")
    end
  end

  private

    def classify_timeline_event(event)
      Provider::TradeRepublicTimelineEvent.classify(event)
    end

    def importable_timeline_event?(event)
      Provider::TradeRepublicTimelineEvent.importable?(event)
    end

    def lifecycle_blocks_import?(event)
      Provider::TradeRepublicTimelineEvent.lifecycle_blocks_import?(event)
    end

    def explicit_lifecycle_block?(event)
      Provider::TradeRepublicTimelineEvent.explicit_lifecycle_block?(event)
    end

    def non_importable_reason(event)
      Provider::TradeRepublicTimelineEvent.non_importable_reason(event)
    end

    def parse_decimal(value)
      return nil if value.nil?

      normalized = value.is_a?(String) ? value.strip : value.to_s
      return nil if normalized.blank?

      BigDecimal(normalized)
    rescue ArgumentError
      nil
    end

    def parse_date(value)
      return nil if value.blank?

      case value
      when DateTime, Time, ActiveSupport::TimeWithZone
        value.to_date
      when Date
        value
      else
        Time.zone.parse(value.to_s)&.to_date || Date.parse(value.to_s)
      end
    rescue ArgumentError, TypeError
      nil
    end

    # Trade Republic exchange slugs → ISO MICs.
    EXCHANGE_SLUG_TO_MIC = {
      "XETR" => "XETR",
      "TDG" => "TGAT",
      "LSX" => "XHAM"
    }.freeze
    OFFLINE_ISIN_REASON = "trade_republic_isin"

    # Trade Republic lists crypto under pseudo-ISINs that embed the coin
    # symbol: XF000BTC0017 is Bitcoin, XF000ETH0019 Ether. Digits pad the
    # symbol up to the check digit.
    CRYPTO_ISIN_PATTERN = /\AXF000(?=[A-Z0-9]{7}\z)([A-Z][A-Z0-9]*[A-Z])\d+\z/

    # Resolve (or create) a Security from a Trade Republic position/trade.
    # Crypto maps onto the shared CRYPTO:<SYMBOL> security when a crypto price
    # provider is enabled. Otherwise prefer an exact exchange ticker when the
    # client supplied one, else keep the ISIN as ticker but mark the security
    # offline so market-data importers skip it while snapshot prices still
    # value the holding.
    def resolve_security(isin, name, symbol: nil, exchange_slug: nil)
      return nil if isin.blank?

      crypto_security = resolve_crypto_security(isin, name)
      if crypto_security
        rematch_account_from_isin!(isin, crypto_security)
        return crypto_security
      end

      usable_symbol, mic = exchange_listing_for(isin, symbol: symbol, exchange_slug: exchange_slug)
      if usable_symbol
        security = cached_exchange_security(usable_symbol, mic, name)
        rematch_account_from_isin!(isin, security) if security
        return security if security
      end

      resolve_offline_isin_security(isin, name)
    end

    # Holdings and trades share this path, so both land on the same security.
    # Without the crypto price provider a CRYPTO: security could not be priced
    # at all; the offline ISIN keeps Trade Republic's own snapshot prices, and
    # the rematch moves it over once the provider is enabled.
    def resolve_crypto_security(isin, name)
      symbol = crypto_symbol_for_isin(isin)
      return nil if symbol.blank?
      return nil unless Onchain::SecurityResolver.price_provider_enabled?

      @crypto_securities ||= {}
      @crypto_securities[symbol] ||= Onchain::SecurityResolver.resolve(symbol: symbol, name: name)
    end

    def crypto_symbol_for_isin(isin)
      isin.to_s.strip.upcase[CRYPTO_ISIN_PATTERN, 1]
    end

    # [symbol, mic] when Trade Republic supplied a usable exchange ticker.
    def exchange_listing_for(isin, symbol: nil, exchange_slug: nil)
      position = position_metadata_for(isin)
      symbol = symbol.to_s.presence || position&.dig(:symbol)
      exchange_slug = exchange_slug.to_s.presence || position&.dig(:exchange_slug)
      return nil if Provider::TradeRepublicClient.bond_placeholder_listing?(symbol, exchange_slug)

      mic = mic_for_exchange_slug(exchange_slug)
      usable_symbol = usable_exchange_symbol(symbol, isin)

      [ usable_symbol, mic ] if usable_symbol.present? && mic.present?
    end

    # Pre-resolved by TradeRepublicAccount::SecurityPrefetcher so the provider
    # search runs before Processor opens its transaction.
    def exchange_securities
      @exchange_securities ||= {}
    end

    def cached_exchange_security(symbol, mic, name)
      key = [ symbol, mic ]
      return exchange_securities[key] if exchange_securities[key]

      security = resolve_exchange_security(symbol, mic, name)
      exchange_securities[key] = security if security
      security
    end

    # Timeline trade details contain an ISIN but no exchange symbol. Reuse the
    # metadata fetched for the matching portfolio position so holdings and
    # trades resolve to the same Security.
    def position_metadata_for(isin)
      position = Array(@trade_republic_account&.raw_positions_payload).find do |candidate|
        candidate.is_a?(Hash) && candidate.with_indifferent_access[:isin].to_s == isin.to_s
      end

      position&.with_indifferent_access
    end

    def usable_exchange_symbol(symbol, isin)
      candidate = symbol.to_s.strip.presence
      return nil if candidate.blank?
      return nil if candidate.casecmp?(isin.to_s)

      candidate
    end

    def mic_for_exchange_slug(exchange_slug)
      EXCHANGE_SLUG_TO_MIC[exchange_slug.to_s.strip.upcase].presence
    end

    def resolve_exchange_security(symbol, mic, name)
      price_provider = available_price_provider

      existing = Security.find_by_ticker_and_exchange(
        ticker: symbol,
        exchange_operating_mic: mic
      )
      if existing
        ensure_price_provider!(existing, price_provider)
        return existing
      end

      confirmed = confirm_exchange_security_with_provider(symbol, mic, name, price_provider)
      return confirmed if confirmed

      find_or_create_exchange_security!(
        ticker: symbol,
        exchange_operating_mic: mic,
        name: name,
        price_provider: price_provider
      )
    rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
      existing = Security.find_by_ticker_and_exchange(ticker: symbol, exchange_operating_mic: mic)
      ensure_price_provider!(existing, price_provider) if existing
      existing
    end

    # Exact ticker + MIC only — never fall through to Security::Resolver's
    # fuzzy name search, which can attach the wrong fund.
    def confirm_exchange_security_with_provider(symbol, mic, name, price_provider)
      return nil if price_provider.blank?

      match = Security.search_provider(
        symbol,
        country_code: country_code_for_mic(mic),
        exchange_operating_mic: mic
      ).find { |candidate| provider_ticker_confirms?(candidate.ticker, symbol, candidate.exchange_operating_mic, mic) }

      return nil unless match

      match_mic = match.exchange_operating_mic.presence || mic
      Security.transaction(requires_new: true) do
        security = Security.find_or_initialize_by_ticker_and_exchange(
          ticker: match.ticker,
          exchange_operating_mic: match_mic
        )
        security.name = match.name.presence || name.presence || security.name || match.ticker
        security.country_code = match.country_code.presence || country_code_for_mic(mic)
        security.price_provider = price_provider if security.price_provider.blank?
        security.save!
        security
      end
    rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique => e
      existing = Security.find_by_ticker_and_exchange(ticker: match.ticker, exchange_operating_mic: match_mic)
      if existing
        ensure_price_provider!(existing, price_provider)
        existing
      else
        Rails.logger.warn("TradeRepublicAccount - Provider security confirm failed for #{symbol}/#{mic}: #{e.message}")
        nil
      end
    rescue StandardError => e
      Rails.logger.warn("TradeRepublicAccount - Provider security confirm failed for #{symbol}/#{mic}: #{e.message}")
      nil
    end

    def provider_ticker_confirms?(provider_ticker, symbol, provider_mic, expected_mic)
      return false if provider_ticker.blank?

      canonical_provider = Security.canonical_exchange_operating_mic(provider_mic)
      canonical_expected = Security.canonical_exchange_operating_mic(expected_mic)
      return false if canonical_provider.blank? || canonical_expected.blank?
      return false if canonical_provider != canonical_expected

      ticker = provider_ticker.to_s.upcase
      base = symbol.to_s.upcase
      ticker == base || ticker.start_with?("#{base}.")
    end

    def available_price_provider
      Setting.enabled_securities_providers.find do |provider_key|
        Security.provider_for(provider_key).present?
      end
    end

    def find_or_create_exchange_security!(ticker:, exchange_operating_mic:, name:, price_provider:)
      Security.transaction(requires_new: true) do
        security = Security.find_or_initialize_by_ticker_and_exchange(
          ticker: ticker,
          exchange_operating_mic: exchange_operating_mic
        )
        security.name = name.presence || security.name || ticker
        security.country_code = country_code_for_mic(exchange_operating_mic)
        security.price_provider = price_provider if price_provider.present? && security.price_provider.blank?
        security.save!
        security
      end
    end

    def country_code_for_mic(mic)
      return nil if mic.blank?

      Security::EXCHANGES.dig(mic.to_s.upcase, "country")
    end

    def ensure_price_provider!(security, price_provider)
      attrs = {}
      if price_provider.present? && security.price_provider.blank?
        attrs[:price_provider] = price_provider
      end
      security.update!(attrs) if attrs.any?
    end

    # Securities are shared across families, so an existing ISIN row is reused
    # as-is: its offline state belongs to whichever flow set it.
    def resolve_offline_isin_security(isin, name)
      existing = Security.find_by(ticker: isin)
      return existing if existing

      Security.transaction(requires_new: true) do
        Security.new(
          ticker: isin,
          name: name.presence || isin,
          offline: true,
          offline_reason: OFFLINE_ISIN_REASON
        ).tap(&:save!)
      end
    rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
      Security.find_by(ticker: isin)
    end

    # Securities are global. When an account previously stored the ISIN as the
    # ticker, move only this account's holdings and trades onto the resolved
    # exchange security instead of rewriting the shared ISIN row.
    #
    # Holdings use a unique index on (account_id, security_id, date, currency).
    # Blind update_all can raise RecordNotUnique when today's exchange holding
    # already exists (e.g. HoldingsProcessor imported it before Activities
    # rematch), which aborts the outer Processor transaction. Move row-by-row
    # and drop the stale ISIN duplicate on collision.
    def rematch_account_from_isin!(isin, to_security)
      return unless account.present? && to_security.present?

      @rematched_isins ||= Set.new
      return unless @rematched_isins.add?([ isin.to_s, to_security.id ])

      from_security = Security.find_by(ticker: isin)
      return unless from_security
      return if from_security.id == to_security.id
      return unless account.holdings.where(security_id: from_security.id).exists? ||
        account.trades.where(security_id: from_security.id).exists?

      account.trades.where(security_id: from_security.id).update_all(
        security_id: to_security.id,
        updated_at: Time.current
      )
      rematch_holdings_from_isin!(from_security, to_security)
    end

    def rematch_holdings_from_isin!(from_security, to_security)
      mismatched_dates = move_holdings_to_security!(account.holdings.where(security_id: from_security.id), to_security)
      log_rematch_collisions(
        "ISIN rematch collision kept exchange holding market values",
        mismatched_dates,
        from_security_id: from_security.id,
        to_security_id: to_security.id
      )
    end

    # Holdings are rewritten with update_columns: while trades are split across
    # the ISIN and exchange securities, calculated history can hold negative
    # quantities that fail validation, and the next materialization replaces
    # these rows anyway.
    #
    # `provider_security_id` normally keeps the security the provider first
    # reported, so a user can reset a remapped holding. `adopt_provider_security`
    # replaces it when that original security was itself wrong.
    #
    # Returns the dates where both rows existed with different values.
    def move_holdings_to_security!(holdings, to_security, adopt_provider_security: false)
      existing_keys = account.holdings
        .where(security_id: to_security.id)
        .pluck(:date, :currency)
        .to_set
      mismatched_dates = []

      holdings.find_each do |holding|
        key = [ holding.date, holding.currency ]
        if existing_keys.include?(key)
          existing = account.holdings.find_by!(
            security_id: to_security.id,
            date: holding.date,
            currency: holding.currency
          )
          # Both rows are the same position after the rematch (live holding
          # from HoldingsProcessor vs stale row). Keep the live market
          # qty/amount/price — summing would double-count. Merge provider
          # tracking and cost basis from the stale row when the live row is
          # missing them.
          attrs = {}
          attrs[:external_id] = holding.external_id if existing.external_id.blank? && holding.external_id.present?
          if existing.provider_security_id.blank? && !adopt_provider_security
            attrs[:provider_security_id] = holding.provider_security_id.presence || holding.security_id
          end
          attrs[:account_provider_id] = holding.account_provider_id if existing.account_provider_id.blank? && holding.account_provider_id.present?
          if existing.cost_basis.blank? && holding.cost_basis.present?
            attrs[:cost_basis] = holding.cost_basis
            attrs[:cost_basis_source] = holding.cost_basis_source
            attrs[:cost_basis_locked] = holding.cost_basis_locked
            attrs[:cost_basis_carried] = holding.cost_basis_carried
            attrs[:cost_basis_locked_qty] = holding.cost_basis_locked_qty
            attrs[:cost_basis_locked_unit_cost] = holding.cost_basis_locked_unit_cost
            attrs[:cost_basis_locked_at] = holding.cost_basis_locked_at
          end

          mismatched_dates << holding.date if existing.qty != holding.qty || existing.amount != holding.amount

          holding.destroy!
          existing.update_columns(attrs.merge(updated_at: Time.current)) if attrs.any?
        else
          provider_security_id = adopt_provider_security ? to_security.id : holding.provider_security_id.presence || holding.security_id
          holding.update_columns(
            security_id: to_security.id,
            provider_security_id: provider_security_id,
            updated_at: Time.current
          )
          existing_keys << key
        end
      end

      mismatched_dates
    end

    def log_rematch_collisions(message, mismatched_dates, **metadata)
      return if mismatched_dates.empty?

      DebugLogEntry.capture(
        category: "sync",
        level: "info",
        message: message,
        source: "trade_republic",
        family: account.family,
        provider_key: "trade_republic",
        account: account,
        metadata: metadata.merge(
          collision_count: mismatched_dates.size,
          first_date: mismatched_dates.min,
          last_date: mismatched_dates.max
        )
      )
    end
end
