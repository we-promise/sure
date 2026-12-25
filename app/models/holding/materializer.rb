# "Materializes" holdings (similar to a DB materialized view, but done at the app level)
# into a series of records we can easily query and join with other data.
class Holding::Materializer
  # Chunk upserts so the intermediate attribute-hash arrays
  # (the with-cost, without-cost and lock-state buffers) don't sit in memory
  # alongside the full @holdings collection. Reduces peak RSS during sync.
  PERSIST_BATCH_SIZE = 2_000

  # A stored row, as much of it as writing a calculated holding over it reads.
  StoredRow = Struct.new(:security_id, :date, :currency, :qty, :price, :amount, :price_at_parity, :cost_basis,
                         :cost_basis_source, :cost_basis_locked, :cost_basis_carried, :cost_basis_locked_unit_cost,
                         :cost_basis_locked_qty, :cost_basis_locked_at, :replaceable) do
    def account_provider_id = nil
    def cost_basis_locked? = cost_basis_locked
    def cost_basis_carried? = cost_basis_carried
    def cost_basis_replaceable_by?(source) = replaceable.cost_basis_replaceable_by?(source)
  end

  # The columns a write sets, apart from the ones that say which row it is.
  WRITTEN_COLUMNS = %w[qty price amount price_at_parity cost_basis cost_basis_source cost_basis_locked cost_basis_carried].freeze

  # calculated_holdings: holdings a caller has already calculated for this
  # strategy, persisted in place of running the calculator again.
  # calculated_by: the calculator that produced them. Its lots are persisted
  # for the securities those holdings cover, and no others.
  # holdings_from: a forward run writes holding rows from this day on and
  # leaves earlier ones as they are. It starts earlier when writing an
  # earlier day's calculated row would change its stored one, and no later
  # than the latest locked row before the day it starts. Every row and lot
  # still comes from the calculation over every trade.
  def initialize(account, strategy:, security_ids: nil, calculated_holdings: nil, calculated_by: nil, holdings_from: nil)
    if calculated_holdings && calculated_by.nil?
      raise ArgumentError, "calculated_holdings needs the calculator that produced them (calculated_by:)"
    end

    @account = account
    @strategy = strategy
    @security_ids = security_ids
    @calculated_holdings = calculated_holdings
    @calculated_by = calculated_by
    @holdings_from = holdings_from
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

    # Also remove non-provider rows on the provider's latest snapshot date for securities
    # that appear in the provider snapshot. The provider snapshot is authoritative for
    # those securities on that day, even when it is denominated in a different currency
    # than the account or the reverse-calculated holdings.
    cleanup_stale_calculated_rows_on_latest_provider_snapshot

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
      @holdings = if @calculated_holdings
        @calculated_holdings
      elsif @holdings_from && strategy == :forward
        # Every row is compared as it would be written, so the full
        # calculation stands in for the rows until the first day is known.
        @holdings = @calculator.calculate
        @holdings_by_key = @holdings.index_by { |holding| holding_key(holding) } if manual_cost_basis_anchors.any?
        @written_from = first_day_written(@holdings)
        @holdings.select { |holding| holding.date >= @written_from }
      else
        @calculator.calculate
      end
    end

    # The day asked, or the first day before it whose stored row is not the
    # one writing the calculation's row would leave. A row the run writes can
    # also carry the user's figure from an earlier locked row, and checks it
    # against the units worked out for that row's day. So the run also starts
    # no later than the latest locked row before that day.
    def first_day_written(calculated)
      from = [ @holdings_from, first_stale_day(calculated, before: @holdings_from) ].compact.min
      anchors = manual_cost_basis_anchors
      anchors = anchors.select { |(security_id, _), _| security_ids.include?(security_id) } if security_ids
      anchor_dates = anchors.values.filter_map { |rows| rows.reverse_each.find { |row| row.date < from }&.date }
      [ from, *anchor_dates ].min
    end

    # The first day before `before` with a calculated row that has no stored
    # row, or whose stored row writing it would change, or nil. A stored row
    # with no calculated one counts for nothing, since writing rows does not
    # remove it, and nor does a day a provider's row covers, whose calculated
    # row is removed after writing. Each security's rows are checked in date
    # order up to the earliest stale day found so far.
    def first_stale_day(calculated, before:)
      earlier = calculated.select { |holding| holding.date < before }
      return if earlier.empty?

      provided_days = Hash.new { |days, security_id| days[security_id] = Set.new }
      own = Hash.new { |rows, security_id| rows[security_id] = {} }
      account.holdings.where(security_id: earlier.map(&:security_id).uniq, date: ...before)
        .pluck(:account_provider_id, *StoredRow.members.excluding(:replaceable)).each do |provider_id, *values|
          row = StoredRow.new(*values)
          if provider_id
            provided_days[row.security_id] << row.date
          elsif row.currency == account.currency # the currency every calculated row is in
            own[row.security_id][row.date] = row
          end
        end

      earlier.group_by(&:security_id).reduce(nil) do |first, (security_id, rows)|
        provided = provided_days[security_id]
        stored = own[security_id]
        stale = rows.sort_by(&:date).find do |holding|
          break if first && holding.date >= first
          next false if provided.include?(holding.date)

          row = stored[holding.date]
          row.nil? || rewrites?(holding, row)
        end
        stale ? stale.date : first
      end
    end

    # Whether writing the holding over its stored row changes any column, as
    # the column stores it.
    def rewrites?(holding, row)
      existing = row if row.cost_basis_locked || !row.cost_basis_source.nil? || !row.cost_basis.nil?
      row.replaceable = replaceable_by(row) if existing
      _, attributes = holding_attributes(holding, existing, nil)
      attributes.any? do |column, value|
        next false unless WRITTEN_COLUMNS.include?(column)

        stored = row[column]
        stored != value && stored != Holding.type_for_attribute(column).cast(value)
      end
    end

    # A holding with the stored row's source and lock, which answers whether
    # another source may replace its figure. They are the only columns the
    # answer reads, so one holding serves every row that shares them.
    def replaceable_by(row)
      @replaceable_by ||= Hash.new do |memo, (locked, source)|
        memo[[ locked, source ]] = Holding.new(cost_basis_locked: locked, cost_basis_source: source)
      end
      @replaceable_by[[ row.cost_basis_locked, row.cost_basis_source ]]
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

    def persist_holdings
      return if @holdings.empty?

      current_time = Time.now

      # Load existing holdings to check locked status and source priority
      existing_holdings_map = load_existing_holdings_map

      # Separate holdings into categories based on cost_basis reconciliation.
      # Use buffers that flush at PERSIST_BATCH_SIZE so peak memory is bounded
      # rather than accumulating the full upsert payload before writing.
      buffers = { with_cost: [], without_cost: [], lock_state: [] }

      flush = ->(buf) do
        account.holdings.upsert_all(buf, unique_by: %i[account_id security_id date currency])
        buf.clear
      end

      @holdings.each do |holding|
        key = holding_key(holding)
        existing = existing_holdings_map[key]

        # Skip provider-sourced holdings - they have authoritative data from the provider
        # (e.g., Coinbase, SimpleFIN) and should not be overwritten by calculated holdings
        if existing&.account_provider_id.present?
          Rails.logger.debug(
            "Holding::Materializer - Skipping provider-sourced holding id=#{existing.id} " \
            "security_id=#{existing.security_id} date=#{existing.date}"
          )
          next
        end

        category, attributes = holding_attributes(holding, existing, current_time)
        buffer = buffers[category]
        buffer << attributes
        flush.call(buffer) if buffer.size >= PERSIST_BATCH_SIZE
      end

      # Flush remaining items in each buffer
      buffers.each_value { |buffer| flush.call(buffer) unless buffer.empty? }
    end

    # The upsert category and attributes the holding is written with over
    # `existing`, its stored row as #load_existing_holdings_map has it. The
    # without-cost category leaves every cost_basis field as it is.
    def holding_attributes(holding, existing, current_time)
      reconciled = Holding::CostBasisReconciler.reconcile(
        existing_holding: existing,
        incoming_cost_basis: holding.cost_basis,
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
        "updated_at" => current_time
      }

      if existing&.cost_basis_locked? && !existing.cost_basis_carried? && existing.cost_basis_locked_unit_cost
        # A row the user locked shows their figure while it covers every unit
        # held. Once a trade entered later adds units, it shows the blend the
        # calculators roll forward, and stays locked to the user's figure.
        [ :lock_state, base_attrs.merge(
          "cost_basis" => locked_row_cost_basis(existing, holding),
          "cost_basis_source" => "manual",
          "cost_basis_locked" => true,
          "cost_basis_carried" => false
        ) ]
      elsif existing&.cost_basis_locked? && !existing.cost_basis_carried?
        # A lock with no stated figure apart from cost_basis keeps every
        # cost_basis field as it is.
        [ :without_cost, base_attrs ]
      elsif (carried = carried_manual_cost_basis(holding))
        # The user's figure still describes this row: nothing has traded
        # since, so it is the same units at the same cost, and stays theirs.
        # Marked carried, it is re-derived on every run rather than kept.
        [ :lock_state, base_attrs.merge(
          "cost_basis" => carried,
          "cost_basis_source" => "manual",
          "cost_basis_locked" => true,
          "cost_basis_carried" => true
        ) ]
      elsif existing&.cost_basis_carried?
        # A carry no longer holds (a trade landed since the user's figure),
        # so the row is the calculation's again.
        calculated = holding.cost_basis unless holding.cost_basis_unknown
        [ :lock_state, base_attrs.merge(
          "cost_basis" => calculated,
          "cost_basis_source" => calculated && "calculated",
          "cost_basis_locked" => false,
          "cost_basis_carried" => false
        ) ]
      elsif holding.cost_basis_unknown && clearable_calculated_basis?(existing)
        # The position took in a transfer, so it has no cost basis this app
        # can know. A nil from the calculator alone would leave the previous
        # calculated figure standing — which is the stale number reporting a
        # transferred coin as if it had been bought on arrival. Cleared, so
        # the read path falls through and answers "unknown" rather than
        # confidently wrong. A provider figure, or a manual one the user
        # still locks, is somebody's assertion about what the position cost,
        # and stays. A manual figure the user has unlocked is no longer one.
        [ :with_cost, base_attrs.merge(
          "cost_basis" => nil,
          "cost_basis_source" => nil
        ) ]
      elsif reconciled[:should_update] && reconciled[:cost_basis].present?
        # Update with new cost_basis and source
        [ :with_cost, base_attrs.merge(
          "cost_basis" => reconciled[:cost_basis],
          "cost_basis_source" => reconciled[:cost_basis_source]
        ) ]
      else
        # No new calculated value — fall back to the most recent provider
        # cost_basis for this security on or before the holding date.
        # Calculated/manual values outrank a provider carry-forward.
        existing_source = existing&.cost_basis_source
        preserve_existing = existing&.cost_basis.present? && %w[calculated manual].include?(existing_source)
        carried = carry_forward_provider_cost_basis(holding) unless preserve_existing

        if carried && (existing&.cost_basis != carried || existing_source != "provider")
          [ :with_cost, base_attrs.merge(
            "cost_basis" => carried,
            "cost_basis_source" => "provider"
          ) ]
        else
          # No cost_basis to set, or existing is better - don't touch cost_basis fields
          [ :without_cost, base_attrs ]
        end
      end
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

    def load_existing_holdings_map
      # Load holdings that might affect reconciliation:
      # - Locked holdings (must preserve their cost_basis)
      # - Holdings with a source (need to check priority)
      # - Provider-sourced holdings (must not be overwritten)
      # - Anything carrying a cost_basis at all, source or not. A row with a
      #   figure and no source was invisible here, so the transfer clearing
      #   below saw `existing` as nil and left the stale basis standing —
      #   exactly the rows least able to justify the number they hold.
      # A run that writes rows from a day on looks up only those days.
      scope = account.holdings
        .where(cost_basis_locked: true)
        .or(account.holdings.where.not(cost_basis_source: nil))
        .or(account.holdings.where.not(account_provider_id: nil))
        .or(account.holdings.where.not(cost_basis: nil))
      scope = scope.where(date: @written_from..) if @written_from
      scope.index_by { |h| holding_key(h) }
    end

    # Remove only calculated holdings that collide with an authoritative provider snapshot
    # for the same security and date. This preserves reverse-calculated history for linked accounts.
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
        .distinct
        .pluck(:security_id, :date)
        .group_by(&:first)

      deleted_count = provider_dates.sum do |security_id, rows|
        account.holdings
          .where(account_provider_id: nil, security_id: security_id, date: rows.map(&:last))
          .delete_all
      end

      Rails.logger.info("Cleaned up #{deleted_count} calculated holdings shadowed by provider snapshots") if deleted_count > 0
    end

    def cleanup_stale_calculated_rows_on_latest_provider_snapshot
      provider_snapshot_date = account.latest_provider_holdings_snapshot_date
      return unless provider_snapshot_date

      provider_security_ids = account.holdings
        .where.not(account_provider_id: nil)
        .where(date: provider_snapshot_date)
        .distinct
        .pluck(:security_id)
      return if provider_security_ids.empty?

      deleted_count = account.holdings
        .where(account_provider_id: nil, date: provider_snapshot_date, security_id: provider_security_ids)
        .delete_all

      Rails.logger.info("Cleaned up #{deleted_count} stale calculated holdings on latest provider snapshot date") if deleted_count > 0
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
      portfolio_security_ids = account.trades.distinct.pluck(:security_id)

      # Never delete provider-sourced holdings - they're authoritative from the provider
      # If there are no securities in the portfolio, only delete non-provider holdings
      if portfolio_security_ids.empty?
        Rails.logger.info("Clearing non-provider holdings (no securities from trades)")
        account.holdings.where(account_provider_id: nil).delete_all
      else
        # Keep provider holdings and holdings for known securities within date range
        deleted_count = account.holdings
          .where(account_provider_id: nil)
          .delete_by("date < ? OR security_id NOT IN (?)", account.start_date, portfolio_security_ids)
        Rails.logger.info("Purged #{deleted_count} stale holdings") if deleted_count > 0
      end
    end

    def calculator
      if strategy == :reverse
        portfolio_snapshot = Holding::PortfolioSnapshot.new(account)
        Holding::ReverseCalculator.new(account, portfolio_snapshot: portfolio_snapshot, security_ids: security_ids)
      else
        forward_calculator
      end
    end

    # One calculator for the stale-row check and the calculation, so both
    # read the same cache of trades and prices.
    def forward_calculator
      @forward_calculator ||= Holding::ForwardCalculator.new(account, security_ids: security_ids)
    end
end
