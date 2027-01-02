module ExchangeRate::Provided
  extend ActiveSupport::Concern

  class_methods do
    def provider(name = provider_name)
      Provider::Registry.for_concept(:exchange_rates).get_provider(name.to_sym)
    end

    # Like provider, but nil instead of an error when an unknown one is set
    def configured_provider
      provider
    rescue Provider::Registry::Error
      nil
    end

    # Name of the backend `provider` uses. The default, Twelve Data, needs an API key;
    # without one, use keyless Frankfurter rather than no provider, which would import
    # no rates at all. Pair metadata and sync diagnostics key on this name, so
    # adding or removing the key is detected like any other provider change.
    def provider_name
      configured = configured_provider_name
      Provider::Registry.for_concept(:exchange_rates).get_provider(configured.to_sym) ? configured : "frankfurter"
    end

    def configured_provider_name
      Setting.exchange_rate_provider_from_env || Setting.exchange_rate_provider.presence || Setting::DEFAULT_EXCHANGE_RATE_PROVIDER
    end

    def fallback_provider?
      provider_name != configured_provider_name
    end

    FALLBACK_DOWN_KEY = "exchange_rate:fallback_frankfurter_down"

    # Maximum number of days to look back for a cached rate before calling the provider.
    NEAREST_RATE_LOOKBACK_DAYS = 5

    # How old a stored rate a page takes while a newer one is queued. A provider
    # can answer with a quote older than the days above (Yahoo searches ten
    # back), and the page would otherwise never read it.
    DEFERRED_RATE_LOOKBACK_DAYS = 10

    # The rate #rate_sql would use, without the provider: the stored rate on
    # or before the date, however old, else the earliest stored one after it.
    # Rates of zero or below are skipped (see #usable_rates). Never calls the
    # provider, so it is safe to use while rendering a page; nil when no
    # usable rate is stored at all.
    def find_stored_rate(from:, to:, date: Date.current)
      rates = block_stored_rates(from, to, date)
      return stored_rate_on_or_around(rates, date) if rates

      any_stored_rates([ from ], to: to, date: date)[from]
    end

    STORED_RATES_ONLY_KEY = :exchange_rate_stored_rates_only
    BLOCK_STORED_RATES_KEY = :exchange_rate_block_stored_rates

    # Inside the block, #find_or_fetch_rate never calls the provider. Past the
    # exact and nearest lookups it answers with #find_stored_rate, the rate the
    # app would show, and nil only when no usable rate is stored at all.
    #
    # The block also reads each currency pair's stored rates once and answers
    # every lookup for that pair from them. A rebuild converts every day of a
    # history, and four queries a day made those lookups most of its work.
    # A rate another process stores during the block is not seen until the
    # next one.
    def with_stored_rates_only
      previous = ActiveSupport::IsolatedExecutionState[STORED_RATES_ONLY_KEY]
      previous_rates = ActiveSupport::IsolatedExecutionState[BLOCK_STORED_RATES_KEY]
      ActiveSupport::IsolatedExecutionState[STORED_RATES_ONLY_KEY] = true
      ActiveSupport::IsolatedExecutionState[BLOCK_STORED_RATES_KEY] = {}
      yield
    ensure
      ActiveSupport::IsolatedExecutionState[STORED_RATES_ONLY_KEY] = previous
      ActiveSupport::IsolatedExecutionState[BLOCK_STORED_RATES_KEY] = previous_rates
    end

    # A stored rate of zero or below is skipped, as everywhere else (see
    # #usable_rates), so the provider is still asked; its answer replaces the
    # unusable row rather than leaving it to be skipped on every request.
    def find_or_fetch_rate(from:, to:, date: Date.current, cache: true)
      # The exact, nearest and stored lookups below, from the pair's rates:
      # each finds the latest rate on or before the date if there is one.
      rates = block_stored_rates(from, to, date)
      return stored_rate_on_or_around(rates, date) if rates

      rate = usable_rates.find_by(from_currency: from, to_currency: to, date: date)
      return rate if rate.present?

      # Reuse the nearest recently-cached rate before hitting the provider.
      # Providers like Yahoo Finance return the most recent trading-day rate
      # (e.g. Friday for a Saturday request) and save it under that date, so
      # subsequent requests for the weekend date always miss the exact lookup
      # and trigger redundant API calls.
      nearest = usable_rates.where(from_currency: from, to_currency: to)
                  .where(date: (date - NEAREST_RATE_LOOKBACK_DAYS)..date)
                  .order(date: :desc)
                  .first
      return nearest if nearest.present?
      return find_stored_rate(from: from, to: to, date: date) if ActiveSupport::IsolatedExecutionState[STORED_RATES_ONLY_KEY]

      if Current.defer_exchange_rates
        # A page converts on a past date only for a goal's pace. The account's
        # sync imports those rates, and its balances left out what had none.
        return nil if date != Date.current

        FetchExchangeRateJob.enqueue(from: from, to: to, date: date)
        return usable_rates.where(from_currency: from, to_currency: to, date: (date - DEFERRED_RATE_LOOKBACK_DAYS)..date).order(date: :desc).first
      end

      fx_provider = provider
      return nil unless fx_provider.present? # No provider configured (some self-hosted apps)

      # Keyless fallback on a signed-in request (e.g. reports): one short try, then skip Frankfurter for a
      # minute after a timeout or connection error (no HTTP response), so loops can't each wait. A lookup that
      # got a response (an HTTP error, an invalid rate) skips nothing else. Jobs keep retries.
      fail_fast = Current.session.present? && fallback_provider?
      return nil if fail_fast && Rails.cache.read(FALLBACK_DOWN_KEY)
      fx_provider = Provider::Frankfurter.new(timeout: 3, max_retries: 0) if fail_fast

      response = fx_provider.fetch_exchange_rate(from: from, to: to, date: date)
      Rails.cache.write(FALLBACK_DOWN_KEY, true, expires_in: 1.minute) if fail_fast && !response.success? && response.error.failure_code == :unreachable
      rate = if response.success?
        ExchangeRatePair.record_direct_quote(from: from, to: to)
        response.data
      else
        # The provider has no such pair, but it may still quote both USD legs.
        ExchangeRate::UsdCross.new(fx_provider)
          .rates(from: from, to: to, start_date: date - NEAREST_RATE_LOOKBACK_DAYS, end_date: date, error: response.error).last
      end

      return nil unless rate # Provider error, and no USD legs either

      return rate unless cache

      begin
        stored = ExchangeRate.find_or_create_by!(
          from_currency: rate.from,
          to_currency: rate.to,
          date: rate.date
        ) do |exchange_rate|
          exchange_rate.rate = rate.rate
        end
      rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid
        # Race condition: another process inserted between our SELECT and INSERT.
        # RecordNotUnique = DB unique constraint; RecordInvalid = model uniqueness
        # validation fired before the DB got a chance to reject it. Both are safe
        # to handle by reading back the record that the other process just saved,
        # unless what it saved is unusable; then the provider's answer stands.
        stored = ExchangeRate.find_by!(
          from_currency: rate.from,
          to_currency: rate.to,
          date: rate.date
        )
        return stored.rate.to_d.positive? ? stored : rate
      end

      # Replace an unusable row with the provider's answer. Outside the race
      # rescue above, and best-effort: if the write fails, the provider's rate
      # is still the answer, never the row it could not replace.
      if !stored.rate.to_d.positive? && rate.rate.to_d.positive?
        begin
          stored.update!(rate: rate.rate)
        rescue ActiveRecord::ActiveRecordError => e
          Rails.logger.warn("Could not replace unusable exchange rate #{rate.from}/#{rate.to} on #{rate.date}: #{e.message}")
        end
      end

      # Reached only when no usable rate was stored for the date, so this one
      # is a rate a balance may have had to do without
      # (ExchangeRate::BalanceRefresh).
      ExchangeRate::BalanceRefresh.enqueue(
        [ { from: stored.from_currency, to: stored.to_currency, date: stored.date, stored_at: stored.created_at } ],
        source: "ExchangeRate.find_or_fetch_rate", provider: provider
      )
      rate
    end

    # Batch-fetches exchange rates for multiple source currencies.
    # Returns a hash mapping each currency to its numeric rate: the day's,
    # then a recent one, then the provider's, then the latest stored one
    # however old, then the earliest stored one after the day (as the balance
    # chart does). A currency with no stored rate at all is left out rather
    # than given 1: "no rate" and "parity" are different facts, and a caller
    # that cannot tell them apart reports a ¥1,000,000 gain as $1,000,000.
    # Each caller decides what an absent rate means for its figure.
    #
    # A stored rate of zero or below is no rate: multiplying by it books an
    # amount as nothing, or flips its sign. `to` itself converts at 1.
    def rates_for(currencies, to:, date: Date.current)
      unique_currencies = currencies.uniq - [ to ]
      same = currencies.include?(to) ? { to => 1 } : {}
      return same if unique_currencies.empty?

      # Batch-load exact-date matches in a single query
      exact_rates = usable_rates.where(from_currency: unique_currencies, to_currency: to, date: date)
                      .index_by(&:from_currency)

      missing = unique_currencies - exact_rates.keys

      # For currencies without an exact match, batch-load the nearest recent rate
      nearest_rates = if missing.any?
        usable_rates.where(from_currency: missing, to_currency: to)
          .where(date: (date - NEAREST_RATE_LOOKBACK_DAYS)..date)
          .order(date: :desc)
          .to_a
          .each_with_object({}) do |r, map|
            map[r.from_currency] ||= r  # keep most-recent (first due to ORDER BY date DESC)
          end
      else
        {}
      end

      still_missing = missing - nearest_rates.keys

      # Only hit the provider for currencies with no cached rate at all. A
      # provider rate counts only once it is stored as usable: #rate_sql and
      # #currencies_without_rate read the table, and a rate they cannot see
      # would put an amount in these totals that theirs leave out. Looked up
      # on the rate's own date, since a provider can answer with the nearest
      # trading day.
      fetched_rates = still_missing.each_with_object({}) do |currency, map|
        rate = find_or_fetch_rate(from: currency, to: to, date: date)
        next unless rate&.rate.to_d.positive?
        next unless usable_rates.exists?(from_currency: currency, to_currency: to, date: rate.date)

        map[currency] = rate
      end

      # A rate from any distance is closer to the truth than 1.
      unfetched = still_missing - fetched_rates.keys
      stored_rates = unfetched.any? ? any_stored_rates(unfetched, to: to, date: date) : {}

      unique_currencies.each_with_object(same) do |currency, result|
        rate = exact_rates[currency] || nearest_rates[currency] || fetched_rates[currency] || stored_rates[currency]
        if rate.nil?
          Rails.logger.warn("No exchange rate found for #{currency}/#{to} on #{date}")
          next
        elsif rate.date != date
          Rails.logger.debug("FX rate #{currency}/#{to}: using #{rate.date} for #{date} (gap=#{(date - rate.date).to_i}d)")
        end
        result[currency] = rate.rate
      end
    end

    # SQL for the rate that converts `from` into `to` on `on`, by the same rule
    # as #rates_for without the provider: 1 for the same currency, else the
    # latest stored rate on or before the day, else the earliest after it, else
    # NULL. Amounts multiplied by a NULL rate drop out of a SUM, which is the
    # point: an amount with no rate is left out, never counted at parity.
    #
    # Arguments are SQL expressions, so a caller passes column names or named
    # binds (`:target_currency`), not values.
    def rate_sql(from:, to:, on:)
      <<~SQL.squish
        CASE WHEN #{from} = #{to} THEN 1 ELSE COALESCE(
          (SELECT fx.rate FROM exchange_rates fx
            WHERE fx.from_currency = #{from} AND fx.to_currency = #{to} AND fx.date <= #{on} AND fx.rate > 0
            ORDER BY fx.date DESC LIMIT 1),
          (SELECT fx.rate FROM exchange_rates fx
            WHERE fx.from_currency = #{from} AND fx.to_currency = #{to} AND fx.date > #{on} AND fx.rate > 0
            ORDER BY fx.date ASC LIMIT 1)
        ) END
      SQL
    end

    # Of `currencies`, those with no stored rate into `to` on any date. #rate_sql
    # leaves these amounts out; #rates_for does too unless the provider
    # supplies a rate.
    def currencies_without_rate(currencies, to:)
      candidates = currencies.compact.uniq - [ to ]
      return [] if candidates.empty?

      candidates - usable_rates.where(from_currency: candidates, to_currency: to).distinct.pluck(:from_currency)
    end

    # Of `currencies`, those whose newest stored rate into `to` is older than
    # the lookback #rates_for treats as current, with that rate's date. Today's
    # figures in them convert at that older rate. A currency with no rate at
    # all is not here; see #currencies_without_rate.
    def stale_rate_dates(currencies, to:, as_of: Date.current)
      candidates = currencies.compact.uniq - [ to ]
      return {} if candidates.empty?

      # Rows dated after as_of are left out: today converts at the latest rate
      # on or before today, so a future row must not hide that it is old.
      usable_rates.where(from_currency: candidates, to_currency: to, date: ..as_of)
        .group(:from_currency)
        .maximum(:date)
        .select { |_, date| date < as_of - NEAREST_RATE_LOOKBACK_DAYS }
    end

    # @return [Integer] The number of exchange rates synced
    def import_provider_rates(from:, to:, start_date:, end_date:, clear_cache: false)
      name = provider_name
      exchange_rate_provider = provider(name)
      unless exchange_rate_provider.present?
        Rails.logger.warn("No provider configured for ExchangeRate.import_provider_rates")
        return 0
      end

      # Prevent concurrent syncs from fetching the same currency pair for overlapping
      # date ranges. The lock is scoped to (pair + start_date) so that a broader range
      # (e.g. daily job needing older history) is not blocked by a narrower account sync.
      #
      # Uses an owner-token pattern: the lock value is a unique token so the ensure
      # block only deletes its own lock, not one acquired by a different worker after
      # expiry. TTL is 5 minutes to cover worst-case throttle + rate-limit retry waits
      # (~3 minutes with TwelveData).
      lock_key = "exchange_rate_import:#{from}:#{to}:#{start_date}"
      lock_token = SecureRandom.uuid
      acquired = Rails.cache.write(lock_key, lock_token, expires_in: 5.minutes, unless_exist: true)

      unless acquired
        Rails.logger.info("Skipping exchange rate import for #{from}/#{to} from #{start_date} — already in progress")
        return 0
      end

      begin
        ExchangeRate::Importer.new(
          exchange_rate_provider: exchange_rate_provider,
          provider_name: name,
          from: from,
          to: to,
          start_date: start_date,
          end_date: end_date,
          clear_cache: clear_cache
        ).import_provider_rates
      ensure
        # Only delete the lock if we still own it (it hasn't expired and been
        # re-acquired by another worker).
        Rails.cache.delete(lock_key) if Rails.cache.read(lock_key) == lock_token
      end
    end

    private
      # Rows a conversion may use. ExchangeRate validates presence only, so a
      # provider or an import can leave a 0 behind.
      def usable_rates
        where("exchange_rates.rate > 0")
      end

      # The pair's usable rates, oldest first, read once per
      # #with_stored_rates_only block and kept for the rest of it, so a rate
      # stored meanwhile is not among them; nil outside a block. A date that
      # is not a Date is left to the queries, which cast it.
      def block_stored_rates(from, to, date)
        rates = ActiveSupport::IsolatedExecutionState[BLOCK_STORED_RATES_KEY]
        return unless rates && date.instance_of?(Date)

        rates[[ from, to ]] ||= usable_rates.where(from_currency: from, to_currency: to).order(:date).to_a
      end

      # As #any_stored_rates picks for one currency: the latest rate on or
      # before the date, else the earliest after it. A pair has one rate a
      # day, so there are no ties.
      def stored_rate_on_or_around(rates, date)
        after = rates.bsearch_index { |rate| rate.date > date }
        return rates.last if after.nil?

        after.zero? ? rates.first : rates[after - 1]
      end

      # The latest stored rate on or before `date` for each currency, else the
      # earliest after it, in two queries.
      def any_stored_rates(currencies, to:, date:)
        before = usable_rates.where(from_currency: currencies, to_currency: to).where("date <= ?", date)
                   .select("DISTINCT ON (from_currency) *").order(:from_currency, date: :desc)
                   .index_by(&:from_currency)
        rest = currencies - before.keys
        return before if rest.empty?

        after = usable_rates.where(from_currency: rest, to_currency: to).where("date > ?", date)
                  .select("DISTINCT ON (from_currency) *").order(:from_currency, :date)
                  .index_by(&:from_currency)
        before.merge(after)
      end
  end
end
