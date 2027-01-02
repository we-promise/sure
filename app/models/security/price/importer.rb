class Security::Price::Importer
  MissingSecurityPriceError = Class.new(StandardError)
  MissingStartPriceError    = Class.new(StandardError)
  INVALID_CURRENCY_ERROR   = "Provider returned prices with invalid currency".freeze

  PROVISIONAL_LOOKBACK_DAYS = 7
  # How far back the carried-forward tail (see refetchable_dates) is asked for
  # again. It bounds a security the provider has stopped quoting, whose tail
  # grows every day. PROVISIONAL_LOOKBACK_DAYS would not do: every tail row
  # that recent is already provisional.
  CARRIED_FORWARD_REFETCH_DAYS = 30

  attr_reader :provider_error

  def initialize(security:, security_provider:, start_date:, end_date:, clear_cache: false)
    @security          = security
    @security_provider = security_provider
    @start_date        = start_date
    @end_date          = normalize_end_date(end_date)
    @clear_cache       = clear_cache
  end

  # Constructs a daily series of prices for a single security over the date range.
  # Returns the number of rows upserted.
  def import_provider_prices
    if !clear_cache && all_prices_exist?
      Rails.logger.info("No new prices to sync for #{security.ticker} between #{start_date} and #{end_date}, skipping")
      return 0
    end

    if provider_prices.empty? && @invalid_currency_dates.blank?
      Rails.logger.warn("Could not fetch prices for #{security.ticker} between #{start_date} and #{end_date} because provider returned no prices")
      return 0
    end

    # Fetch outside the lock; serialize only the shared price recovery transition.
    Security.transaction(requires_new: true) do
      security.lock!
      @db_prices = nil
      @refetchable_dates = nil
      @currency_retry_dates = nil
      @legacy_invalid_currency_dates = nil
      @clamped_start_date = nil
      @fill_start_date = nil
      persist_provider_prices
    end
  end

  private
    attr_reader :security, :security_provider, :start_date, :end_date, :clear_cache

    # Re-read shared quotes under the security lock and commit recovery atomically.
    def persist_provider_prices
      prev_price_value = start_price_value
      prev_currency = prev_price_currency || db_price_currency || "USD"

      # Fallback for holdings that predate the asset's listing on the provider
      # (e.g. a 2018 BTCEUR trade vs. Binance's 2020-01-03 listing date, or a
      # 2023 RDDT trade vs. the 2024-03-21 IPO on Yahoo/Twelve Data). We can't
      # anchor a price on or before start_date, but provider_prices has real
      # data later in the range — advance fill_start_date to the earliest
      # available provider date and use that price as the LOCF anchor. Days
      # before that are intentionally left out of the DB (honest gap) rather
      # than backfilled from a future price.
      advanced_first_price_on = nil

      # Filter for valid rows BEFORE picking the earliest — otherwise a
      # single listing-day / halt-day row with a nil or zero price would
      # cause us to fall through to the MissingStartPriceError bail even
      # when plenty of valid prices exist later in the window.
      earliest_provider_price = provider_prices.values
        .select { |p| p.price.present? && p.price.to_f > 0 }
        .min_by(&:date)

      if prev_price_value.blank?
        if earliest_provider_price
          Rails.logger.info(
            "#{security.ticker}: no provider price on or before #{start_date}; " \
            "advancing gapfill start to earliest valid provider date #{earliest_provider_price.date}"
          )
          prev_price_value        = earliest_provider_price.price
          prev_currency           = Security::Price.normalized_currency(earliest_provider_price.currency)
          @fill_start_date        = earliest_provider_price.date
          advanced_first_price_on = earliest_provider_price.date
        end
      end

      unless prev_price_value.present?
        Rails.logger.error("Could not find a start price for #{security.ticker} on or before #{fill_start_date}")

        Sentry.capture_exception(MissingStartPriceError.new("Could not determine start price for ticker")) do |scope|
          scope.set_tags(security_id: security.id)
          scope.set_context("security", {
            id: security.id,
            start_date: fill_start_date
          })
        end

        return 0
      end

      gapfilled_prices = fill_start_date.upto(end_date).map do |date|
        db_price             = db_prices[date]
        db_price_value       = db_price&.price
        provider_price       = provider_prices[date]
        provider_price_value = provider_price&.price
        provider_currency    = Security::Price.normalized_currency(provider_price&.currency)

        has_provider_price = provider_price_value.present? && provider_price_value.to_f > 0
        has_db_price = db_price_value.present? && db_price_value.to_f > 0
        is_provisional = db_price&.provisional || db_price&.currency_retry_generated

        # Choose price and currency from the same source to avoid mismatches
        # A cache clear replaces only the stored prices the provider covers;
        # stored history before its first price is kept.
        replace_db_price = clear_cache && earliest_provider_price.present? && date >= earliest_provider_price.date

        replace_db_price = false if @invalid_currency_dates.include?(date)
        preserve_authoritative = has_db_price && !replace_db_price && !is_provisional && !db_price.carried_forward
        chosen_price, chosen_currency = if preserve_authoritative
          [ db_price_value, db_price.currency ]
        else
          # Recompute carried-forward rows so they follow a corrected quote.
          [ provider_price_value, provider_currency ]
        end

        # Gap-fill using LOCF (last observation carried forward)
        # Treat nil or zero prices as invalid and use previous price/currency
        used_locf = false
        if chosen_price.nil? || chosen_price.to_f <= 0
          chosen_price = prev_price_value
          chosen_currency = prev_currency
          used_locf = true
        end
        prev_price_value = chosen_price
        prev_currency = chosen_currency || prev_currency

        provisional = determine_provisional_status(
          date: date,
          has_provider_price: has_provider_price,
          used_locf: used_locf,
          existing_provisional: db_price&.provisional
        )

        retry_required = !has_provider_price &&
          (@invalid_currency_dates.include?(date) ||
           legacy_invalid_currency_dates.include?(date) || db_price&.currency_retry_required == true)

        {
          security_id: security.id,
          date:        date,
          price:       chosen_price,
          currency:    chosen_currency || "USD",
          provisional: provisional,
          carried_forward: used_locf,
          currency_retry_required: retry_required,
          currency_retry_generated: retry_required && !preserve_authoritative
        }
      end

      result = upsert_rows(gapfilled_prices)
      remove_recovered_fallbacks(gapfilled_prices)

      if advanced_first_price_on.present? && invalid_currency_price_on_or_before?(advanced_first_price_on)
        security.update_columns(first_provider_price_on: nil, first_provider_price_source: nil) if provider_first_price_on.present?
        return result
      end

      # Persist the advanced start date so subsequent syncs can clamp
      # expected_count and short-circuit via all_prices_exist? instead of
      # re-iterating the full (start_date..end_date) range every time.
      #
      # Update when the column is currently blank, OR when we've discovered
      # an EARLIER date than the stored one — the latter covers the
      # clear_cache-driven case where a provider has extended its backward
      # coverage (e.g. Binance backfilling older BTCEUR history) and we
      # want subsequent syncs to reflect the new earlier clamp. We never
      # move the column forward from a previously-discovered earlier value,
      # since that would silently hide older rows already in the DB.
      #
      # The date is stored with the provider that found it. A date another
      # provider found (Yahoo standing in before a key was added) is replaced
      # only by a fetch that reaches back to it, as the clearing below requires.
      if advanced_first_price_on.present? &&
         (provider_first_price_on.blank? || advanced_first_price_on < provider_first_price_on) &&
         (!first_price_from_another_provider? ||
          (provider_fetch_start_date <= start_date && start_date <= security.first_provider_price_on))
        security.update_columns(first_provider_price_on: advanced_first_price_on,
                                first_provider_price_source: provider_key)
      elsif advanced_first_price_on.nil? && fill_start_date <= start_date && first_price_from_another_provider? &&
            start_date <= security.first_provider_price_on
        # This provider anchored a price at the requested start, on or before
        # the date another provider found, so the history no longer starts
        # there. A fill that starts later (capped history, an incremental sync,
        # or a refresh of recent prices) leaves the earlier gap as it was, so
        # the date still describes it.
        security.update_columns(first_provider_price_on: nil, first_provider_price_source: nil)
      end

      result
    end

    def remove_recovered_fallbacks(gapfilled_prices)
      recovered_quotes = gapfilled_prices.filter_map do |row|
        price = provider_prices[row[:date]]
        row if price&.price.present? && price.price.to_f > 0 &&
          row[:price] == price.price && row[:currency] == Security::Price.normalized_currency(price.currency)
      end
      recovered_quotes.group_by { |row| row[:currency] }.each do |currency, rows|
        # A replacement quote may use another currency. Remove only generated
        # retry fallbacks so they cannot compete with the recovered quote.
        Security::Price.requiring_currency_retry.where(currency_retry_generated: true).where(security: security, date: rows.map { |row| row[:date] })
          .where.not(currency: currency).delete_all
      end
    end

    def provider_key
      security_provider.class.name.demodulize.underscore
    end

    # The security's first provider price date, if this provider found it.
    # A date with no source predates the column and is trusted as before.
    def provider_first_price_on
      source = security.first_provider_price_source
      security.first_provider_price_on if source.blank? || source == provider_key
    end

    def first_price_from_another_provider?
      security.first_provider_price_on.present? &&
        security.first_provider_price_source.present? &&
        security.first_provider_price_source != provider_key
    end

    # The start date sent to the provider API, clamped to the provider's max
    # lookback window when applicable. Computed independently of provider_prices
    # so fill_start_date can reference it without relying on method call order.
    def provider_fetch_start_date
      @provider_fetch_start_date ||= begin
        base = effective_start_date - PROVISIONAL_LOOKBACK_DAYS.days
        max_days = security_provider.respond_to?(:max_history_days) ? security_provider.max_history_days : nil

        if max_days && (end_date - base).to_i > max_days
          clamped = end_date - max_days.days
          Rails.logger.info(
            "#{security_provider.class.name} max history is #{max_days} days; " \
            "clamping #{security.ticker} start_date from #{base} to #{clamped}"
          )
          clamped
        else
          base
        end
      end
    end

    # Normalize accepted quotes and track rejected dates within the provider fetch window.
    def provider_prices
      @provider_prices ||= begin
        response = security_provider.fetch_security_prices(
          symbol: security.ticker,
          exchange_operating_mic: security.exchange_operating_mic,
          start_date: provider_fetch_start_date,
          end_date: end_date
        )

        if response.success?
          Security.clear_plan_restriction(security.id, provider: security_provider.class.name.demodulize)
          valid_prices, invalid_prices = response.data.partition do |price|
            Security::Price.normalized_currency(price.currency).present?
          end
          @invalid_currency_dates = invalid_prices.filter_map(&:date).to_set

          if invalid_prices.any?
            if @invalid_currency_dates.any? { |date| date.between?(start_date, end_date) }
              @provider_error = INVALID_CURRENCY_ERROR
            end
            DebugLogEntry.capture(
              category: "security_price_fetch",
              level: "warn",
              message: "Ignored provider prices with invalid currency",
              source: self.class.name,
              provider: security_provider,
              metadata: {
                security_id: security.id,
                ticker: security.ticker,
                count: invalid_prices.size,
                dates: invalid_prices.map(&:date).first(10),
                currencies: invalid_prices.map(&:currency).uniq
              }
            )
          end

          valid_prices.index_by(&:date)
        else
          error_message = response.error.message
          Rails.logger.warn("#{security_provider.class.name} could not fetch prices for #{security.ticker} between #{provider_fetch_start_date} and #{end_date}. Provider error: #{error_message}")

          if Security.plan_upgrade_required?(error_message, provider: security_provider.class.name.demodulize)
            Security.record_plan_restriction(
              security_id: security.id,
              error_message: error_message,
              provider: security_provider.class.name.demodulize
            )
          end

          DebugLogEntry.capture(
            category: "security_price_fetch",
            level: "warn",
            message: "Could not fetch prices for ticker",
            source: self.class.name,
            provider: security_provider,
            metadata: {
              security_id: security.id,
              ticker: security.ticker,
              start_date: start_date,
              end_date: end_date,
              provider_error: error_message
            }
          )

          @provider_error = error_message
          {}
        end
      end
    end

    # Load recognized-currency prices so legacy malformed rows cannot anchor gap filling.
    def db_prices
      @db_prices ||= Security::Price.with_known_currency.where(security_id: security.id, date: start_date..end_date)
                                    .order(:date, currency_retry_generated: :desc)
                                    .to_a
                                    .index_by(&:date)
    end

    # Require usable prices and no unresolved currency retries across the requested range.
    def all_prices_exist?
      return false if currency_retry_dates.any?
      return false if refetchable_dates.any?

      # Count only prices in the clamped range so pre-listing / pre-IPO gaps
      # don't perpetually trip the "expected_count mismatch" re-sync. Query
      # directly rather than via db_prices (which stays at the full range to
      # preserve any user-entered rows pre-listing).
      persisted_count = Security::Price.with_known_currency
        .where(security_id: security.id, date: clamped_start_date..end_date)
        .distinct.count(:date)

      persisted_count == expected_count
    end

    # Explicit retries and unrecovered legacy currencies can predate the listing boundary.
    # Reuse these dates for both cache and fetch decisions.
    def currency_retry_dates
      @currency_retry_dates ||= Security::Price.requiring_currency_retry
        .where(security: security, date: start_date..end_date).distinct.pluck(:date).to_set | legacy_invalid_currency_dates
    end

    # The stored dates the provider is asked for again: provisional prices from
    # the last PROVISIONAL_LOOKBACK_DAYS, and the carried-forward tail -- the
    # carried prices after the security's last real quote, from the last
    # CARRIED_FORWARD_REFETCH_DAYS. A carried price with a real quote after it
    # is settled (a weekend, a holiday or a day without trades, whichever days
    # the market keeps) and is not asked for again.
    def refetchable_dates
      @refetchable_dates ||= begin
        last_quote_on = Security::Price.with_known_currency.where(security_id: security.id, carried_forward: false).where("price > 0").maximum(:date)
        tail_from = [ last_quote_on&.next_day, CARRIED_FORWARD_REFETCH_DAYS.days.ago.to_date ].compact.max

        Security::Price.with_known_currency
          .where(security_id: security.id, date: start_date..end_date)
          .where("(provisional AND date >= :lookback) OR (carried_forward AND date >= :tail_from)",
                 lookback: PROVISIONAL_LOOKBACK_DAYS.days.ago.to_date, tail_from: tail_from)
          .pluck(:date)
          .to_set
      end
    end

    def expected_count
      (clamped_start_date..end_date).count
    end

    # Effective start date after clamping to the security's known first
    # provider-available price date. Unlike start_date, this shrinks when the
    # provider's history (e.g. Binance BTCEUR listed 2020-01-03, RDDT IPO
    # 2024-03-21) begins after the user's original start_date. Falls through
    # to start_date for any security that has never tripped the fallback.
    def clamped_start_date
      @clamped_start_date ||= begin
        listed = provider_first_price_on
        listed.present? && listed > start_date ? listed : start_date
      end
    end

    # Skip over ranges that already exist unless clearing cache
    # Also includes dates with refetchable provisional or carried-forward prices.
    #
    # Iterates from clamped_start_date (not start_date) so pre-listing /
    # pre-IPO gaps don't perpetually trip "first missing date = start_date"
    # and cause every incremental sync to re-fetch + re-upsert the full
    # post-listing range. clear_cache bypasses the clamp so a user-triggered
    # refresh can rediscover earlier provider history. Explicit currency retries
    # are eligible even before the listing boundary; ordinary gaps are not.
    def effective_start_date
      return start_date if clear_cache

      missing_date = (clamped_start_date..end_date).detect do |d|
        !db_prices.key?(d) || refetchable_dates.include?(d)
      end || end_date

      [ missing_date, currency_retry_dates.min ].compact.min
    end

    # The date the gap-fill loop starts from. When the provider's history was
    # clamped (e.g. Alpha Vantage 140 days), we start from the clamped window
    # instead of the original effective_start_date to avoid writing hundreds of
    # LOCF-filled prices for dates the provider can't actually serve.
    def fill_start_date
      @fill_start_date ||= [ provider_fetch_start_date, effective_start_date ].max
    end

    # Choose a recognized provider or stored quote as the carry-forward anchor.
    def start_price_value
      # When processing full range (first sync), use original behavior
      if fill_start_date == start_date
        provider_date, provider_price = provider_prices.select { |date, _| date <= start_date }
                                                       .max_by { |date, _| date }
        provider_price_value = provider_price&.price
        db_price_value = db_prices[start_date]&.price

        if provider_price_value.present? && provider_price_value.to_f > 0
          return stored_quote_anchor(start_date, provider_date) || provider_price_value
        end
        return db_price_value if db_price_value.present? && db_price_value.to_f > 0
        return nil
      end

      # For partial range or clamped range, use the most recent data before fill_start_date
      cutoff_date = fill_start_date
      currency = prev_price_currency || db_price_currency

      # First try provider prices (most recent before cutoff)
      provider_date, provider_price = provider_prices
        .select { |date, _| date < cutoff_date }
        .max_by { |date, _| date }
      provider_price_value = provider_price&.price

      if provider_price_value.present? && provider_price_value.to_f > 0
        return stored_quote_anchor(cutoff_date, provider_date) || provider_price_value
      end

      # Fall back to the most recent real DB price before cutoff, or the most
      # recent carried-forward one when there is no real one. Without any, the
      # caller would take the stored history for pre-listing and advance
      # first_provider_price_on past it.
      Security::Price.with_known_currency
        .where(security_id: security.id)
        .where("date < ?", cutoff_date)
        .where("price > 0")
        .then { |q| currency.present? ? q.in_currency(currency) : q }
        .order(carried_forward: :asc, date: :desc)
        .limit(1)
        .pick(:price)
    end

    # A refetched carried row repeats the stored real quote before it, which
    # the fill keeps over the provider's (user edits), so the tail anchors on
    # that quote unless the provider has a later close. Every
    # provisional row is carried forward.
    def stored_quote_anchor(date, provider_date)
      return unless db_prices[date]&.carried_forward

      currency = prev_price_currency || db_price_currency
      stored_quote = Security::Price.with_known_currency
        .where(security_id: security.id, carried_forward: false)
        .where("date < ? AND price > 0", date)
        .then { |q| currency.present? ? q.in_currency(currency) : q }
        .order(date: :desc)
        .first
      stored_quote.price if stored_quote && stored_quote.date >= provider_date
    end

    def determine_provisional_status(date:, has_provider_price:, used_locf:, existing_provisional:)
      # Provider returned real price => NOT provisional
      return false if has_provider_price

      # Gap-filled (LOCF) => provisional if recent (including weekends)
      # Weekend prices inherit uncertainty from Friday and get fixed via cascade
      # when the next weekday sync fetches correct Friday price
      if used_locf
        is_recent = date >= PROVISIONAL_LOOKBACK_DAYS.days.ago.to_date
        return is_recent
      end

      # Otherwise preserve existing status
      existing_provisional || false
    end

    def upsert_rows(rows)
      batch_size         = 200
      total_upsert_count = 0
      now = Time.current

      rows_with_timestamps = rows.map { |row| row.merge(updated_at: now) }

      rows_with_timestamps.each_slice(batch_size) do |batch|
        ids = Security::Price.upsert_all(
          batch,
          unique_by: %i[security_id date currency],
          returning: [ "id" ]
        )
        total_upsert_count += ids.count
      end

      total_upsert_count
    end

    # Return a recognized currency from the persisted prices used by this import.
    def db_price_currency
      Security::Price.normalized_currency(db_prices.values.first&.currency)
    end

    # Use the first accepted provider quote currency as the gap-fill anchor.
    def prev_price_currency
      @prev_price_currency ||= Security::Price.normalized_currency(provider_prices.values.first&.currency)
    end

    # An invalid earlier quote is not evidence that the instrument was unlisted.
    # Keep retrying that date instead of clamping future syncs past it.
    def invalid_currency_price_on_or_before?(date)
      return true if @invalid_currency_dates.any? { |invalid_date| invalid_date <= date }

      Security::Price.with_unknown_currency
                     .where(security_id: security.id, date: [ provider_fetch_start_date, start_date ].min..date)
                     .exists?
    end

    # Keep malformed legacy dates retryable until a real quote has replaced their fallback.
    def legacy_invalid_currency_dates
      @legacy_invalid_currency_dates ||= Security::Price.with_unrecovered_currency
        .where(security: security, date: start_date..end_date).pluck(:date).to_set
    end

    # Clamp to today (EST) so we never call our price API for a future date (our API is in EST/EDT timezone)
    def normalize_end_date(requested_end_date)
      today_est = Date.current.in_time_zone("America/New_York").to_date
      [ requested_end_date, today_est ].min
    end
end
