class IbkrAccount::HistoricalBalancesSync
  include IbkrAccount::DataHelpers

  # Longest run of missing days the last IBKR total is carried over: weekends
  # and market holidays. A longer hole is a history window that was never
  # imported, and gets no rows: the materializer's balances stand where it has
  # any, and charts and returns already carry the last balance forward.
  MAX_CARRIED_DAYS = 7

  attr_reader :ibkr_account

  def initialize(ibkr_account)
    @ibkr_account = ibkr_account
  end

  def sync!
    return unless account.present?
    # The account keeps its previous currency while its anchor is newer than
    # the statement that changed the base currency; NAV is not converted.
    return unless account.currency.upcase == account_currency
    return if normalized_rows.empty?

    Balance.transaction do
      balance_rows.each_slice(Balance::Materializer::PERSIST_BATCH_SIZE) do |rows|
        account.balances.upsert_all(rows, unique_by: %i[account_id date currency])
      end
    end
  end

  private

    def account
      ibkr_account.current_account
    end

    def account_currency
      ibkr_account.currency.to_s.upcase
    end

    def normalized_rows
      @normalized_rows ||= begin
        # The materializer's cash is the ground truth for the cash split, as it
        # is for the reverse calculator's present-day weekends and holidays.
        # Real IBKR Flex exports do not reliably include a cash/stock breakdown in
        # EquitySummaryByReportDateInBase — only the total is consistently present.
        cash_by_date = account.balances.where(currency: account.currency).pluck(:date, :cash_balance).to_h

        fill_gaps(nav_totals_by_date(ibkr_account.raw_equity_summary_payload, account_currency).to_a, cash_by_date)
      end
    end

    # IBKR does not emit rows for weekends and some holidays. The reverse
    # calculator fills those dates using only imported holdings — which only
    # cover the current snapshot — so it cannot reconstruct the correct
    # non-cash value for historical gap dates. We carry the most recent
    # IBKR total forward to every missing calendar day, up to
    # MAX_CARRIED_DAYS, and pair it with the materializer's already-correct
    # cash for that date.
    #
    # The range is extended towards the account's current anchor date so that
    # days after the last equity summary row are also covered and not left
    # with the materializer's stale total=cash value, up to the same limit.
    # It stops before the anchor date, whose balance is the statement's own,
    # and is not extended at all when the latest statement reported no NAV:
    # its balance then comes from positions and cash, and the stored NAV is
    # older than it. For the same reason stored NAV up to the anchor date
    # then covers only the days before it.
    def fill_gaps(totals, cash_by_date)
      anchor_date = [ account.current_anchor_date || Date.current, Date.current ].min
      nav_end = anchor_date - 1.day unless ibkr_account.current_statement_reports_equity_summary?

      totals.each_with_index.flat_map do |(date, total), index|
        next_date, = totals[index + 1]
        gap_end = next_date ? next_date - 1.day : trailing_carry_end(date, anchor_date)
        carried_days = (gap_end - date).to_i
        carried_days = 0 unless carried_days.between?(1, MAX_CARRIED_DAYS)

        last_day = date + carried_days
        last_day = [ last_day, nav_end ].min if nav_end && date <= anchor_date

        (date..last_day).map do |day|
          cash = cash_by_date[day] || BigDecimal("0")
          { date: day, total: total, cash: cash, non_cash: total - cash, supported: cash_by_date.key?(day) }
        end
      end
    end

    def trailing_carry_end(last_row_date, anchor_date)
      return last_row_date unless ibkr_account.current_statement_reports_equity_summary?

      [ anchor_date - 1.day, last_row_date + MAX_CARRIED_DAYS.days ].min
    end

    def balance_rows
      current_time = Time.current
      trade_flows_by_date  # ensure @failed_fx_dates is populated before iterating

      # Lazy, so only one batch of rows is held at a time.
      normalized_rows.each_with_index.lazy.filter_map do |row, index|
        next if @failed_fx_dates.include?(row[:date])
        previous_row = index.zero? ? nil : normalized_rows[index - 1]
        # The first row after a hole has no prior day to diff against either.
        previous_row = nil unless previous_row && previous_row[:date] == row[:date].prev_day
        # Nor the first day the materializer has a balance for: before it,
        # cash is unknown and the whole NAV counts as holdings, so the split
        # changes there without any market move.
        previous_row = nil if previous_row && !previous_row[:supported] && row[:supported]
        start_cash_balance     = previous_row ? previous_row[:cash]     : row[:cash]
        start_non_cash_balance = previous_row ? previous_row[:non_cash] : row[:non_cash]

        # Derive market return directly from IBKR's equity data so Period Return
        # matches IBKR without requiring third-party security price providers.
        #
        # nmf = Δnon_cash - net_buy_sell
        #   Δnon_cash  : change in holdings value per IBKR equity summary (exact)
        #   net_buy_sell: sum of trade entry amounts converted to base currency
        #                 (positive = buy, negative = sell; IBKR fx_rate_to_base applied)
        #
        # non_cash_adjustments absorbs net_buy_sell so the virtual column
        # end_non_cash_balance = start + nmf + adjustments stays equal to row[:non_cash].
        if previous_row
          net_buy_sell = trade_flows_by_date[row[:date]] || 0
          nmf          = row[:non_cash] - start_non_cash_balance - net_buy_sell
          non_cash_adj = net_buy_sell
        else
          # The first row, or the first after a hole, has no prior period to diff
          # against, so both values are intentionally zero — not a bug, just an
          # unavoidable bootstrap constraint.
          nmf          = 0
          non_cash_adj = 0
        end

        {
          account_id: account.id,
          date: row[:date],
          balance: row[:total],
          cash_balance: row[:cash],
          currency: account.currency,
          start_cash_balance: start_cash_balance,
          start_non_cash_balance: start_non_cash_balance,
          cash_inflows: 0,
          cash_outflows: 0,
          non_cash_inflows: 0,
          non_cash_outflows: 0,
          net_market_flows: nmf,
          cash_adjustments: row[:cash] - start_cash_balance,
          non_cash_adjustments: non_cash_adj,
          flows_factor: 1,
          created_at: current_time,
          updated_at: current_time
        }
      end
    end

    # Net value of all trades on each date, in account base currency.
    # Uses the IBKR-provided fx_rate_to_base stored on each Trade entry so the
    # conversion is exact and consistent with IBKR's own calculations.
    # Positive = net buy (cash out), negative = net sell (cash in).
    def trade_flows_by_date
      @trade_flows_by_date ||= begin
        @failed_fx_dates = []
        if account
          account.entries
            .joins("INNER JOIN trades ON trades.id = entries.entryable_id AND entries.entryable_type = 'Trade'")
            .where.not(trades: { qty: 0 })
            .includes(:entryable)
            .each_with_object(Hash.new(0)) do |entry, flows|
              custom_rate = entry.entryable.exchange_rate
              base_amount = Money.new(entry.amount, entry.currency)
                .exchange_to(account_currency, custom_rate: custom_rate, date: entry.date)
                .amount
              flows[entry.date] += base_amount
            rescue Money::ConversionError
              Rails.logger.warn(
                "IbkrAccount::HistoricalBalancesSync - No FX rate for #{entry.currency}→#{account_currency} " \
                "on #{entry.date}; balance row for this date will not be persisted"
              )
              @failed_fx_dates << entry.date
            end
        else
          {}
        end
      end
    end
end
