class Balance::Materializer
  # Upsert in chunks so that the intermediate attribute-hash array doesn't sit
  # in memory alongside the full @balances array. Reduces peak RSS during sync
  # for accounts with multi-year history.
  PERSIST_BATCH_SIZE = 2_000

  attr_reader :account, :strategy, :security_ids

  def initialize(account, strategy:, security_ids: nil, window_start_date: nil)
    @account = account
    @strategy = strategy
    @security_ids = security_ids
    @window_start_date = window_start_date
  end

  def materialize_balances
    Balance.transaction do
      # Every materialization of an account -- a sync, or a lot edit's
      # restatement -- locks the account row before writing anything, so two of
      # them serialise in one lock order rather than deadlocking on each other's
      # holding rows.
      account.lock!
      if scoped_forward_run?
        @scope_reaches_today = balance_past_holdings?
        @behind_today = @scope_reaches_today ? security_ids_behind_today : []
      end
      @had_derived_position = derived_position?
      @had_calculated_position = calculated_position?
      clear_derived_holdings
      materialize_holdings
      rebuild_behind_today(@behind_today) if @behind_today.present?
      materialize_holdings_behind_today
      calculate_balances

      Rails.logger.info("Persisting #{@balances.size} balances")
      persist_balances

      purge_stale_balances

      if strategy == :forward
        update_account_info
      elsif holdings_from_trades?
        update_cash_balance
      elsif @had_derived_position
        account.update!(cash_balance: account.balance)
      end
    end
  end

  private
    # A forward run scoped to some securities writes rows through today for
    # those only, and balances sum every row on a date. If another security's
    # rows stop before today (the last full sync was an earlier day), the total
    # would drop it, so the run takes those securities in too. It stays a scoped
    # run: purging stale holdings is left to a full one.
    # A purchase saved before its first sync has no rows yet, while the day's
    # cash already has it taken out, so it is taken in as well.
    # A run that adds no later balance day leaves the totals as they were.
    def security_ids_behind_today
      held = account.holdings.select(:security_id)
      traded = account.trades.where(entries: { date: ..Date.current }).select(:security_id)
      current = account.holdings.where(date: Date.current..).select(:security_id)

      Security.where(id: held).or(Security.where(id: traded))
        .where.not(id: security_ids)
        .where.not(id: current)
        .pluck(:id)
    end

    # The holdings calculator writes a row for a traded security on every day it
    # has a price, held or not, so a scoped security whose only trade is still
    # to come can get a row for today after all. That gives today a balance, so
    # the securities behind today are rebuilt through today as well.
    def materialize_holdings_behind_today
      return unless scoped_forward_run? && !@scope_reaches_today
      return unless @holdings.any? { |holding| holding.date >= Date.current }

      behind = security_ids_behind_today
      return if behind.empty?

      rebuild_behind_today(behind)
    end

    # The other securities are rebuilt without asking the exchange rate
    # provider: each price converts at the stored rate the app would show, and
    # one with no usable stored rate at all is kept at 1:1 and marked. Their
    # trade costs and locked figures convert the same way, unless a trade
    # carries its own rate. For a foreign-currency trade entered since the
    # last sync that can be the nearest stored rate rather than the trade
    # day's, and with no stored rate its cost is unknown, until the next full
    # sync converts it on its own day.
    # This applies to every day the rebuild rewrites, which can be before
    # the last stored day.
    # Their rows up to the last sync stand, so the rebuild writes from the
    # earliest of their last stored days on, or from the first earlier day
    # whose stored row writing would change, whatever changed it, or from a
    # locked row before that day (see Holding::Materializer).
    def rebuild_behind_today(ids)
      ExchangeRate.with_stored_rates_only do
        Holding::Materializer.new(account, strategy: :forward, security_ids: ids,
                                  holdings_from: rebuild_from(ids)).materialize_holdings
      end
    end

    # The first day the rebuild writes, or nil for every day. A traded
    # security with rows gives its last stored day. A traded security with no
    # rows yet, such as a purchase saved before its first sync, gives the
    # earlier of its first stored price and its first trade that moves units,
    # since its first row can come no sooner. A security that has neither
    # through today gets no row from the calculator, and nor does a held
    # security with no trades, so neither gives a day.
    def rebuild_from(ids)
      traded = account.trades.where(security_id: ids).distinct.pluck(:security_id)
      last_days = account.holdings.where(security_id: traded, account_provider_id: nil).group(:security_id).maximum(:date)
      unrowed = traded - last_days.keys
      first_days = if unrowed.any?
        priced = Security::Price.where(security_id: unrowed, date: account.start_date..Date.current).group(:security_id).minimum(:date)
        moved = account.trades.where(security_id: unrowed, entries: { date: ..Date.current }).where.not(qty: 0)
          .group(:security_id).minimum("entries.date")
        priced.merge(moved) { |_, price_day, trade_day| [ price_day, trade_day ].min }
      else
        {}
      end

      [ *last_days.values, *first_days.values ].min
    end

    def scoped_forward_run?
      strategy == :forward && !security_ids.nil?
    end

    # Whether this run gives a day after the last holding rows a balance.
    # Balances run through the latest entry or holding row. A security in
    # scope traded on or before today gets a row for today from this run. The
    # exception is one with no price whose trades move no units, such as
    # income alone. It is counted anyway, which only rebuilds the others
    # through today, as a full sync would. An entry after the last rows also
    # gives a later day a balance.
    def balance_past_holdings?
      last_row = account.holdings.maximum(:date)
      return false unless last_row

      # A trade dated after today gives its security no row for today.
      account.trades.where(security_id: security_ids, entries: { date: ..Date.current }).exists? ||
        last_row >= Date.current ||
        account.entries.excluding_pending.where(date: last_row.next_day..Date.current).exists?
    end

    # The reverse holdings calculator works back from a provider's holdings
    # snapshot. A linked account whose provider sends balances but no positions
    # has none, so its recorded trades would never become holdings. Those come
    # from the trades instead, as for a manual account, while the balance stays
    # anchored on the provider's figure. A security whose trade history is
    # incomplete stays on the reverse path, as it would without the fallback.
    def materialize_holdings
      unless holdings_from_trades?
        @holdings = Holding::Materializer.new(account, strategy: strategy, security_ids: security_ids).materialize_holdings
        return
      end

      built = trade_built_holdings.reject { |holding| incomplete_security_ids.include?(holding.security_id) }
      built = built.select { |holding| security_ids.include?(holding.security_id) } if security_ids
      @holdings = Holding::Materializer.new(
        account, strategy: :forward, security_ids: security_ids, calculated_holdings: built, calculated_by: trade_calculator
      ).materialize_holdings

      reverse_ids = incomplete_security_ids_in_scope
      Holding::Materializer.new(account, strategy: :reverse, security_ids: reverse_ids).materialize_holdings if reverse_ids.any?
    end

    # True when at least one traded security builds from its trades, or when
    # there are no trades left, so the fallback's own rows are purged.
    def holdings_from_trades?
      return @holdings_from_trades if defined?(@holdings_from_trades)

      @holdings_from_trades = trade_fallback_eligible? && (
        !account.trades.exists? ||
        (account.trades.distinct.pluck(:security_id) - incomplete_security_ids.to_a).any?
      )
    end

    def trade_fallback_eligible?
      strategy == :reverse && account.latest_provider_holdings_snapshot_date.nil?
    end

    # The forward calculation over the whole account, run once per
    # materialization: it decides which securities are complete and supplies
    # their holdings.
    def trade_built_holdings
      @trade_built_holdings ||= account.trades.exists? ? trade_calculator.calculate : []
    end

    def trade_calculator
      @trade_calculator ||= Holding::ForwardCalculator.new(account)
    end

    # A provider's trade history can begin after a position was opened (Plaid
    # sends at most two years), so a sell can arrive without its buy. Built from
    # zero that goes negative, on the latest day or on any day before a later
    # buy. Read from the forward calculator itself, not a sum of trade
    # quantities, so a split between trades is applied. Judged per security:
    # one security's gap says nothing about another's history.
    def incomplete_security_ids
      @incomplete_security_ids ||= trade_built_holdings.select { |holding| holding.qty.negative? }.map(&:security_id).to_set
    end

    def incomplete_security_ids_in_scope
      ids = incomplete_security_ids.to_a
      security_ids ? ids & security_ids : ids
    end

    # Whether a linked account without a provider snapshot holds a position
    # this fallback built: a latest non-provider row with a quantity. Read
    # before materializing, whichever way the fallback then goes. The reverse
    # path's own rows end at zero, so they do not count.
    def derived_position?
      strategy == :reverse && account.latest_provider_holdings_snapshot_date.nil? && account.current_holdings.exists?
    end

    # Any non-provider row with a quantity, on any day. Wider than
    # derived_position?: a position the fallback built and then closed ends on
    # a zero row that current_holdings leaves out, yet the cash it wrote came
    # from a day the position was open. Read only once no trade is left, where
    # the purge clears these rows and nothing is left for cash to exclude.
    def calculated_position?
      strategy == :reverse && account.latest_provider_holdings_snapshot_date.nil? &&
        account.holdings.where(account_provider_id: nil).where.not(qty: 0).exists?
    end

    # Where the fallback stands aside for a position it had built, the reverse
    # path would read that position back as the provider's snapshot and keep
    # it. Clearing the rows first leaves the account as it reads without the
    # fallback: the whole account when no security builds from trades (cash
    # then goes back to the provider's balance), otherwise only the securities
    # with incomplete history.
    #
    # A row with a locked cost basis carries a figure the user entered, which
    # nothing can rebuild. It stays, at a zero quantity so it reads as no
    # position, and the rows later written onto its date keep that figure.
    def clear_derived_holdings
      scope = account.holdings.where(account_provider_id: nil)
      if holdings_from_trades?
        ids = incomplete_security_ids_in_scope
        return if ids.empty?

        scope = scope.where(security_id: ids)
      else
        return unless @had_derived_position

        # A run scoped to some securities clears only theirs.
        scope = scope.where(security_id: security_ids) if security_ids
      end

      scope.where(cost_basis_locked: true).update_all(qty: 0, amount: 0, updated_at: Time.current)
      scope.where(cost_basis_locked: false).delete_all
      account.holdings.reset
    end

    # The provider set cash_balance to the whole balance, as it sent no
    # holdings. Once holdings come from trades, cash is what they leave of the
    # provider's balance. Only cash is written: the balance stays the provider's.
    # When the last trade goes, the purge has cleared the position it built, so
    # cash is the provider's whole balance again. An account that never had a
    # calculated holding keeps the provider's cash untouched.
    def update_cash_balance
      unless account.trades.exists?
        account.update!(cash_balance: account.balance) if @had_derived_position || @had_calculated_position
        return
      end

      current_balance = account.balances
        .where(currency: account.currency)
        .where(date: ..Date.current)
        .order(date: :desc)
        .first
      return unless current_balance

      Rails.logger.info("Cash balance set from trade-derived holdings for account #{account.id}")
      account.update!(cash_balance: current_balance.end_cash_balance)
    end

    def update_account_info
      # Query fresh balance from DB to get generated column values.
      # Excludes future-dated rows defensively: purge_stale_balances should
      # already remove any balance row beyond the freshly calculated range,
      # but if a scheduled (future-dated) row ever survives (e.g. a race
      # between overlapping incremental syncs), account.balance must never
      # surface it as the *current* balance. See Entry#scheduled?.
      current_balance = account.balances
        .where(currency: account.currency)
        .where(date: ..Date.current)
        .order(date: :desc)
        .first

      if current_balance
        calculated_balance = current_balance.end_balance
        calculated_cash_balance = current_balance.end_cash_balance
      else
        # Fallback if no balance exists
        calculated_balance = 0
        calculated_cash_balance = 0
      end

      Rails.logger.info("Balance update: cash=#{calculated_cash_balance}, total=#{calculated_balance}")

      account.update!(
        balance: calculated_balance,
        cash_balance: calculated_cash_balance
      )
    end

    def calculate_balances
      @balances = calculator.calculate
    end

    def persist_balances
      current_time = Time.now
      @balances.each_slice(PERSIST_BATCH_SIZE) do |slice|
        account.balances.upsert_all(
          slice.map { |b| b.to_h.except(:account).transform_keys(&:to_s).merge("updated_at" => current_time) },
          unique_by: %i[account_id date currency]
        )
      end
    end

    def purge_stale_balances
      if @balances.empty?
        # In incremental forward-sync, even when no balances were calculated for the window
        # (e.g. window_start_date is beyond the last entry), purge stale tail records that
        # now fall beyond the prior-balance boundary so orphaned future rows are cleaned up.
        if strategy == :forward && calculator.incremental? && calculator.calculation_start_date <= @window_start_date - 1
          deleted_count = account.balances.delete_by(
            "date < ? OR date > ?",
            calculator.calculation_start_date,
            @window_start_date - 1
          )
          Rails.logger.info("Purged #{deleted_count} stale balances") if deleted_count > 0
        end
        return
      end

      oldest_balance, newest_balance = @balances.minmax_by(&:date)
      newest_calculated_balance_date = newest_balance.date

      # In incremental forward-sync mode the calculator only recalculates from
      # window_start_date onward, so balances before that date are still valid.
      # Use calculation_start_date as the lower purge bound to preserve them —
      # this is the same lower bound the calculator uses, so pre-anchor balances
      # (from entries dated before the opening anchor) are not deleted.
      # We ask the calculator whether it actually ran incrementally — it may have
      # fallen back to a full recalculation, in which case we use the normal bound.
      oldest_valid_date = if strategy == :forward && calculator.incremental?
        calculator.calculation_start_date
      else
        oldest_balance.date
      end

      deleted_count = account.balances.delete_by("date < ? OR date > ?", oldest_valid_date, newest_calculated_balance_date)
      Rails.logger.info("Purged #{deleted_count} stale balances") if deleted_count > 0
    end

    def calculator
      @calculator ||= if strategy == :reverse
        Balance::ReverseCalculator.new(account)
      else
        Balance::ForwardCalculator.new(account, window_start_date: @window_start_date)
      end
    end
end
