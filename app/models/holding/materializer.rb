# "Materializes" holdings (similar to a DB materialized view, but done at the app level)
# into a series of records we can easily query and join with other data.
class Holding::Materializer
  # Chunk upserts so the intermediate attribute-hash arrays
  # (the with-cost, without-cost and lock-state buffers) don't sit in memory
  # alongside the full @holdings collection. Reduces peak RSS during sync.
  PERSIST_BATCH_SIZE = 2_000

  # calculated_holdings: holdings a caller has already calculated for this
  # strategy, persisted in place of running the calculator again.
  # calculated_by: the calculator that produced them. Its lots are persisted
  # for the securities those holdings cover, and no others.
  # A window applies only to cash-anchored accounts; see Account#materialization_window.
  def initialize(account, strategy:, security_ids: nil, window_start_date: nil, calculated_holdings: nil, calculated_by: nil)
    if calculated_holdings && calculated_by.nil?
      raise ArgumentError, "calculated_holdings needs the calculator that produced them (calculated_by:)"
    end
    @account = account
    @strategy = strategy
    @security_ids = security_ids
    @calculated_holdings = calculated_holdings
    @calculated_by = calculated_by
    @window_start_date = window_start_date
    @position_start_dates = {}
    if account.position_tracking?
      account.account_providers.each do |link|
        adapter = link.adapter
        @position_start_dates[link.id] = adapter.position_start_date if adapter&.position_only?
      end
    end
  end

  def materialize_holdings
    calculate_holdings

    Rails.logger.info("Persisting #{@holdings.size} holdings")
    persist_holdings
    persist_lots

    if strategy == :forward && security_ids.nil?
      purge_stale_holdings
    end

    # Clean up only calculated holdings that are directly shadowed by a provider snapshot
    # on the same date and security (in any currency). Historical calculated rows for provider-linked
    # securities are still needed to derive sane balance charts between sync snapshots.
    cleanup_shadowed_calculated_holdings

    # Clear the holdings association cache (without eagerly reloading) so subsequent
    # Balance calculations rebuild from the freshly-persisted rows on demand. Using
    # `reset` instead of `reload` avoids materializing the entire collection here when
    # the next consumer (Balance::SyncCache) will iterate it anyway.
    account.holdings.reset

    @holdings
  end

  private
    attr_reader :account, :strategy, :security_ids

    def calculate_holdings
      @calculator = @calculated_by || calculator
      @holdings = @calculated_holdings || @calculator.calculate
    end

    # Lot quantities and costs come from the calculator's lot books; a derived
    # lot's cost is in the account's currency. An opening lot has no cost the
    # trades know of, except on a position no trade explains, where it takes the
    # provider's figure.
    def persist_lots
      rows = calculated_lots.flat_map do |security_id, lots|
        explained = lots.any?(&:source_id)
        stored_lots(lots).map do |lot|
          unit_cost, currency = (lot.source_id || explained) ? [ lot.unit_cost, account.currency ] : provider_unit_cost(security_id)
          lot_row(security_id, lot.source_id, qty: lot.qty, acquired_on: lot.acquired_on, unit_cost: unit_cost, currency: currency)
        end
      end
      rows += @calculator.clamped_security_ids.map { |security_id| lot_row(security_id, nil, qty: 0, clamped: true) }

      # Only the reverse walk knows the units held before the trades. Holdings
      # a caller built from trades alone are fully explained by them, so any
      # opening lot an earlier reverse walk left for them goes.
      HoldingLot.store!(account, rows, security_ids: security_ids, openings: strategy == :reverse || !@calculated_holdings.nil?)
      persist_lot_disposals
    end

    # A caller that persists only part of a calculation (the trade fallback
    # leaves out securities whose trade history is incomplete) persists the
    # lots of that part only.
    def calculated_lots
      @calculated_lots ||= begin
        lots = @calculator.lots_by_security
        if @calculated_holdings
          kept = @calculated_holdings.map(&:security_id).to_set
          lots = lots.select { |security_id, _| kept.include?(security_id) }
        end
        lots
      end
    end

    # Recorded only under fifo, so an account sold by average keeps none; its
    # disposal costs are in the account's currency, like its derived lots. The
    # calculators replay every security, so a scoped run keeps to its own.
    def persist_lot_disposals
      by_security = @calculator.lot_disposals_by_security
      by_security = by_security.slice(*security_ids) if security_ids
      rows = by_security.values.flatten.map do |disposal|
        {
          account_id: account.id, sale_entry_id: disposal.sale_id, lot_source_entry_id: disposal.lot_source_id,
          qty: disposal.qty, unit_cost: disposal.unit_cost, currency: account.currency
        }
      end

      HoldingLotDisposal.store!(account, rows, security_ids: security_ids)
    end

    # One stored lot per acquisition (and one opening lot per position). A
    # user's figure can split an acquisition into the units it covers and the
    # units it does not, each at its own cost; they are stored together at
    # their quantity-weighted cost, unknown if either piece's is.
    def stored_lots(lots)
      lots.group_by(&:source_id).map do |_source_id, pieces|
        held = pieces.select { |piece| piece.qty.positive? }
        next (held.first || pieces.first) if held.size <= 1

        qty = held.sum(BigDecimal("0"), &:qty)
        unit_cost = if held.all?(&:unit_cost)
          held.sum(BigDecimal("0")) { |piece| piece.qty * piece.unit_cost } / qty
        end
        held.first.with(qty: qty, unit_cost: unit_cost)
      end
    end

    def lot_row(security_id, source_entry_id, qty:, acquired_on: nil, unit_cost: nil, currency: account.currency, clamped: false)
      {
        account_id: account.id, security_id: security_id, source_entry_id: source_entry_id,
        origin_security_id: source_entry_id ? nil : opening_origin(security_id), acquired_on: acquired_on,
        qty: qty, unit_cost: unit_cost, currency: currency, clamped: clamped
      }
    end

    # An opening lot comes from the security the provider reports. A position
    # remapped to another security still names that one on its holdings, so a
    # reset can take the lot back there. With several provider securities
    # remapped onto one, it is the one behind the latest snapshot, which the
    # opening lot is built from.
    def opening_origin(security_id)
      @provider_security_ids ||= account.holdings
        .where.not(account_provider_id: nil)
        .order(:date, :id)
        .pluck(:security_id, :provider_security_id)
        .to_h
      @provider_security_ids[security_id] || security_id
    end

    # The latest provider cost for the security, restated for today's share count.
    def provider_unit_cost(security_id)
      date, cost_basis, currency = provider_cost_basis_snapshots[security_id].last
      return [ nil, account.currency ] unless cost_basis

      [ split_adjusted_cost_basis(cost_basis, security_id, date, Date.current), currency ]
    end

    # Persist calculated or carried holdings while respecting provider rows and basis locks.
    def persist_holdings
      return if @holdings.empty?

      current_time = Time.now

      # Load existing holdings to check locked status and source priority
      existing_holdings_map = load_existing_holdings_map
      current_calculations = if account.accounting_start_date
        existing_holdings_map.values
          .select { |holding| !holding.superseded? && (holding.materialized? || derived_position?(holding)) }
          .group_by { |holding| [ holding.security_id, holding.date ] }
      else
        {}
      end
      superseded_ids = []

      # Separate holdings into categories based on cost_basis reconciliation.
      # Use buffers that flush at PERSIST_BATCH_SIZE so peak memory is bounded
      # rather than accumulating the full upsert payload before writing.
      holdings_buffer_to_upsert_with_cost = []
      holdings_buffer_to_upsert_without_cost = []
      holdings_buffer_to_upsert_lock_state = []

      flush = ->(buf) do
        key = %w[account_id security_id date currency]
        # Repricing a snapshot keeps its provenance.
        update_columns = buf.first.keys - key - [ "materialized" ]
        account.holdings.upsert_all(buf, unique_by: key, update_only: update_columns)
        buf.clear
      end

      @holdings.each do |holding|
        key = holding_key(holding)
        existing = existing_holdings_map[key]

        # Skip provider-sourced holdings - they have authoritative data from the provider
        # (e.g., Coinbase, SimpleFIN) and should not be overwritten by calculated holdings
        if existing&.account_provider_id.present? && !derived_position?(existing)
          Rails.logger.debug(
            "Holding::Materializer - Skipping provider-sourced holding id=#{existing.id} " \
            "security_id=#{existing.security_id} date=#{existing.date}"
          )
          next
        end

        # Keep prior currency rows and their basis, but exclude them from valuation.
        current_calculations[[ holding.security_id, holding.date ]]&.each do |copy|
          superseded_ids << copy.id if copy.currency != holding.currency
        end

        if holding.snapshot && (existing.nil? || (existing.materialized? && existing.cost_basis_inherited?))
          snapshot = holding.snapshot
          # Copy the source basis until the user edits it independently on this date.
          record = existing || account.holdings.new(security_id: holding.security_id, date: holding.date, currency: holding.currency)
          record.assign_attributes(qty: holding.qty, price: holding.price, amount: holding.amount,
            cost_basis: holding.cost_basis, cost_basis_source: snapshot.cost_basis_source,
            cost_basis_locked: snapshot.cost_basis_locked, cost_basis_inherited: true)
          if record.new_record?
            record.assign_attributes(security_locked: snapshot.security_locked, provider_security_id: snapshot.provider_security_id,
              materialized: true)
          end
          record.superseded = false
          record.save! if record.changed?
          next
        end

        reconciled = Holding::CostBasisReconciler.reconcile(
          existing_holding: existing,
          incoming_cost_basis: (holding.cost_basis unless holding.snapshot),
          incoming_source: "calculated"
        )

        base_attrs = {
          "date" => holding.date,
          "currency" => holding.currency,
          "qty" => holding.qty,
          "price" => holding.price,
          "amount" => holding.amount,
          "price_at_parity" => holding.price_at_parity,
          "security_id" => holding.security_id,
          "account_id" => account.id,
          "materialized" => true,
          "superseded" => false,
          "updated_at" => current_time
        }

        if existing&.cost_basis_locked? && !existing.cost_basis_carried? && existing.cost_basis_locked_unit_cost && !holding.snapshot
          # A row the user locked shows their figure while it covers every unit
          # held. Once a trade entered later adds units, it shows the blend the
          # calculators roll forward, and stays locked to the user's figure.
          # A carried snapshot changes units only when its observation is
          # corrected, not by a trade, so it takes the plain lock below.
          holdings_buffer_to_upsert_lock_state << base_attrs.merge(
            "cost_basis" => locked_row_cost_basis(existing, holding),
            "cost_basis_source" => "manual",
            "cost_basis_locked" => true,
            "cost_basis_carried" => false
          )
          flush.call(holdings_buffer_to_upsert_lock_state) if holdings_buffer_to_upsert_lock_state.size >= PERSIST_BATCH_SIZE
        elsif existing&.cost_basis_locked? && !existing.cost_basis_carried?
          # A lock with no stated figure apart from cost_basis keeps every
          # cost_basis field as it is.
          holdings_buffer_to_upsert_without_cost << base_attrs
          flush.call(holdings_buffer_to_upsert_without_cost) if holdings_buffer_to_upsert_without_cost.size >= PERSIST_BATCH_SIZE
        elsif (carried = carried_manual_cost_basis(holding))
          # The user's figure still describes this row: nothing has traded
          # since, so it is the same units at the same cost, and stays theirs.
          # Marked carried, it is re-derived on every run rather than kept.
          holdings_buffer_to_upsert_lock_state << base_attrs.merge(
            "cost_basis" => carried,
            "cost_basis_source" => "manual",
            "cost_basis_locked" => true,
            "cost_basis_carried" => true
          )
          flush.call(holdings_buffer_to_upsert_lock_state) if holdings_buffer_to_upsert_lock_state.size >= PERSIST_BATCH_SIZE
        elsif existing&.cost_basis_carried?
          # A carry no longer holds (a trade landed since the user's figure),
          # so the row is the calculation's again.
          calculated = holding.cost_basis unless holding.cost_basis_unknown
          holdings_buffer_to_upsert_lock_state << base_attrs.merge(
            "cost_basis" => calculated,
            "cost_basis_source" => calculated && "calculated",
            "cost_basis_locked" => false,
            "cost_basis_carried" => false
          )
          flush.call(holdings_buffer_to_upsert_lock_state) if holdings_buffer_to_upsert_lock_state.size >= PERSIST_BATCH_SIZE
        elsif holding.cost_basis_unknown && clearable_calculated_basis?(existing)
          # The position took in a transfer, so it has no cost basis this app
          # can know. A nil from the calculator alone would leave the previous
          # calculated figure standing — which is the stale number reporting a
          # transferred coin as if it had been bought on arrival. Cleared, so
          # the read path falls through and answers "unknown" rather than
          # confidently wrong. A provider figure, or a manual one the user
          # still locks, is somebody's assertion about what the position cost,
          # and stays. A manual figure the user has unlocked is no longer one.
          holdings_buffer_to_upsert_with_cost << base_attrs.merge(
            "cost_basis" => nil,
            "cost_basis_source" => nil
          )
          flush.call(holdings_buffer_to_upsert_with_cost) if holdings_buffer_to_upsert_with_cost.size >= PERSIST_BATCH_SIZE
        elsif reconciled[:should_update] && reconciled[:cost_basis].present?
          # Update with new cost_basis and source
          holdings_buffer_to_upsert_with_cost << base_attrs.merge(
            "cost_basis" => reconciled[:cost_basis],
            "cost_basis_source" => reconciled[:cost_basis_source]
          )
          flush.call(holdings_buffer_to_upsert_with_cost) if holdings_buffer_to_upsert_with_cost.size >= PERSIST_BATCH_SIZE
        else
          # No new calculated value — fall back to the most recent provider
          # cost_basis for this security on or before the holding date.
          # Calculated/manual values outrank a provider carry-forward.
          existing_source = existing&.cost_basis_source
          preserve_existing = existing&.cost_basis.present? && %w[calculated manual].include?(existing_source)

          if preserve_existing
            holdings_buffer_to_upsert_without_cost << base_attrs
            flush.call(holdings_buffer_to_upsert_without_cost) if holdings_buffer_to_upsert_without_cost.size >= PERSIST_BATCH_SIZE
          else
            carried = carry_forward_provider_cost_basis(holding)

            if carried && (existing&.cost_basis != carried || existing_source != "provider")
              holdings_buffer_to_upsert_with_cost << base_attrs.merge(
                "cost_basis" => carried,
                "cost_basis_source" => "provider"
              )
              flush.call(holdings_buffer_to_upsert_with_cost) if holdings_buffer_to_upsert_with_cost.size >= PERSIST_BATCH_SIZE
            else
              # No cost_basis to set, or existing is better - don't touch cost_basis fields
              holdings_buffer_to_upsert_without_cost << base_attrs
              flush.call(holdings_buffer_to_upsert_without_cost) if holdings_buffer_to_upsert_without_cost.size >= PERSIST_BATCH_SIZE
            end
          end
        end
      end

      # Flush remaining items in each buffer
      flush.call(holdings_buffer_to_upsert_with_cost) unless holdings_buffer_to_upsert_with_cost.empty?
      flush.call(holdings_buffer_to_upsert_without_cost) unless holdings_buffer_to_upsert_without_cost.empty?
      flush.call(holdings_buffer_to_upsert_lock_state) unless holdings_buffer_to_upsert_lock_state.empty?
      superseded_ids.each_slice(PERSIST_BATCH_SIZE) do |ids|
        account.holdings.where(id: ids).update_all(superseded: true)
      end
    end

    # The journal can restate a position-only provider's rows from its start date.
    def derived_position?(holding)
      starts_on = @position_start_dates[holding.account_provider_id]
      starts_on.present? && holding.date >= starts_on
    end

    def locked_row_cost_basis(existing, holding)
      locked_qty = existing.cost_basis_locked_qty
      covered = locked_qty.nil? || holding.qty <= locked_qty
      return existing.cost_basis_locked_unit_cost if covered && !entered_since_lock?(existing)

      holding.cost_basis unless holding.cost_basis_unknown
    end

    # The figure of the latest earlier row the user locked for this position,
    # while the row holds the same units with no trade since; nil otherwise.
    # Once a trade moves the position on, the calculators roll forward from
    # that figure instead, and the row is theirs.
    def carried_manual_cost_basis(holding)
      anchor = manual_cost_basis_anchors[[ holding.security_id, holding.currency ]]&.reverse_each&.find { |row| row.date < holding.date }
      return unless anchor && anchor_qty(anchor) == holding.qty
      # Units beyond those the figure was set for keep their own cost.
      return if anchor.cost_basis_locked_qty && anchor_qty(anchor) > anchor.cost_basis_locked_qty
      return if entered_since_lock?(anchor)

      dates = trade_dates_by_security[holding.security_id]
      next_trade = dates.bsearch { |date| date > anchor.date }
      return if next_trade && next_trade <= holding.date

      anchor.cost_basis_locked_unit_cost || anchor.cost_basis
    end

    # The units held on the lock's date as this run works them out, since a
    # trade entered on or before that date changes them from the stored row.
    def anchor_qty(anchor)
      @holdings_by_key ||= @holdings.index_by { |holding| holding_key(holding) }
      @holdings_by_key[holding_key(anchor)]&.qty || anchor.qty
    end

    # The user's own locks, oldest first, by position. A lock on a row in
    # another currency than the position's calculated rows carries only
    # within that currency.
    def manual_cost_basis_anchors
      @manual_cost_basis_anchors ||= account.holdings
        .where(cost_basis_locked: true, cost_basis_carried: false)
        .where("COALESCE(holdings.cost_basis_locked_unit_cost, holdings.cost_basis) IS NOT NULL")
        .order(:date).group_by { |row| [ row.security_id, row.currency ] }
    end

    # Each security's trade dates, sorted. A qty 0 trade (a dividend or fee)
    # moves no units, as the calculators treat it, so it does not end a carry.
    # Whether a trade entered after the user set this lock is dated on or
    # before its date. Equal quantities then hide that some held units are
    # not the ones the figure was set for, so the calculators' figure, which
    # restated only the units the lock still covers, is the row's.
    def entered_since_lock?(lock)
      return false unless lock.cost_basis_locked_at

      @trades_entered_by_security ||= account.entries.where(entryable_type: "Trade")
        .joins("INNER JOIN trades ON trades.id = entries.entryable_id")
        .where.not(trades: { qty: 0 })
        .pluck("trades.security_id", "entries.date", "entries.created_at")
        .group_by(&:first)
      @trades_entered_by_security.fetch(lock.security_id, []).any? do |_, date, created_at|
        date <= lock.date && created_at > lock.cost_basis_locked_at
      end
    end

    def trade_dates_by_security
      @trade_dates_by_security ||= account.entries.where(entryable_type: "Trade")
        .joins("INNER JOIN trades ON trades.id = entries.entryable_id")
        .where.not(trades: { qty: 0 })
        .order("entries.date").pluck("trades.security_id", "entries.date")
        .each_with_object(Hash.new { |h, k| h[k] = [] }) { |(security_id, date), dates| dates[security_id] << date }
    end

    # Clearable unless there is nothing to clear or somebody still asserts the
    # figure: a provider's, or a manual one the user keeps locked. A manual
    # figure on a row the user has unlocked (`Holding#unlock_cost_basis!`
    # leaves the figure and its source in place) is clearable.
    def clearable_calculated_basis?(existing)
      return false if existing.nil? || existing.cost_basis.blank?

      existing.cost_basis_source.nil? || existing.cost_basis_source == "calculated" ||
        (existing.cost_basis_source == "manual" && !existing.cost_basis_locked?)
    end

    # Preload dated rows whose provider priority or locked basis affects reconciliation.
    def load_existing_holdings_map
      # Load holdings that might affect reconciliation:
      # - Locked holdings (must preserve their cost_basis)
      # - Holdings with a source (need to check priority)
      # - Provider-sourced holdings (must not be overwritten)
      # - Anything carrying a cost_basis at all, source or not. A row with a
      #   figure and no source was invisible here, so the transfer clearing
      #   below saw `existing` as nil and left the stale basis standing —
      #   exactly the rows least able to justify the number they hold.
      # Only rows inside the window can match a calculated holding.
      if account.accounting_start_date
        scope = @window_start_date ? account.holdings.where(date: @window_start_date..) : account.holdings
        return scope.index_by { |h| holding_key(h) }
      end

      account.holdings
        .where(cost_basis_locked: true)
        .or(account.holdings.where.not(cost_basis_source: nil))
        .or(account.holdings.where.not(account_provider_id: nil))
        .or(account.holdings.where.not(cost_basis: nil))
        .index_by { |h| holding_key(h) }
    end

    # Hide calculated holdings that collide with an authoritative provider snapshot
    # for the same security and date. Keep the stored basis on anchored accounts.
    # Currency is not part of the match: providers can report a position in its own currency while
    # calculated rows are always in the account currency, and keeping both counts the position twice.
    #
    # The provider rows are read first and the calculated rows deleted one security at a time.
    # Matching each calculated row against the account's rows in one correlated query is planned
    # from statistics that predate the rows this sync just inserted, so on a first sync of a long
    # history the planner can choose a nested loop over the whole account for every row.
    def cleanup_shadowed_calculated_holdings
      provider_dates = account.holdings
        .where.not(account_provider_id: nil)
        .where(superseded: false)
        .distinct
        .pluck(:security_id, :date)
        .group_by(&:first)

      anchored = account.accounting_start_date.present?
      candidates = account.holdings.where(account_provider_id: nil)
      candidates = candidates.where(materialized: true, superseded: false) if anchored
      shadowed_count = provider_dates.sum do |security_id, rows|
        shadowed = candidates.where(security_id: security_id, date: rows.map(&:last))
        anchored ? shadowed.update_all(superseded: true) : shadowed.delete_all
      end

      Rails.logger.info("Cleaned up #{shadowed_count} calculated holdings shadowed by provider snapshots") if shadowed_count > 0
    end

    def holding_key(holding)
      [ holding.account_id || account.id, holding.security_id, holding.date, holding.currency ]
    end

    # Returns the most recent provider-supplied cost_basis for the given holding's
    # security on or before its date, converted to the holding's currency.
    # Used to backfill calculated rows past the provider's last snapshot so
    # reports keep showing trend data.
    #
    # Provider and calculated rows can be denominated in different currencies
    # (e.g., IBKR reports USD holdings while the reverse calculator converts to
    # the account's base currency). When they differ, the cost_basis is converted
    # at the snapshot date — the same convention ReverseCalculator uses for trade
    # prices — so the result is consistent with trade-derived cost_basis values.
    def carry_forward_provider_cost_basis(holding)
      snapshots = provider_cost_basis_snapshots[holding.security_id]
      return nil if snapshots.blank?

      result = nil
      snapshots.each do |snap_date, cost_basis, snap_currency|
        break if snap_date > holding.date
        result = [ cost_basis, snap_currency, snap_date ]
      end
      return nil unless result

      cost_basis, snap_currency, snap_date = result
      cost_basis = split_adjusted_cost_basis(cost_basis, holding.security_id, snap_date, holding.date)
      return cost_basis if snap_currency == holding.currency

      Money.new(cost_basis, snap_currency).exchange_to(holding.currency, date: snap_date).amount
    rescue Money::ConversionError
      nil
    end

    # The snapshot's per-share cost, restated for the share count the holding
    # is on.
    #
    # The figure carried forward is per share, and a split changes how many
    # shares the same money bought: a $100 basis across a 2-for-1 split is $50
    # a share afterwards, on twice as many shares, for the same $1,000 total.
    # Carried across unchanged it doubled every position's recorded cost, and
    # every gain and return computed from it, without anything looking wrong.
    def split_adjusted_cost_basis(cost_basis, security_id, snap_date, holding_date)
      factor = cumulative_split_factor(security_id, snap_date, holding_date)
      return cost_basis if factor == 1

      Security::Split.unscale(cost_basis, factor)
    end

    def cumulative_split_factor(security_id, from, to)
      return Rational(1) if from.nil? || to.nil? || from >= to

      splits_by_security[security_id].reduce(Rational(1)) do |factor, split|
        next factor unless split.ex_date > from && split.ex_date <= to

        factor * split.ratio
      end
    end

    # Lots can exist for a security with no calculated holdings (an old
    # snapshot and no market prices), and they read the same provider costs
    # and splits as the holdings do.
    def costed_security_ids
      @costed_security_ids ||= (@holdings.map(&:security_id) | calculated_lots.keys)
    end

    def splits_by_security
      @splits_by_security ||= Security::Split
        .where(security_id: costed_security_ids)
        .order(:ex_date)
        .group_by(&:security_id)
        .tap { |grouped| grouped.default = [] }
    end

    def provider_cost_basis_snapshots
      @provider_cost_basis_snapshots ||= begin
        account.holdings
          .where.not(account_provider_id: nil)
          .where.not(cost_basis: nil)
          .where(security_id: costed_security_ids)
          .order(:date) # ascending required: carry_forward_provider_cost_basis scans and breaks on snap_date > holding.date
          .pluck(:security_id, :currency, :date, :cost_basis)
          .each_with_object(Hash.new { |h, k| h[k] = [] }) do |(security_id, currency, date, cost_basis), memo|
            memo[security_id] << [ date, cost_basis, currency ]
          end
      end
    end

    def purge_stale_holdings
      providerless_holdings = account.holdings.where(account_provider_id: nil)
      # A change of time zone can leave a calculated row dated after today.
      # Snapshots and older rows of unknown origin may have come from an import.
      providerless_holdings.where(materialized: true, date: Date.current.next_day..).delete_all
      return if account.accounting_start_date

      portfolio_security_ids = account.trades.distinct.pluck(:security_id)
      historical_holdings = providerless_holdings.through_today
      if portfolio_security_ids.empty?
        Rails.logger.info("Clearing non-provider holdings (no securities from trades)")
        historical_holdings.delete_all
      else
        deleted_count = historical_holdings.delete_by("date < ? OR security_id NOT IN (?)", account.start_date, portfolio_security_ids)
        Rails.logger.info("Purged #{deleted_count} stale holdings") if deleted_count > 0
      end
    end

    def calculator
      if strategy == :reverse
        portfolio_snapshot = Holding::PortfolioSnapshot.new(account)
        Holding::ReverseCalculator.new(account, portfolio_snapshot: portfolio_snapshot, security_ids: security_ids)
      else
        Holding::ForwardCalculator.new(account, security_ids: security_ids, window_start_date: @window_start_date,
          position_start_dates: @position_start_dates)
      end
    end
end
