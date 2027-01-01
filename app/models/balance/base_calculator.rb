class Balance::BaseCalculator
  # How far apart two quantities of one position may be across a split's rounding.
  SPLIT_QTY_TOLERANCE = BigDecimal("1e-12")

  attr_reader :account

  def initialize(account)
    @account = account
  end

  def calculate
    raise NotImplementedError, "Subclasses must implement this method"
  end

  # The earliest date balances should be materialized for.
  #
  # Normally this is the opening anchor date, which our system keeps at or
  # before the oldest entry. But an entry (most commonly a backfilled
  # reconciliation Valuation) can be created with a date EARLIER than the
  # opening anchor — the reconciliation path does not move the anchor back.
  # When that happens the anchor date alone would clip all pre-anchor entries
  # out of the balance series (they'd be stored but never materialized into
  # Balance rows, leaving the net-worth chart empty before the anchor).
  #
  # Bounding on min(opening_anchor_date, oldest_entry_date) ensures those
  # earlier entries are included. The opening anchor and any reconciliation
  # still reset the absolute balance on their own dates via the
  # valuation-override path, so extending the window backward is safe.
  #
  # Public so Balance::Materializer can use the same lower bound when deciding
  # which balances to preserve during an incremental purge.
  #
  # Memoized: this is read multiple times per sync (calc bound + both purge
  # branches) and the underlying MIN(date) is a non-trivial scan on accounts
  # with large entry histories. Calculator instances are per-sync, so there is
  # no staleness concern.
  # Clamped at Date.current: when an account's only entries are scheduled
  # (future-dated) and it has no opening anchor yet, Account#opening_anchor_date
  # falls back to (oldest entry date - 1 day), which can itself land in the
  # future. Without the clamp, calc_start_date would exceed calc_end_date
  # (which never extends past today -- see Balance::ForwardCalculator) and the
  # calculation would silently produce zero balance rows instead of a
  # Date.current baseline.
  def calculation_start_date
    @calculation_start_date ||= [ account.opening_anchor_date, account.entries.excluding_pending.minimum(:date), Date.current ].compact.min
  end

  private
    def sync_cache
      @sync_cache ||= Balance::SyncCache.new(account)
    end

    def loan_principal_change(date)
      loan_principal_payments&.change_for(date)
    end

    # The balance change a loan's payment actually makes when interest is
    # taken out first. A sync is background work with no `Current.user`, so the
    # family rollup is the right preview check: one opted-in member enables the
    # recalculated balance for the shared account. The guide reserves the
    # per-user check for UI.
    def loan_principal_payments
      return @loan_principal_payments if defined?(@loan_principal_payments)

      @loan_principal_payments = if loan_ledger_replayable? && account.family.preview_features_enabled?
        sync_cache.loan_principal_payments(account.loan)
      end
    end

    # Whether the loan's ledger is one the principal replay walks from its
    # origination, whether or not the preview is on right now.
    def loan_ledger_replayable?
      return @loan_ledger_replayable if defined?(@loan_ledger_replayable)

      @loan_ledger_replayable = account.loan? && Loan::PrincipalPayments.applies_to?(account.loan)
    end

    def holdings_value_for_date(date)
      sync_cache.get_holdings_value(date)
    end

    # Cash taken from a total is the total less that day's holdings, so a
    # holding valued at 1:1 there skews the cash too, and every day carried on
    # from it, until the next total resets it (see #build_balance).
    def derive_cash_balance_on_date_from_total(total_balance:, date:)
      @cash_at_parity = account.balance_type == :investment && sync_cache.holdings_valued_at_parity?(date)

      if account.balance_type == :investment
        total_balance - holdings_value_for_date(date)
      elsif account.balance_type == :cash
        total_balance
      else
        0
      end
    end

    def cash_adjustments_for_date(start_cash, end_cash, net_cash_flows)
      return 0 unless account.balance_type != :non_cash

      end_cash - start_cash - net_cash_flows
    end

    def non_cash_adjustments_for_date(start_non_cash, end_non_cash, non_cash_flows)
      return 0 unless account.balance_type == :non_cash

      end_non_cash - start_non_cash - non_cash_flows
    end

    # Keeps asset/liability flow sign conventions centralized for persisted balances.
    def flows_factor
      account.classification == "asset" ? 1 : -1
    end

    # If holdings value goes from $100 -> $200 (change_holdings_value is $100)
    # And non-cash flows (i.e. "buys") for day are +$50 (net_buy_sell_value is $50)
    # That means value increased by $100, where $50 of that is due to the change in holdings value, and $50 is due to the buy/sell
    def market_value_change_on_date(date, flows)
      return 0 unless account.balance_type == :investment

      start_of_day_holdings_value = holdings_value_for_date(date.prev_day)
      end_of_day_holdings_value = holdings_value_for_date(date)

      change_holdings_value = end_of_day_holdings_value - start_of_day_holdings_value
      net_buy_sell_value = flows[:non_cash_inflows] - flows[:non_cash_outflows]

      change_holdings_value - net_buy_sell_value
    end

    # transfers: false leaves out the value of priced Transfer trades, for a
    # day whose balance does not follow from its flows.
    def flows_for_date(date, transfers: true)
      entries = sync_cache.get_entries(date)

      cash_inflows = 0
      cash_outflows = 0
      non_cash_inflows = 0
      non_cash_outflows = 0

      txn_inflow_sum = entries.select { |e| e.amount < 0 && e.transaction? }.sum(&:amount)
      txn_outflow_sum = entries.select { |e| e.amount >= 0 && e.transaction? }.sum(&:amount)

      # Separate regular trades (buy/sell, affecting holdings) from income-only
      # trades (interest/dividend with qty=0, which are cash-only events and
      # must not produce spurious non_cash_outflows in the flow breakdown).
      regular_trades = entries.select { |e| e.trade? && e.entryable.qty != 0 }
      income_trades   = entries.select { |e| e.trade? && e.entryable.qty == 0 }

      trade_cash_inflow_sum = regular_trades.select { |e| e.amount < 0 }.sum(&:amount)
      trade_cash_outflow_sum = regular_trades.select { |e| e.amount >= 0 }.sum(&:amount)

      income_inflow_sum = income_trades.select { |e| e.amount < 0 }.sum(&:amount)
      income_outflow_sum = income_trades.select { |e| e.amount >= 0 }.sum(&:amount)

      if account.balance_type == :non_cash && account.accountable_type == "Loan"
        if (change = loan_principal_change(date))
          non_cash_inflows = change.principal_paid
          non_cash_outflows = change.principal_added
        else
          non_cash_inflows = txn_inflow_sum.abs
          non_cash_outflows = txn_outflow_sum
        end
      elsif account.balance_type != :non_cash
        cash_inflows = txn_inflow_sum.abs + trade_cash_inflow_sum.abs + income_inflow_sum.abs
        cash_outflows = txn_outflow_sum + trade_cash_outflow_sum + income_outflow_sum

        # Trades are inverse (a "buy" is outflow of cash, but "inflow" of non-cash, aka "holdings")
        non_cash_outflows = trade_cash_inflow_sum.abs
        non_cash_inflows = trade_cash_outflow_sum

        # A position moved in or out without cash changes the holdings by its
        # value, which is not a market move.
        if transfers && account.balance_type == :investment
          transfer_values = regular_trades.filter_map { |e| transfer_trade_value(e) }
          non_cash_inflows += transfer_values.select(&:positive?).sum
          non_cash_outflows += transfer_values.select(&:negative?).sum.abs
        end
      end

      {
        cash_inflows: cash_inflows,
        cash_outflows: cash_outflows,
        non_cash_inflows: non_cash_inflows,
        non_cash_outflows: non_cash_outflows
      }
    end

    # A zero-amount Transfer or sweep trade moves a position without cash, so
    # its amount says nothing of its value. The holdings do: they value the position at
    # the price of the day it arrives (the row's amount per unit, see
    # `SyncCache#valued_holding_price`), so that is its value here, and the
    # day's market movement is what is left. The trade's own price counts only
    # where no holding gives one. It is a flow only where the holdings value
    # show the day's trades of that security: its priced quantity changes from
    # the day before by exactly what the day's trades add up to (a day without
    # a price counting as none held; see `SyncCache#valued_holding_qtys` for a
    # price under the stored scale). Otherwise (no price, a persisted provider
    # row that does not show the move) the holdings value does not change with
    # it, and a flow would only turn into market movement of its own size.
    #
    # A conversion inside the account (Trade#conversion_leg?) is no flow.
    #
    # Transfers in and out that cancel out on a day the account holds none
    # before or after are left out too: the holdings never show them, and
    # valued at their own prices they would only leave the difference as
    # market movement.
    def transfer_trade_value(entry)
      return nil unless entry.amount.zero?

      trade = entry.entryable
      return nil if trade.conversion_leg?(entry.source)
      return nil unless trade.cashless_transfer? && holdings_show_trades?(trade.security_id, entry.date)

      unit_price = sync_cache.valued_holding_price(trade.security_id, entry.date, qty: trade.qty)
      return (trade.qty * unit_price).round(4) if unit_price

      trade.priced_transfer_value(account.currency, date: entry.date)
    end

    # The answer is the same for every transfer of a security on a day, so the
    # day is reconciled once for all of them.
    def holdings_show_trades?(security_id, date)
      @holdings_show_trades ||= {}
      @holdings_show_trades.fetch([ security_id, date ]) do |key|
        @holdings_show_trades[key] = reconcile_holdings_with_trades(security_id, date)
      end
    end

    def reconcile_holdings_with_trades(security_id, date)
      trades = sync_cache.get_security_trades(security_id, date)
      traded_qty = trades.sum { |e| e.entryable.qty }
      start_qty, end_qty = sync_cache.valued_holding_qtys(security_id, date)
      # Trades that moved no cash (the transfers) and income booked as a trade
      # (quantity zero) do not count against the cancel-out; a buy and a sale
      # that net to no shares leave it standing.
      cash_moving_qty = trades.reject { |e| e.amount.zero? || e.entryable.qty.zero? }.sum { |e| e.entryable.qty }
      return false if traded_qty.zero? && start_qty.zero? && end_qty.zero? && cash_moving_qty.zero?

      # A split goes ex at the open, before the day's trades, so the stored
      # quantity of the day before is in pre-split shares. Scaling it back can
      # land a unit of the stored scale away from the day's own quantity.
      ratio = sync_cache.split_ratio(security_id, date)
      return end_qty - start_qty == traded_qty unless ratio

      (end_qty - Security::Split.scale(start_qty, ratio) - traded_qty).abs <= SPLIT_QTY_TOLERANCE
    end

    def derive_cash_balance(cash_balance, date)
      entries = sync_cache.get_entries(date)

      if account.balance_type == :non_cash
        0
      else
        cash_balance + signed_entry_flows(entries)
      end
    end

    def derive_non_cash_balance(non_cash_balance, date, direction: :forward)
      entries = sync_cache.get_entries(date)
      # Loans are a special case (loan payment reducing principal, which is non-cash)
      if account.balance_type == :non_cash && account.accountable_type == "Loan"
        non_cash_balance + signed_entry_flows(entries)
      elsif account.balance_type == :investment
        # For reverse calculations, we need the previous day's holdings
        target_date = direction == :forward ? date : date.prev_day
        holdings_value_for_date(target_date)
      else
        non_cash_balance
      end
    end

    def signed_entry_flows(entries)
      raise NotImplementedError, "Directional calculators must implement this method"
    end

    def build_balance(date:, **args)
      Balance::BalanceData.new(
        account: account,
        date: date,
        currency: account.currency,
        balance: args[:balance],
        cash_balance: args[:cash_balance],
        start_cash_balance: args[:start_cash_balance] || 0,
        start_non_cash_balance: args[:start_non_cash_balance] || 0,
        cash_inflows: args[:cash_inflows] || 0,
        cash_outflows: args[:cash_outflows] || 0,
        non_cash_inflows: args[:non_cash_inflows] || 0,
        non_cash_outflows: args[:non_cash_outflows] || 0,
        cash_adjustments: args[:cash_adjustments] || 0,
        non_cash_adjustments: args[:non_cash_adjustments] || 0,
        net_market_flows: args[:net_market_flows] || 0,
        flows_factor: flows_factor,
        holdings_valued_at_parity: account.balance_type == :investment && (sync_cache.holdings_valued_at_parity?(date) || @cash_at_parity == true)
      )
    end
end
