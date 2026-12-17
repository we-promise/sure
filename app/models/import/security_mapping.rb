class Import::SecurityMapping < Import::Mapping
  # Every security must resolve to a real Security before the import can be
  # published. Auto-matched rows satisfy this immediately; others require an
  # explicit selection, which resolves only to the exact listing chosen.
  validates :mappable, presence: true

  # "TICKER|MIC", where a "|" or "\" inside the ticker is backslash-escaped, so
  # the first unescaped "|" is always the separator.
  KEY_FORMAT = /\A((?:\\.|[^\\|])*)(?:\|(.*))?\z/m

  class << self
    # Mappings are keyed by ticker AND exchange, so the same ticker listed on
    # two exchanges stays two distinct mappings and a user selection applies
    # only to its own (ticker, MIC) rows. Escaping keeps a label that contains
    # "|" from reading back as a ticker and an exchange.
    def key_for(ticker:, exchange_operating_mic:)
      symbol = ticker.to_s.strip.upcase.gsub(/[\\|]/) { |char| "\\#{char}" }
      mic = Security.canonical_exchange_operating_mic(exchange_operating_mic.presence)
      [ symbol, mic ].compact.join("|")
    end

    def mappables_by_key(import)
      rows_by_key = import.rows.filter_map { |row| row.ticker.to_s.strip.present? && row }
        .group_by { |row| key_for(ticker: row.ticker, exchange_operating_mic: row.exchange_operating_mic) }

      # One query for every candidate ticker, grouped once by ticker, rather
      # than a DB round trip or a scan of every candidate per distinct label
      # (imports can carry thousands of rows).
      #
      # Never auto-match an offline security: an earlier import may have
      # created one whose ticker is the full descriptive label, and matching
      # it would preserve the unpriced holding this step exists to fix.
      tickers = rows_by_key.values.map { |rows| rows.first.ticker.to_s.strip.upcase }.uniq
      listings_by_ticker = Security.where("UPPER(ticker) IN (?)", tickers)
        .reject(&:offline?)
        .group_by { |security| security.ticker.to_s.upcase }

      rows_by_key.transform_values do |rows|
        row = rows.first
        listings = listings_by_ticker.fetch(row.ticker.to_s.strip.upcase, [])
        match_security(listings, exchange_operating_mic: row.exchange_operating_mic)
      end
    end

    # Rows per mapping key: one grouped query, each distinct (ticker, MIC)
    # pair normalized once. Keys with no rows count as 0.
    def row_counts_by_key(import)
      import.rows.group(:ticker, :exchange_operating_mic).count
        .each_with_object(Hash.new(0)) do |((ticker, mic), count), counts|
          counts[key_for(ticker: ticker, exchange_operating_mic: mic)] += count
        end
    end

    # Composite-key index of this import's security mappings with their
    # mappables preloaded, so a per-row lookup in import! needs no extra query.
    def index_for(import)
      import.mappings.securities.includes(:mappable).index_by(&:key)
    end

    private
      # listings: the online local securities sharing the row's ticker.
      def match_security(listings, exchange_operating_mic:)
        if exchange_operating_mic.present?
          # The canonical MIC comes first; a row still stored under a legacy
          # alias matches only when no canonical row exists, as in
          # Security.find_by_ticker_and_exchange.
          mics = Security.exchange_operating_mic_lookup_values(exchange_operating_mic).map(&:upcase)
          listings.select { |security| mics.include?(security.exchange_operating_mic.to_s.upcase) }
            .min_by { |security| mics.index(security.exchange_operating_mic.to_s.upcase) }
        elsif listings.size == 1
          # No MIC on the row: auto-match only when there is a single local
          # listing. Multiple listings are ambiguous, so defer to the user.
          listings.first
        end
      end
  end

  # Rendered through a provider-backed searchable combobox rather than a static
  # list, so the view does not iterate selectable_values. The already-selected
  # option (if any) is returned so the control can show current state.
  def selectable_values
    return [] unless mappable.present?

    [ [ display_name, mappable.id ] ]
  end

  # The security's user-facing label: its name, falling back to the ticker.
  # Shared by the view's "matched" label and selectable_values so the fallback
  # lives in one place.
  def display_name
    return nil unless mappable.present?

    mappable.name.presence || mappable.ticker
  end

  # Matched from the local DB with no user selection. The view labels these,
  # since the combobox has no selection of its own to display.
  def auto_matched?
    mappable.present? && value.blank?
  end

  # What the combobox shows for a user's selection, in place of the raw
  # "TICKER|MIC|provider" id stored in value.
  def selected_security_option
    mappable&.to_combobox_option
  end

  def requires_selection?
    true
  end

  # The row ticker component of this mapping's composite key.
  def ticker
    key_parts.first
  end

  # The MIC component of this mapping's composite key (blank when none).
  def exchange_operating_mic
    key_parts.last
  end

  # Human-readable label for the CSV-side column: the ticker, with its exchange
  # when the row carried one (so two listings of the same symbol are told apart).
  def display_key
    return "(unassigned)" if ticker.blank?

    exchange_operating_mic.present? ? "#{ticker} (#{Security.exchange_name_for(exchange_operating_mic)})" : ticker
  end

  # Looked up in counts the import computes once, so rendering a mapping step
  # with many securities doesn't recount the rows for each one.
  def values_count
    import.security_row_counts[key]
  end

  def mappable_class
    Security
  end

  # Securities are user-chosen (or auto-matched), not re-derivable from the CSV
  # text. On a resync (e.g. a row edit), keep an existing selection so editing
  # an unrelated field doesn't wipe the user's mapping; adopt a fresh auto-match
  # only when the user has entered nothing, so a selection that failed to
  # resolve isn't replaced by the match it was meant to override.
  def mappable_for_sync(derived_mappable)
    mappable || (derived_mappable if value.blank?)
  end

  def create_mappable!
    # Already resolved (auto-matched or user-mapped): nothing to do, so
    # publishing makes no provider calls for these.
    return if mappable.present?

    # No-op on a blank value too. An explicit user clear is handled by the
    # controller, which alone knows a blank was deliberately submitted.
    return if value.blank?

    security = selected_security
    update!(mappable: security) if security
  end

  # Apply a user's combobox (or ticker) selection, replacing any existing
  # security. exchange_operating_mic is the exchange picked for a typed
  # ticker listed on several. Returns false, with the reason in errors, when
  # the selection can't be resolved to one listing; the mapping then stays
  # unresolved, which blocks publishing.
  def select!(combobox_value, exchange_operating_mic: nil)
    parsed = Security.parse_combobox_id(combobox_value)
    if exchange_operating_mic.present? && parsed[:exchange_operating_mic].blank?
      combobox_value = [ parsed[:ticker], exchange_operating_mic ].join("|")
    end

    errors.clear
    transaction do
      update_columns(value: combobox_value, mappable_id: nil, mappable_type: nil)
      create_mappable!
    end

    errors.empty?
  end

  # The ticker the user entered, while it has not resolved to a security.
  def entered_ticker
    Security.parse_combobox_id(value)[:ticker] if mappable.blank?
  end

  # Exchanges to choose from when an entered ticker is listed on several
  # and neither the CSV row nor the entry names one.
  def exchange_choices
    return [] if entered_ticker.blank? || exchange_operating_mic.present?
    return [] if Security.parse_combobox_id(value)[:exchange_operating_mic].present?

    listings = local_listings(entered_ticker.strip.upcase)
    return [] unless listings.many?

    listings.filter_map(&:exchange_operating_mic).uniq.map do |mic|
      [ "#{Security.exchange_name_for(mic)} (#{mic})", mic ]
    end
  end

  # Explicitly drop the current selection (used when the user clears the
  # combobox). Skips validation so clearing a now-unresolved mapping doesn't
  # error — presence is enforced at the publish gate.
  def clear_selection!
    update_columns(value: nil, mappable_id: nil, mappable_type: nil)
  end

  private
    # The security for value, resolved to exactly the listing it names. A
    # shared security that already exists is used as is: choosing it never
    # changes its price provider or other data every family relies on. A new
    # one is created only once the chosen provider confirms that exact
    # listing, and with no provider configured, only for an unambiguous
    # ticker. Otherwise nothing is returned and errors say why.
    def selected_security
      parsed = Security.parse_combobox_id(value)
      symbol = parsed[:ticker].to_s.strip.upcase
      return if symbol.blank?

      # A ticker entered without an exchange keeps the CSV row's exchange, so
      # it can't resolve to another listing of the same symbol.
      mic = Security.canonical_exchange_operating_mic(parsed[:exchange_operating_mic].presence || exchange_operating_mic.presence)

      if mic.present?
        local = Security.find_by_ticker_and_exchange(ticker: symbol, exchange_operating_mic: mic)
        return local if local
      else
        listings = local_listings(symbol)
        return listings.first if listings.one?
        return unresolved(:ambiguous_exchange, symbol) if listings.many?
      end

      if Security.providers.any?
        verified_provider_listing(symbol, mic, parsed[:price_provider])
      else
        # Nothing to verify against: the same unpriced security publishing
        # would create for this row.
        Security::Resolver.new(symbol, exchange_operating_mic: mic).resolve
      end
    end

    def local_listings(symbol)
      Security.where("UPPER(ticker) = ?", symbol).order(:exchange_operating_mic, :id).to_a
    end

    # Searches the providers for symbol and accepts only a result with that
    # exact ticker, on the chosen exchange and from the chosen provider when
    # those are known.
    def verified_provider_listing(symbol, mic, price_provider)
      search_failed = false
      results = Security.search_provider(
        symbol,
        exchange_operating_mic: mic,
        technical_failure: ->(_provider) { search_failed = true }
      )

      matches = results.select do |result|
        result.ticker.to_s.upcase == symbol &&
          (mic.blank? || Security.canonical_exchange_operating_mic(result.exchange_operating_mic) == mic) &&
          (price_provider.blank? || result.price_provider == price_provider)
      end

      listing_mics = matches.map { |result| Security.canonical_exchange_operating_mic(result.exchange_operating_mic) }.uniq
      return unresolved(:ambiguous_exchange, symbol) if listing_mics.many?

      match = matches.first
      return unresolved(search_failed ? :provider_unavailable : :not_found, symbol) unless match

      security = Security.find_or_initialize_by_ticker_and_exchange(
        ticker: match.ticker,
        exchange_operating_mic: match.exchange_operating_mic
      )
      return security if security.persisted?

      security.name = match.name
      security.assign_country(match.country_code, source: "provider") if match.country_code.present?
      security.price_provider = match.price_provider
      security.save!
      security
    end

    def unresolved(reason, symbol)
      errors.add(:base, reason, ticker: symbol)
      nil
    end

    def key_parts
      escaped_ticker, mic = key.to_s.match(KEY_FORMAT)&.captures
      [ escaped_ticker.to_s.gsub(/\\(.)/m, '\1'), mic.to_s ]
    end
end
