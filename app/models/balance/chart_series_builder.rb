class Balance::ChartSeriesBuilder
  def initialize(account_ids:, currency:, period: Period.last_30_days, interval: nil,
                 favorable_direction: "up", account_active_until_dates: {}, strict_currency_conversion: false)
    @strict_currency_conversion = strict_currency_conversion
    @account_ids = account_ids
    @currency = currency
    @period = period
    @interval = interval
    @favorable_direction = favorable_direction
    @account_active_until_dates = account_active_until_dates.compact
      .transform_keys(&:to_s)
      .transform_values { |date| date.to_date.iso8601 }
  end

  def balance_series(require_valued_balance: false)
    data = query_data
    data = [] if require_valued_balance && data.none? { |row| row[:has_valued_balance] }
    build_series_for(:end_balance, data)
  rescue => e
    Rails.logger.error "Balance series error: #{e.message} for accounts #{@account_ids}"
    raise
  end

  # Currencies the balance series leaves out of at least one of its days: an
  # account holds a balance then and there is no usable rate to convert it.
  def missing_currencies
    query_data.flat_map { |row| row[:missing_currencies] || [] }.uniq.sort
  end

  def cash_balance_series
    build_series_for(:end_cash_balance)
  rescue => e
    Rails.logger.error "Cash balance series error: #{e.message} for accounts #{@account_ids}"
    raise
  end

  def holdings_balance_series
    build_series_for(:end_holdings_balance)
  rescue => e
    Rails.logger.error "Holdings balance series error: #{e.message} for accounts #{@account_ids}"
    raise
  end

  # Builds an unrealized-gains series from the latest holding snapshot per security.
  # For each date, it sums market value minus cost basis across
  # the latest holding snapshot per security. Holdings without a usable cost basis
  # (nil, or unlocked zero from providers) contribute a gain of 0.
  def gains_series
    values = gains_query_data.map do |datum|
      Series::Value.new(
        date: datum.date,
        date_formatted: Series.format_date(datum.date),
        value: Money.new(datum.end_gains, currency),
        trend: Trend.new(
          current: Money.new(datum.end_gains, currency),
          previous: Money.new(datum.start_gains, currency),
          favorable_direction: favorable_direction
        )
      )
    end

    Series.new(
      start_date: period.start_date,
      end_date: period.end_date,
      interval: interval,
      values: values,
      favorable_direction: favorable_direction
    )
  rescue => e
    Rails.logger.error "Gains series error: #{e.message} for accounts #{@account_ids}"
    raise
  end

  # Net contributions series: for each date of the balance series, what
  # the owner has put into these accounts so far, net of what they took out.
  #
  # Inception-anchored, not period-anchored: it starts from the opening value
  # of the accounts' first balance row and adds every external flow up to the
  # date, however early the period starts. What counts as external is decided
  # by Portfolio::FlowClassifier with these accounts as the scope, read
  # through Portfolio::DailyReturns so a flow is valued exactly as the returns
  # engine values it: a deposit at its cash amount, a security journalled in
  # at the position's value, a foreign-currency flow as the balance took it
  # (into the account's currency on its own date, then at the previous day's
  # rate), an excluded entry like any other. Dividends, interest, fees, buys and sells are not external, so
  # they never move this line.
  #
  # `anchor_date` is for a series whose value line starts later than its
  # first balance row (a linked investment account trimmed to supported
  # history). The line then starts from the balance held before that day's
  # activity (DailyReturns' `value_open`) and counts that day's flows as well
  # as later ones, so the anchor day's market gain stays out of what
  # was put in. History before the anchor is not read.
  #
  # `anchor_before_activity` says the value line's own point on the anchor
  # date is the balance before that day's activity, not its close (a coarse
  # interval's prepended opening, or the normalizer's reset). The line's
  # point there is then measured at the same moment, the day's opening
  # value, and the day's flows arrive on the next point. It does nothing
  # without an `anchor_date`.
  #
  # `anchor_opening` is that value line point's own amount. The normalizer
  # sets it (0, or the opening anchor), so it can differ from the balance
  # actually held; the line is drawn at it on the anchor date, so the two
  # lines open together, and keeps counting from the balance held.
  #
  # `dates` defaults to the balance series' own dates; a caller whose value
  # line was reshaped after the query (Account::Chartable) passes that line's
  # dates so the two are drawn on the same points.
  #
  # Dates before the accounts' first balance read zero, as the value line does.
  #
  # Accounts that hold trades are assets, so no sign is applied here; the
  # only caller draws this line for them alone (UI::Account::Chart).
  def net_contributions_series(anchor_date: nil, dates: nil, anchor_before_activity: false, anchor_opening: nil)
    dates = (dates || query_data.map(&:date)).sort
    cumulative = net_contributions_by_date(
      anchor_date: anchor_date, through: dates.max, anchor_before_activity: anchor_before_activity
    ).to_h

    previous = nil
    values = dates.map do |date|
      amount = cumulative.fetch(date, 0)
      drawn = anchor_before_activity && !anchor_opening.nil? && date == anchor_date ? anchor_opening : amount
      money = Money.new(drawn, currency)
      value = Series::Value.new(
        date: date,
        date_formatted: Series.format_date(date),
        value: money,
        trend: Trend.new(current: money, previous: previous || money, favorable_direction: favorable_direction)
      )
      previous = Money.new(amount, currency)
      value
    end

    Series.new(
      start_date: period.start_date,
      end_date: period.end_date,
      interval: interval,
      values: values,
      favorable_direction: favorable_direction
    )
  rescue => e
    Rails.logger.error "Net contributions series error: #{e.message} for accounts #{@account_ids}"
    raise
  end

  # True when a flow the line counts could not be valued, so the line leaves
  # it out from that day on: too low for a deposit, too high for a
  # withdrawal. No direction is computed, since several unvalued flows of
  # either sign have no known net. DailyReturns narrows its two conditions
  # to the deposits and withdrawals this line counts: a flow in a currency
  # with no rate (`contribution_rate_missing`) and a journal with no price
  # for its date (`contribution_journal_unpriced`). A dividend, fee or
  # internal move that could not be valued leaves this line whole. Not
  # `suppressed`: DailyReturns also sets that for a non-positive
  # denominator, which an empty opening day has with nothing missing, and
  # an unpriced journal into an account opening at zero has too.
  def net_contributions_incomplete?(anchor_date: nil, dates: nil)
    dates = (dates || query_data.map(&:date))
    # Every row the line adds is read, the anchor day's included.
    net_contribution_rows(anchor_date: anchor_date, through: dates.max).any? do |row|
      row.contribution_rate_missing || row.contribution_journal_unpriced
    end
  end

  private
    attr_reader :account_ids, :currency, :period, :favorable_direction, :account_active_until_dates

    # [[date, cumulative amount], ...] for EVERY day from the anchor to
    # `through` (DailyReturns is always daily), so any sampled date in that
    # range has its own row. Each day reads the first row's opening value
    # plus every flow through that day; with `anchor_before_activity`, the
    # anchor day reads its opening value alone. Empty when the accounts have
    # no balances on or before `through`.
    def net_contributions_by_date(anchor_date:, through:, anchor_before_activity:)
      rows = net_contribution_rows(anchor_date: anchor_date, through: through)
      return [] if rows.empty?

      running = rows.first.value_open
      rows.map do |row|
        opening = running
        running += row.external_flow + row.composition_flow
        [ row.date, anchor_before_activity && anchor_date.present? && row.date == anchor_date ? opening : running ]
      end
    end

    # The DailyReturns rows whose flows the line adds: from the anchor (or
    # the first balance row, when the anchor is not later than it) to
    # `through`. Memoized, so the series and the incomplete check share one
    # query and read the same days.
    #
    # The rows run from the first balance (or the anchor, when later)
    # whatever period is shown, so on an account with years of daily history
    # the query takes seconds and every period reads the same rows. They are
    # cached until something the query reads changes
    # (#net_contribution_inputs_version).
    def net_contribution_rows(anchor_date:, through:)
      @net_contribution_rows ||= {}
      @net_contribution_rows[[ anchor_date, through ]] ||= begin
        first_date = first_balance_date
        explicit_anchor = first_date.present? && anchor_date.present? && anchor_date > first_date
        start_date = explicit_anchor ? anchor_date : first_date

        if start_date.nil? || through.nil? || start_date > through
          []
        else
          cached_net_contribution_rows(start_date, through)
        end
      end
    end

    # Rows cached before Portfolio::DailyReturns::Row changed shape, should
    # ROWS_CACHE_VERSION not have been bumped, are read again rather than
    # failing the chart.
    def cached_net_contribution_rows(start_date, through)
      key = net_contribution_rows_cache_key(start_date, through)
      read = -> {
        Portfolio::DailyReturns.new(
          account_ids: account_ids,
          currency: currency,
          period: Period.custom(start_date: start_date, end_date: through),
          active_until_dates: account_active_until_dates
        ).rows.map(&:to_h)
      }

      cached = Rails.cache.fetch(key, expires_in: 24.hours) { read.call }
      begin
        cached.map { |fields| Portfolio::DailyReturns::Row.new(**fields) }
      rescue ArgumentError
        fresh = read.call
        Rails.cache.write(key, fresh, expires_in: 24.hours)
        fresh.map { |fields| Portfolio::DailyReturns::Row.new(**fields) }
      end
    end

    # The query reads nothing dated after today, so a period ending later
    # keys on today as well: its rows change at midnight with no write.
    # Row's members are in the key too, so a member added with a default
    # cannot be read from rows cached without it.
    def net_contribution_rows_cache_key(start_date, through)
      scope = [
        Portfolio::DailyReturns::Row.members.join(","),
        account_ids.map(&:to_s).sort.join(","),
        account_active_until_dates.sort.map { |id, date| "#{id}:#{date}" }.join(",")
      ].join("|")

      [
        "net_contribution_rows", Portfolio::DailyReturns::ROWS_CACHE_VERSION, currency,
        Digest::SHA256.hexdigest(scope), start_date, through, [ through, Date.current ].min,
        net_contribution_inputs_version
      ].join("_")
    end

    # Count and latest write of every row Portfolio::DailyReturns reads, so a
    # sync of another account moves none of them and an edit here moves the
    # entries before its sync completes:
    # - the accounts' balances, entries, trades and own rows. Trades count
    #   apart from their entries because a security merge moves them with
    #   update_all, which does not touch the entries.
    # - the transfers linking their transactions, which decide whether a leg
    #   is internal: confirming a transfer need not write either entry.
    # - their holdings, with a sum over their securities: the same merge moves
    #   holdings without a write time (it decides which row wins a collision),
    #   and the query matches holdings to trades by security.
    # - the splits of the securities they trade, the only splits it reads.
    # - the exchange rates into the chart's or the accounts' currencies, the
    #   only rates it reads, by their latest write only, as in the app's
    #   other cached figures: deleting a rate leaves the rows cached until
    #   the next sync of the accounts or their expiry.
    #
    # Known limit, shared by every "latest write" version in the app: rows
    # committed out of order (a correction whose updated_at is older than the
    # newest write already counted) do not move the version, so the stale rows
    # are served until the next sync of the accounts (Balance::Materializer
    # rewrites every balance's updated_at) or, for an account that does not
    # sync, until they expire after 24 hours.
    def net_contribution_inputs_version
      trades = Trade.where(id: Entry.where(account_id: account_ids, entryable_type: "Trade").select(:entryable_id))
      transaction_ids = Entry.where(account_id: account_ids, entryable_type: "Transaction").select(:entryable_id)
      relations = [ Balance, Entry ].map { |model| model.where(account_id: account_ids) }
      relations += [
        trades,
        Transfer.where(inflow_transaction_id: transaction_ids).or(Transfer.where(outflow_transaction_id: transaction_ids)),
        Account.where(id: account_ids),
        Security::Split.where(security_id: trades.select(:security_id))
      ]

      versions = relations.map { |relation| Account.rows_version(relation.pick(*Account.rows_version_columns(relation.model))) }
      versions << Account.rows_version(Holding.where(account_id: account_ids).pick(
        *Account.rows_version_columns(Holding), Arel.sql("sum(hashtext(holdings.security_id::text))")
      ))
      versions << ExchangeRate.where(to_currency: [ currency, *Account.where(id: account_ids).distinct.pluck(:currency) ]).updated_at_version
      versions.join("_")
    end

    def first_balance_date
      return @first_balance_date if defined?(@first_balance_date)

      @first_balance_date = Balance.joins(:account)
        .where(account_id: account_ids)
        .where("balances.currency = accounts.currency")
        .minimum(:date)
    end

    def interval
      @interval || period.interval
    end

    # Builds a balance series for a balance column and its matching start column.
    def build_series_for(column, data = query_data)
      values = data.map do |datum|
        if @strict_currency_conversion && datum[:missing_currencies].present?
          raise Money::ConversionError.new(from_currency: datum[:missing_currencies].min, to_currency: currency, date: datum.date)
        end
        # Map column names to their start equivalents
        previous_column = case column
        when :end_balance then :start_balance
        when :end_cash_balance then :start_cash_balance
        when :end_holdings_balance then :start_holdings_balance
        end

        Series::Value.new(
          date: datum.date,
          date_formatted: Series.format_date(datum.date),
          value: Money.new(datum.send(column), currency),
          trend: Trend.new(
            current: Money.new(datum.send(column), currency),
            previous: Money.new(datum.send(previous_column), currency),
            favorable_direction: favorable_direction
          )
        )
      end

      Series.new(
        start_date: period.start_date,
        end_date: period.end_date,
        interval: interval,
        values: values,
        favorable_direction: favorable_direction
      )
    end

    def query_data
      @query_data ||= Balance.find_by_sql([
        query,
        {
          account_ids: account_ids,
          target_currency: currency,
          start_date: period.start_date,
          end_date: period.end_date,
          interval: interval,
          sign_multiplier: sign_multiplier,
          account_active_until_dates_json: account_active_until_dates.to_json
        }
      ])
    rescue => e
      Rails.logger.error "Query data error: #{e.message} for accounts #{account_ids}, period #{period.start_date} to #{period.end_date}"
      raise
    end

    # Executes the gains query and memoizes the per-date rows
    # (date, end_gains, start_gains) used to build the gains series.
    def gains_query_data
      @gains_query_data ||= Balance.find_by_sql([
        gains_query,
        {
          account_ids: account_ids,
          target_currency: currency,
          start_date: period.start_date,
          end_date: period.end_date,
          interval: interval,
          account_active_until_dates_json: account_active_until_dates.to_json
        }
      ])
    rescue => e
      Rails.logger.error "Gains query data error: #{e.message} for accounts #{account_ids}, period #{period.start_date} to #{period.end_date}"
      raise
    end

    # Since the query aggregates the *net* of assets - liabilities, this means that if we're looking at
    # a single liability account, we'll get a negative set of values.  This is not what the user expects
    # to see.  When favorable direction is "down" (i.e. liability, decrease is "good"), we need to invert
    # the values by multiplying by -1.
    def sign_multiplier
      favorable_direction == "down" ? -1 : 1
    end

    # 1 for an account already in the target currency, else the rate the
    # lateral join below found. NULL when the currency has no usable rate, so
    # the account drops out of the day's sum rather than counting at 1.
    # Strict conversion raises on that same gap instead (see missing_currencies).
    def balance_rate_sql
      "CASE WHEN accounts.currency = :target_currency THEN 1 WHEN er.rate > 0 THEN er.rate END"
    end

    def query
      <<~SQL
        WITH dates AS (
          SELECT generate_series(DATE :start_date, DATE :end_date, :interval::interval)::date AS date
          UNION DISTINCT
          SELECT :end_date::date  -- Ensure end date is included
        ),
        account_windows AS (
          SELECT
            account_window.account_id::uuid AS account_id,
            account_window.active_until_date::date AS active_until_date
          FROM jsonb_each_text(CAST(:account_active_until_dates_json AS jsonb))
            AS account_window(account_id, active_until_date)
        ),
        selected_accounts AS (
          SELECT accounts.*, account_windows.active_until_date
          FROM accounts
          LEFT JOIN account_windows ON account_windows.account_id = accounts.id
          WHERE accounts.id = ANY(array[:account_ids]::uuid[])
        )
        SELECT
          d.date,
          BOOL_OR(last_bal.end_balance IS NOT NULL AND (#{balance_rate_sql}) IS NOT NULL) AS has_valued_balance,
          ARRAY_AGG(DISTINCT accounts.currency) FILTER (
            WHERE accounts.currency <> :target_currency
              AND last_bal.end_balance <> 0 AND (er.rate IS NULL OR er.rate <= 0)
          ) AS missing_currencies,
          -- Use flows_factor: already handles asset (+1) vs liability (-1)
          COALESCE(SUM(last_bal.end_balance * last_bal.flows_factor * #{balance_rate_sql} * :sign_multiplier::integer), 0) AS end_balance,
          COALESCE(SUM(last_bal.end_cash_balance * last_bal.flows_factor * #{balance_rate_sql} * :sign_multiplier::integer), 0) AS end_cash_balance,
          -- Holdings only for assets (flows_factor = 1)
          COALESCE(SUM(
            CASE WHEN last_bal.flows_factor = 1
              THEN last_bal.end_non_cash_balance
              ELSE 0
            END * #{balance_rate_sql} * :sign_multiplier::integer
          ), 0) AS end_holdings_balance,
          -- Previous balances: the level at the start of the date. A row dated
          -- on the date gives its start columns. A row carried forward from an
          -- earlier day is a level already reached, so its end columns are the
          -- opening level; its start columns describe that earlier day.
          COALESCE(SUM(
            CASE WHEN last_bal.date = d.date THEN last_bal.start_balance ELSE last_bal.end_balance END
              * last_bal.flows_factor * #{balance_rate_sql} * :sign_multiplier::integer
          ), 0) AS start_balance,
          COALESCE(SUM(
            CASE WHEN last_bal.date = d.date THEN last_bal.start_cash_balance ELSE last_bal.end_cash_balance END
              * last_bal.flows_factor * #{balance_rate_sql} * :sign_multiplier::integer
          ), 0) AS start_cash_balance,
          COALESCE(SUM(
            CASE WHEN last_bal.flows_factor = 1
              THEN CASE WHEN last_bal.date = d.date THEN last_bal.start_non_cash_balance ELSE last_bal.end_non_cash_balance END
              ELSE 0
            END * #{balance_rate_sql} * :sign_multiplier::integer
          ), 0) AS start_holdings_balance
        FROM dates d
        LEFT JOIN selected_accounts accounts
          ON accounts.active_until_date IS NULL OR d.date <= accounts.active_until_date
        LEFT JOIN LATERAL (
          SELECT b.date,
                 b.end_balance,
                 b.end_cash_balance,
                 b.end_non_cash_balance,
                 b.start_balance,
                 b.start_cash_balance,
                 b.start_non_cash_balance,
                 b.flows_factor
          FROM balances b
          WHERE b.account_id = accounts.id
            AND b.currency = accounts.currency
            AND b.date <= d.date
          ORDER BY b.date DESC
          LIMIT 1
        ) last_bal ON TRUE
        LEFT JOIN LATERAL (
          SELECT COALESCE(
            (SELECT er.rate
             FROM exchange_rates er
             WHERE er.from_currency = accounts.currency
               AND er.to_currency = :target_currency
               AND er.date <= d.date
               AND er.rate > 0
             ORDER BY er.date DESC
             LIMIT 1),
            (SELECT er.rate
             FROM exchange_rates er
             WHERE er.from_currency = accounts.currency
               AND er.to_currency = :target_currency
               AND er.date > d.date
               AND er.rate > 0
             ORDER BY er.date ASC
             LIMIT 1)
          ) AS rate
        ) er ON TRUE
        GROUP BY d.date
        ORDER BY d.date
      SQL
    end

    # Mirrors the balance query structure: for each date in the series, find the latest
    # holding snapshot per (account, security) on or before that date (LOCF), convert to
    # the target currency, and aggregate unrealized gains (amount - cost_basis * qty).
    # Holdings only exist on asset accounts, so no liability sign handling is needed.
    #
    # Which securities count on a date follows the Holdings tab (Account#current_holdings).
    # Once an account has a provider holdings snapshot on or before the date, a security
    # counts only if that snapshot holds it at a nonzero quantity: a security the provider
    # moved to another record, stopped reporting without a closing row, or reports at
    # zero, is no longer held, and a calculated row after the snapshot (the reverse
    # calculator gap-fills to today, and stale calculated rows are not purged) does not
    # bring it back, unless the account bought the security after the snapshot: the
    # reverse calculator then rebuilds that position from its trades, so it counts from
    # the trade until the next snapshot says otherwise. An account with no provider
    # snapshot yet keeps every security's latest row, carried forward.
    def gains_query
      <<~SQL
        WITH dates AS (
          SELECT generate_series(DATE :start_date, DATE :end_date, :interval::interval)::date AS date
          UNION DISTINCT
          SELECT :end_date::date  -- Ensure end date is included
        ),
        account_windows AS (
          SELECT
            account_window.account_id::uuid AS account_id,
            account_window.active_until_date::date AS active_until_date
          FROM jsonb_each_text(CAST(:account_active_until_dates_json AS jsonb))
            AS account_window(account_id, active_until_date)
        ),
        selected_accounts AS (
          SELECT accounts.*, account_windows.active_until_date
          FROM accounts
          LEFT JOIN account_windows ON account_windows.account_id = accounts.id
          WHERE accounts.id = ANY(array[:account_ids]::uuid[])
        ),
        account_securities AS (
          SELECT DISTINCT h.account_id, h.security_id
          FROM holdings h
          WHERE h.account_id = ANY(array[:account_ids]::uuid[])
        ),
        -- Each account's provider snapshot dates, and the date the next one starts.
        provider_dates AS MATERIALIZED (
          SELECT
            snapshot.account_id,
            snapshot.date,
            LEAD(snapshot.date) OVER (PARTITION BY snapshot.account_id ORDER BY snapshot.date) AS next_date
          FROM (
            SELECT DISTINCT h.account_id, h.date
            FROM holdings h
            WHERE h.account_id = ANY(array[:account_ids]::uuid[])
              AND h.account_provider_id IS NOT NULL
          ) snapshot
        ),
        -- The account's latest provider snapshot on or before each series date. Resolved
        -- once per (date, account) here: as a lateral beside the security join, Postgres
        -- re-scanned the account's holdings for every (date, security).
        provider_snapshots AS MATERIALIZED (
          SELECT d.date, pd.account_id, pd.date AS snapshot_date
          FROM dates d
          JOIN provider_dates pd
            ON pd.date <= d.date
           AND (pd.next_date IS NULL OR d.date < pd.next_date)
        ),
        daily_gains AS (
          SELECT
            d.date,
            COALESCE(SUM(
              CASE
                WHEN last_basis.cost_basis IS NOT NULL
                  AND (
                    provider_snapshot.snapshot_date IS NULL
                    OR EXISTS (
                      SELECT 1
                      FROM holdings ph
                      WHERE ph.account_id = accounts.id
                        AND ph.security_id = sec.security_id
                        AND ph.account_provider_id IS NOT NULL
                        AND ph.date = provider_snapshot.snapshot_date
                        AND ph.qty <> 0
                    )
                    -- Acquired since that snapshot: the reverse calculator rebuilds the
                    -- position from its trades until the next snapshot reports it. A sale
                    -- cannot open a position the snapshot lacks, so only a buy counts.
                    OR EXISTS (
                      SELECT 1
                      FROM entries te
                      JOIN trades t ON t.id = te.entryable_id
                      WHERE te.entryable_type = 'Trade'
                        AND te.account_id = accounts.id
                        AND t.security_id = sec.security_id
                        AND t.qty > 0
                        AND te.date > provider_snapshot.snapshot_date
                        AND te.date <= d.date
                    )
                  )
                THEN (last_h.amount - (last_basis.cost_basis * last_h.qty)) * CASE WHEN last_h.currency = :target_currency THEN 1 ELSE er.rate END
                ELSE 0
              END
            ), 0) AS gains
          FROM dates d
          LEFT JOIN selected_accounts accounts
            ON accounts.active_until_date IS NULL OR d.date <= accounts.active_until_date
          LEFT JOIN provider_snapshots provider_snapshot
            ON provider_snapshot.date = d.date
           AND provider_snapshot.account_id = accounts.id
          LEFT JOIN account_securities sec ON sec.account_id = accounts.id
          LEFT JOIN LATERAL (
            SELECT h.date, h.amount, h.qty, h.currency
            FROM holdings h
            WHERE h.account_id = accounts.id
              AND h.security_id = sec.security_id
              AND h.date <= d.date
            ORDER BY h.date DESC
            LIMIT 1
          ) last_h ON TRUE
          -- Cost basis is looked up separately from the latest row that has a usable one:
          -- gap-filled holding rows (weekends, price-history gaps) are persisted without
          -- cost_basis even though the position and basis are unchanged, so the basis is
          -- carried forward from the last real snapshot instead of zeroing those points.
          -- A calculated zero carries the same way, except past a later row the
          -- materializer cleared as unknown (a transfer in): no cost, no source and not
          -- a provider's row. A provider's row is never written by the materializer,
          -- so a missing cost there does not stop the carry.
          LEFT JOIN LATERAL (
            SELECT h2.cost_basis
            FROM holdings h2
            WHERE h2.account_id = accounts.id
              AND h2.security_id = sec.security_id
              AND h2.date <= d.date
              AND h2.cost_basis IS NOT NULL
              AND (
                h2.cost_basis_locked
                OR h2.cost_basis > 0
                OR (
                  h2.cost_basis_source = 'calculated'
                  AND NOT EXISTS (
                    SELECT 1
                    FROM holdings cleared
                    WHERE cleared.account_id = h2.account_id
                      AND cleared.security_id = h2.security_id
                      AND cleared.date > h2.date
                      AND cleared.date <= last_h.date
                      AND cleared.cost_basis IS NULL
                      AND cleared.cost_basis_source IS NULL
                      AND cleared.account_provider_id IS NULL
                  )
                )
              )
            ORDER BY h2.date DESC
            LIMIT 1
          ) last_basis ON TRUE
          LEFT JOIN LATERAL (
            SELECT COALESCE(
              (SELECT er.rate
               FROM exchange_rates er
               WHERE er.from_currency = last_h.currency
                 AND er.to_currency = :target_currency
                 AND er.date <= d.date
                 AND er.rate > 0
               ORDER BY er.date DESC
               LIMIT 1),
              (SELECT er.rate
               FROM exchange_rates er
               WHERE er.from_currency = last_h.currency
                 AND er.to_currency = :target_currency
                 AND er.date > d.date
                 AND er.rate > 0
               ORDER BY er.date ASC
               LIMIT 1)
            ) AS rate
          ) er ON TRUE
          GROUP BY d.date
        )
        SELECT
          dg.date,
          dg.gains AS end_gains,
          COALESCE(LAG(dg.gains) OVER (ORDER BY dg.date), dg.gains) AS start_gains
        FROM daily_gains dg
        ORDER BY dg.date
      SQL
    end
end
