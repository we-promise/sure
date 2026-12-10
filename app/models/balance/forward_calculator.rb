class Balance::ForwardCalculator < Balance::BaseCalculator
  def initialize(account, window_start_date: nil)
    super(account)
    @window_start_date = window_start_date
    @fell_back = nil  # unknown until calculate is called
  end

  # True only when we are actually running in incremental mode (i.e. window_start_date
  # was provided and we successfully found a valid prior balance to seed from).
  #
  # Must not be called before calculate — @fell_back is nil until resolve_starting_balances runs.
  def incremental?
    raise "incremental? must not be called before calculate" if @window_start_date.present? && @fell_back.nil?
    @window_start_date.present? && @fell_back == false
  end

  # Rebuild daily balances from dated total valuations, cash anchors and ledger flows.
  def calculate(as_of: nil)
    Rails.logger.tagged("Balance::ForwardCalculator") do
      if as_of
        # An anchor replays the cached ledger through its own date. Any opening
        # valuation establishes the starting balance when the replay reaches it.
        start_date = [ sync_cache.entries.first&.date, as_of ].compact.min
        end_date = as_of
        start_cash_balance = start_non_cash_balance = 0
      else
        start_cash_balance, start_non_cash_balance = resolve_starting_balances
        start_date, end_date = calc_start_date, calc_end_date
      end

      start_date.upto(end_date).map do |date|
        valuation = sync_cache.get_valuation(date)

        if valuation
          end_cash_balance = derive_cash_balance_on_date_from_total(
            total_balance: valuation.amount,
            date: date
          )
          end_non_cash_balance = valuation.amount - end_cash_balance
        elsif (cash_anchor = sync_cache.get_cash_anchor(date))
          ledger_delta = cash_anchor.entryable.cash_entry_total.to_d - sync_cache.cash_entry_total(date)
          end_cash_balance = cash_anchor.amount + ledger_delta * flows_factor
          end_non_cash_balance = holdings_value_for_date(date)
        else
          end_cash_balance = derive_end_cash_balance(start_cash_balance: start_cash_balance, date: date)
          end_non_cash_balance = derive_end_non_cash_balance(start_non_cash_balance: start_non_cash_balance, date: date)
        end

        flows = flows_for_date(date)
        market_value_change = market_value_change_on_date(date, flows)

        cash_adjustments = cash_adjustments_for_date(start_cash_balance, end_cash_balance, (flows[:cash_inflows] - flows[:cash_outflows]) * flows_factor)
        non_cash_adjustments = non_cash_adjustments_for_date(start_non_cash_balance, end_non_cash_balance, (flows[:non_cash_inflows] - flows[:non_cash_outflows]) * flows_factor) + asset_adjustments_for_date(date, flows)

        output_balance = build_balance(
          date: date,
          balance: end_cash_balance + end_non_cash_balance,
          cash_balance: end_cash_balance,
          start_cash_balance: start_cash_balance,
          start_non_cash_balance: start_non_cash_balance,
          cash_inflows: flows[:cash_inflows],
          cash_outflows: flows[:cash_outflows],
          non_cash_inflows: flows[:non_cash_inflows],
          non_cash_outflows: flows[:non_cash_outflows],
          cash_adjustments: cash_adjustments,
          non_cash_adjustments: non_cash_adjustments,
          net_market_flows: market_value_change
        )

        # Set values for the next iteration
        start_cash_balance = end_cash_balance
        start_non_cash_balance = end_non_cash_balance

        output_balance
      end
    end
  end

  # Use the same ledger snapshot as the calculated cash balance.
  def cash_entry_total(date)
    sync_cache.cash_entry_total(date)
  end

  private
    # Returns [start_cash_balance, start_non_cash_balance] for the first iteration.
    #
    # In incremental mode: load the persisted end-of-day balance for window_start_date - 1
    # from the DB and use that as the seed. Falls back to full recalculation when:
    #   - No prior balance record exists in the DB, or
    #   - The account is a loan whose principal is replayed from origination, or
    #   - The prior balance has a non-zero non-cash component (e.g. investment holdings)
    #     because Holding::Materializer always does a full recalc, which could make the
    #     persisted non-cash seed stale relative to freshly-computed holding prices, or
    #   - The prior balance is marked holdings_valued_at_parity, because its cash may
    #     carry a 1:1 valuation forward, and only a full run carries that mark with it.
    def resolve_starting_balances
      if @window_start_date.present?
        if multi_currency_account?
          Rails.logger.info("Account has multi-currency entries or is foreign, falling back to full recalculation")
          @fell_back = true
          return opening_starting_balances
        end

        # A windowed cache would hand the loan replay only the window's
        # entries, so it would charge interest the earlier payments covered.
        # This holds whatever the preview says today: a toggle since the prior
        # balance was persisted would mix a replayed series with an unreplayed
        # window, in either direction.
        if loan_ledger_replayable?
          Rails.logger.info("Loan ledger is replayed from origination, falling back to full recalculation")
          @fell_back = true
          return opening_starting_balances
        end

        prior = prior_balance

        if prior && ((prior.end_non_cash_balance || 0).zero? || account.accounting_start_date) && !prior.holdings_valued_at_parity
          Rails.logger.info("Incremental sync from #{@window_start_date}, seeding from persisted balance on #{prior.date}")
          @fell_back = false
          return [ prior.end_cash_balance, prior.end_non_cash_balance ]
        elsif prior
          Rails.logger.info("Prior balance has non-cash component or a parity mark, falling back to full recalculation")
        else
          Rails.logger.info("No persisted balance found for #{@window_start_date - 1}, falling back to full recalculation")
        end

        @fell_back = true
      end

      opening_starting_balances
    end

    # Returns true when the account has entries in currencies other than the
    # account currency, or when the account currency differs from the family
    # currency. In either case, balance calculations depend on exchange rates
    # that may have been missing (fallback_rate: 1) on a prior sync and later
    # imported — so we must do a full recalculation to pick them up.
    def multi_currency_account?
      account.entries.excluding_pending.where.not(currency: account.currency).exists? ||
        account.currency != account.family.currency
    end

    def opening_starting_balances
      # When the window starts before the opening anchor (a reconciliation or
      # other entry was backfilled with a date earlier than the anchor), we have
      # no known balance for that earlier start date. Seed flat at zero — the
      # earliest reconciliation and the opening anchor each reset the absolute
      # balance on their own dates via the valuation-override path, so the seed
      # only affects the pre-anchor opening day's adjustment, not later totals.
      return [ 0, 0 ] if calculation_start_date < account.opening_anchor_date

      cash = derive_cash_balance_on_date_from_total(
        total_balance: account.opening_anchor_balance,
        date: account.opening_anchor_date
      )
      [ cash, account.opening_anchor_balance - cash ]
    end

    # The balance record for the day immediately before the incremental window.
    def prior_balance
      account.balances
        .where(currency: account.currency)
        .find_by(date: @window_start_date - 1)
    end

    # Cash anchors rebase against the full ledger total, so anchored accounts load every entry.
    def sync_cache
      @sync_cache ||= Balance::SyncCache.new(account, start_date: (@window_start_date if incremental? && !account.accounting_start_date))
    end

    def calc_start_date
      incremental? ? @window_start_date : calculation_start_date
    end

    def calc_end_date
      # Scheduled entries and future holdings only enter the calculation once
      # their dates arrive.
      last_entry = account.entries.excluding_pending.where(date: ..Date.current).maximum(:date)
      last_holding = account.holdings.through_today.where(superseded: false).maximum(:date)
      [ last_entry, last_holding ].compact.max || Date.current
    end

    # Negative entries amount on an "asset" account means, "account value has increased"
    # Negative entries amount on a "liability" account means, "account debt has decreased"
    # Positive entries amount on an "asset" account means, "account value has decreased"
    # Positive entries amount on a "liability" account means, "account debt has increased"
    def signed_entry_flows(entries)
      if account.loan? && entries.any? && (change = loan_principal_change(entries.first.date))
        return change.net
      end

      entry_flows = entries.sum(&:amount)
      account.asset? ? -entry_flows : entry_flows
    end

    # Derives cash balance, starting from the start-of-day, applying entries in forward to get the end-of-day balance
    def derive_end_cash_balance(start_cash_balance:, date:)
      derive_cash_balance(start_cash_balance, date)
    end

    # Derives non-cash balance, starting from the start-of-day, applying entries in forward to get the end-of-day balance
    def derive_end_non_cash_balance(start_non_cash_balance:, date:)
      derive_non_cash_balance(start_non_cash_balance, date, direction: :forward)
    end
end
