class Security::Resolver
  def initialize(symbol, exchange_operating_mic: nil, country_code: nil, price_provider: nil)
    @symbol = validate_symbol!(symbol)
    @exchange_operating_mic = Security.canonical_exchange_operating_mic(exchange_operating_mic)
    @country_code = country_code
    @price_provider = validated_price_provider(price_provider)
  end

  # Attempts several paths to resolve a security:
  # 1. Exact match in DB
  # 2. Search provider for an exact match
  # 3. Search provider for close match, ranked by relevance
  # 4. Create offline security if no match is found in either DB or provider
  def resolve
    return nil if symbol.blank?

    exact_match_from_db ||
      exact_match_from_provider ||
      close_match_from_provider ||
      db_match_held_for_retry ||
      offline_security(reason: provider_search_technical_failure? ? "resolution_pending" : nil)
  end

  # True when at least one enabled provider's search request errored/timed
  # out rather than answering with zero results. Only meaningful after
  # provider_search_result has run (close_match_from_provider always calls
  # it before resolve reaches the offline_security fallback).
  def provider_search_technical_failure?
    provider_search_technical_failure_keys.any?
  end

  private
    attr_reader :symbol, :exchange_operating_mic, :country_code, :price_provider

    def validate_symbol!(symbol)
      raise ArgumentError, "Symbol is required and cannot be blank" if symbol.blank?
      symbol.strip.upcase
    end

    # Only accept price_provider values that are known and currently enabled.
    # Prevents tampered combobox values from persisting invalid provider names.
    def validated_price_provider(value)
      return nil if value.blank?
      return nil unless Security.valid_price_providers.include?(value.to_s)
      return nil unless Setting.enabled_securities_providers.include?(value.to_s)
      value.to_s
    end

    # reason: nil means "provider search ran successfully and genuinely found
    # no match" — the pre-existing, generic offline fallback. A non-nil reason
    # (currently only "resolution_pending", see provider_search_technical_failure?)
    # means the search itself failed technically (rate limit/timeout/error),
    # so we don't yet know whether the security exists — a future retry
    # (e.g. the next daily import run) should attempt resolution again rather
    # than treating this as a confirmed non-match.
    def offline_security(reason: nil)
      security = Security.find_or_initialize_by_ticker_and_exchange(
        ticker: symbol,
        exchange_operating_mic: exchange_operating_mic
      )

      # The same listing, online under another country than the caller's. A
      # search that missed it is no reason to stop its prices for everyone.
      return use_db_match(security) if security.persisted? && !security.offline?

      security.offline = true # This tells us that we shouldn't try to fetch prices later
      # The caller's country is the family's, a search hint rather than the
      # listing, so it never replaces a country the row already trusts.
      security.assign_country(country_code, source: "user_hint") unless trusted_country?(security)
      # Don't clobber a more specific existing reason (e.g. "provider_disabled",
      # "health_check_failed") with "resolution_pending" — only write a new
      # reason when the record doesn't already have a more specific one.
      # A successful search without a match settles an earlier
      # "resolution_pending", so later resolves use the DB fast path again.
      if reason.present?
        security.offline_reason = reason if security.offline_reason.blank?
      elsif security.offline_reason == "resolution_pending"
        security.offline_reason = nil
      end

      security.save!

      if reason == "resolution_pending"
        DebugLogEntry.capture(
          category: "security_resolution",
          level: "warn",
          message: "Could not resolve security: provider search failed technically (not a confirmed no-match)",
          source: self.class.name,
          provider_key: provider_search_technical_failure_keys.first,
          metadata: {
            security_id: security.id,
            ticker: symbol,
            exchange_operating_mic: exchange_operating_mic,
            country_code: country_code,
            failed_providers: provider_search_technical_failure_keys
          }
        )
      end

      security
    end

    def exact_match_from_db
      security = Security.find_by_ticker_and_exchange(
        ticker: symbol,
        exchange_operating_mic: exchange_operating_mic,
        country_code: country_code.presence
      )

      return nil unless security

      # Without an exchange, the lookup above returns whichever row for the
      # ticker sorts first. While a placeholder exists, retry the provider so
      # a successful search can fold it into the listed row, and fall back to
      # the listed row if the search fails or finds nothing.
      if exchange_operating_mic.blank? && (placeholder = pending_placeholder_for(symbol))
        @db_match_held_for_retry = resolution_pending?(security) ? listed_row_besides(placeholder) : security
        return nil
      end

      # A "resolution_pending" record means the last provider search failed
      # technically (rate limit/timeout), not that the security is a
      # confirmed no-match. Skip the DB fast path so this resolution attempt
      # actually retries the provider instead of returning the same stale
      # offline record forever.
      return nil if resolution_pending?(security)

      use_db_match(security)
    end

    def listed_row_besides(placeholder)
      scope = Security.where("UPPER(ticker) = ?", symbol).where.not(id: placeholder.id).order(:id)
      scope = scope.where(country_code: country_code) if country_code.present?
      scope.detect { |security| !resolution_pending?(security) }
    end

    def db_match_held_for_retry
      use_db_match(@db_match_held_for_retry) if @db_match_held_for_retry
    end

    def use_db_match(security)
      # When the caller provides an explicit provider (e.g. user selected from
      # search results), honor that choice. Automated syncs (Plaid, SimpleFIN)
      # pass price_provider: nil and will not overwrite.
      if price_provider.present? && security.price_provider != price_provider
        security.update!(price_provider: price_provider)
      end

      reactivate_if_provider_available!(security)

      security
    end

    # If provided a ticker + exchange, we can find exact matches. The exchange already says which
    # listing is meant, so the family's country doesn't filter here: a US family can pick NESN.SW.
    def exact_match_from_provider
      # Without an exchange, we can never know if we have an exact match
      return nil unless exchange_operating_mic.present?

      match = provider_search_result.find do |s|
        ticker_matches = s.ticker&.upcase.to_s == symbol || yahoo_symbol_for?(s)
        exchange_matches = exchange_operating_mics_equivalent?(
          s.exchange_operating_mic,
          exchange_operating_mic
        )

        ticker_matches && exchange_matches && !yahoo_symbol_for_other_pick?(s)
      end

      return nil unless match

      find_or_create_provider_match!(match)
    end

    def close_match_from_provider
      filtered_candidates = provider_search_result

      # If a country code is specified, we MUST find a match with the same code
      # — but nil candidate country is treated as a wildcard (e.g. crypto from
      # Binance, which isn't tied to a jurisdiction). A ticker typed with Yahoo's
      # exchange suffix names a listing, so it is kept whatever its country.
      if country_code.present?
        filtered_candidates = filtered_candidates.select { |s| country_matches?(s.country_code) || yahoo_symbol_for?(s) }
      end

      # 1. Prefer exact ticker matches (MSTR before MSTRX when searching for "MSTR")
      # 2. Prefer exact exchange_operating_mic matches (if one was provided)
      # 3. Rank by country relevance (lower index in the list is more relevant)
      # 4. Rank by exchange_operating_mic relevance (lower index in the list is more relevant)
      sorted_candidates = filtered_candidates.sort_by do |s|
        [
          s.ticker&.upcase.to_s == symbol || yahoo_symbol_for?(s) ? 0 : 1,
          exchange_operating_mic.present? && exchange_operating_mics_equivalent?(s.exchange_operating_mic, exchange_operating_mic) ? 0 : 1,
          sorted_country_codes_by_relevance.index(s.country_code&.upcase.to_s) || sorted_country_codes_by_relevance.length,
          sorted_exchange_operating_mics_by_relevance.index(Security.canonical_exchange_operating_mic(s.exchange_operating_mic)) || sorted_exchange_operating_mics_by_relevance.length
        ]
      end

      match = sorted_candidates.first

      return nil unless match
      # The row held back from the DB fast path is an exact ticker match;
      # a search that only offers other tickers does not replace it.
      return nil if @db_match_held_for_retry && match.ticker&.upcase.to_s != symbol
      # The listing the user picked, in a form the picked provider can't price.
      # A lower-ranked candidate would be another listing, so none is taken.
      return nil if yahoo_symbol_for_other_pick?(match)

      find_or_create_provider_match!(match)
    end

    def find_or_create_provider_match!(match)
      security = Security.find_or_initialize_by_ticker_and_exchange(
        ticker: match.ticker,
        exchange_operating_mic: match.exchange_operating_mic
      )
      security = settle_pending_placeholder(security, match)

      # A result with no country (crypto, or a provider that leaves it out)
      # says nothing about the listing, so the row keeps its own.
      security.assign_country(match.country_code, source: "provider") if match.country_code.present?

      # Backfill the name straight from the search result — it's already
      # available here and doesn't depend on a later, separate
      # fetch_security_info/profile call succeeding. Some providers (e.g.
      # TwelveData on lower plan tiers) gate /profile entirely regardless of
      # symbol, so without this the name would never populate at all. Only
      # fills a blank name — never overwrites an existing (possibly
      # user-edited) one. Deliberately does NOT copy logo_url: that stays
      # sourced from fetch_security_info/Brandfetch so existing coverage for
      # those paths is unaffected.
      security.name = match.name if match.name.present? && security.name.blank?

      # The provider the user picked wins. Without a pick, as in automated
      # syncs, the match's fills only a blank one: everyone holding the security
      # is priced from it. One that is turned off is kept too, so turning it on
      # again brings the prices back.
      security.price_provider = price_provider || security.price_provider.presence || match.price_provider.presence

      security.save!

      reactivate_if_provider_available!(security)

      security
    end

    def trusted_country?(security)
      security.country_code.present? && !security.country_hint?
    end

    # A search that fails technically for a ticker without an exchange leaves
    # a blank-MIC "resolution_pending" placeholder. Once an exchange-less
    # lookup, the kind that created it, finds the ticker on an exchange, the
    # placeholder is that instrument: it becomes the listed row, or is merged
    # into it after commit when one already exists. Left alone, it would keep
    # receiving holdings whenever a later search failed, splitting one
    # position across two securities. A lookup for an explicit exchange says nothing about
    # which listing the placeholder stood for.
    def settle_pending_placeholder(security, match)
      return security if exchange_operating_mic.present? || security.exchange_operating_mic.blank?

      placeholder = pending_placeholder_for(yahoo_symbol_for?(match) ? symbol : match.ticker)
      return security unless placeholder

      if security.new_record?
        placeholder.ticker = security.ticker
        placeholder.exchange_operating_mic = security.exchange_operating_mic
        placeholder
      else
        SecurityPlaceholderSettlementJob.enqueue(placeholder, security)
        security
      end
    end

    # Whether the symbol that was looked up names this match once Yahoo's exchange
    # suffix is taken into account. Yahoo reports NESN.SW on XSWX; as the keyless
    # substitute it reports NESN. NESN.SW names both, NESN only together with XSWX.
    def yahoo_symbol_for?(match)
      ticker = match.ticker.to_s.upcase
      suffix = yahoo_suffix_for(ticker, Security.canonical_exchange_operating_mic(match.exchange_operating_mic))
      return false if suffix.blank?

      bare_ticker = ticker.delete_suffix(suffix)
      symbol == "#{bare_ticker}#{suffix}" ||
        (symbol == bare_ticker && exchange_operating_mics_equivalent?(match.exchange_operating_mic, exchange_operating_mic))
    end

    # Whether the match is the bare symbol with Yahoo's suffix although the user
    # picked another provider, e.g. NESN.SW for a NESN picked from Twelve Data while
    # its search fails. The pick is saved with the ticker, and only Yahoo knows this one.
    def yahoo_symbol_for_other_pick?(match)
      return false if [ nil, "yahoo_finance", match.price_provider ].include?(price_provider)

      ticker = match.ticker.to_s.upcase
      suffix = yahoo_suffix_for(ticker, Security.canonical_exchange_operating_mic(match.exchange_operating_mic))
      suffix.present? && ticker == "#{symbol}#{suffix}"
    end

    # EXCHANGE_CONFIG doesn't list every exchange. On the others the suffix is
    # read off the ticker (NPN.JO on XJSE), except in the US, where Yahoo adds
    # none and a dot marks a share class (BRK.B).
    def yahoo_suffix_for(ticker, mic)
      suffix = Provider::YahooFinance::EXCHANGE_CONFIG.dig(mic, :yahoo_suffix)
      country = Security::EXCHANGES.dig(mic, "country")
      suffix || (ticker[/\.[A-Z]{1,3}\z/] if country.present? && country != "US")
    end

    def pending_placeholder_for(ticker)
      placeholder = Security.find_by_ticker_and_exchange(ticker: ticker, match_blank_mic: true)
      placeholder if placeholder && resolution_pending?(placeholder)
    end

    def resolution_pending?(security)
      security.offline? && security.offline_reason == "resolution_pending"
    end

    # If a security was marked offline, bring it back online whenever we have
    # a good reason to trust it can now be priced: either its provider was
    # temporarily disabled and is available again ("provider_disabled"), or
    # a provider search just found it again after a prior technical failure
    # ("resolution_pending"), or the caller explicitly passed a price_provider
    # — meaning the user picked this exact security+provider combination from
    # search results, which we trust the same way
    # HoldingsController#remap_security already does unconditionally.
    # Automated syncs (Plaid, SimpleFIN, imports) pass price_provider: nil and
    # won't trigger the explicit-selection path, so a security that went
    # offline for other reasons (e.g. "health_check_failed") stays offline
    # until a human explicitly re-confirms it.
    def reactivate_if_provider_available!(security)
      return unless security.offline?
      return unless price_provider.present? || %w[provider_disabled resolution_pending].include?(security.offline_reason)
      return unless security.price_data_provider.present?

      security.update!(offline: false, offline_reason: nil, failed_fetch_count: 0, failed_fetch_at: nil)
    end

    # Candidate country matches when it equals the resolver's country OR when
    # the provider didn't report a country at all (e.g. crypto from Binance).
    # A nil candidate country is a legitimate "no jurisdiction" signal, not a
    # missing field, so we trust the user's provider + exchange pick.
    def country_matches?(candidate_country)
      return true if candidate_country.blank?
      candidate_country.upcase == country_code.upcase
    end

    def exchange_operating_mics_equivalent?(left, right)
      return false if left.blank? || right.blank?

      Security.canonical_exchange_operating_mic(left) == Security.canonical_exchange_operating_mic(right)
    end

    def provider_search_result
      params = {
        exchange_operating_mic: exchange_operating_mic,
        country_code: country_code
      }.compact_blank

      @provider_search_result ||= Security.search_provider(
        symbol,
        technical_failure: ->(provider) { (@provider_search_technical_failure_keys ||= []) << provider.class.name.demodulize.underscore },
        **params
      )
    end

    def provider_search_technical_failure_keys
      @provider_search_technical_failure_keys || []
    end

    # Non-exhaustive list of common country codes for help in choosing "close" matches
    # User's country (if provided) is prioritized first, then sorted by market cap.
    def sorted_country_codes_by_relevance
      base_order = %w[US CN JP IN GB CA FR DE CH SA TW AU NL SE KR IE ES AE IT HK BR DK SG MX RU IL ID BE TH NO]

      # Prioritize user's country if provided
      if country_code.present?
        user_country = country_code.upcase
        [ user_country ] + (base_order - [ user_country ])
      else
        base_order
      end
    end

    # Non-exhaustive list of common exchange operating MICs for help in choosing "close" matches
    # This is very US-centric since our prices provider and user base is a majority US-based
    def sorted_exchange_operating_mics_by_relevance
      [
        "XNYS",  # New York Stock Exchange
        "XNAS",  # NASDAQ Stock Market
        "XOTC",  # OTC Markets Group (OTC Link)
        "OTCM",  # OTC Markets Group
        "OTCN",  # OTC Bulletin Board
        "OTCI",  # OTC International
        "OPRA",  # Options Price Reporting Authority
        "MEMX",  # Members Exchange
        "IEXA",  # IEX All-Market
        "IEXG",  # IEX Growth Market
        "EDXM",  # Cboe EDGX Exchange (Equities)
        "XCME",  # CME Group (Derivatives)
        "XCBT",  # Chicago Board of Trade
        "XPUS",  # Nasdaq PSX (U.S.)
        "XPSE",  # Nasdaq PHLX (U.S.)
        "XTRD",  # Nasdaq TRF (Trade Reporting Facility)
        "XTXD",  # FINRA TRACE (Trade Reporting)
        "XARC",  # NYSE Arca
        "XBOX",  # BOX Options Exchange
        "XBXO"  # BZX Options (Cboe)
      ]
    end
end
