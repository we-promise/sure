# What each security has gained by a date: what its holdings are worth that day,
# less the money put into them by then. The securities are read across
# `account_ids` and every figure is in the family currency.
#
# The money put in comes from the trades:
#
# - A buy adds what it cost and a sale takes off what it brought in. As in
#   InvestmentStatement::Totals, the quantity says which of the two it is, since
#   some providers sign the amount the other way round.
# - Income paid in the asset itself cost nothing.
# - Units moved out to an account outside `account_ids` are money taken out, at
#   what they were worth that day, so their gain stays. Moved to another account
#   inside, they arrive there at the cost they left with.
#
# Units no trade bought are the ones held before the first imported trade, the
# ones that join the holdings later without one, and the ones moved in from
# outside. They count at their recorded cost or, without one, at what they were
# worth when they appeared, so a position does not gain its whole value by being
# imported. Units that had been moved out and come back count at what they are
# worth then, whatever is recorded, as their gain up to when they left is already
# in. Units that leave the holdings without a trade leave at their average cost.
#
# Everything up to today is read whatever dates are asked for, so a day's gain is
# the same in every period.
#
# Holdings count only on the day they are recorded, so a position that is gone is
# worth nothing. Past its last valuation (today, before the day's sync) a position
# keeps that value, with the trades since on top: units that came are worth what
# they cost, and units that went take their share with them.
#
# Share counts are in today's shares throughout (see #split_factor).
class InvestmentStatement::PositionGains
  # What a difference in units has to exceed to be one, not a split's rounding.
  NO_UNITS = Holding::LotBook::OPENING_RESIDUAL_BOUND
  # A day before every trade and holding.
  BEGINNING = Date.new(0)
  INCOME_LABELS = Portfolio::FlowClassifier::INCOME_LABELS
  # Enough replays for the costs of units moved back and forth to settle.
  MAX_REPLAYS = 30
  MOVEMENT_LABELS = (Trade::INTERNAL_MOVEMENT_LABELS + Portfolio::FlowClassifier::EXTERNAL_LABELS).freeze

  # A security's gain on one date.
  Row = Data.define(:security_id, :date, :gain)

  # A day's holding of a position. A recorded cost is one too: of a single unit,
  # valued at its cost.
  Held = Data.define(:date, :units, :value, :currency)

  TradeRow = Struct.new(
    :account_id, :security_id, :entry_id, :date, :units, :amount, :currency, :price, :price_currency,
    :label, :own_rate, :account_currency, :lot_source_id, :inferred
  ) do
    def pair
      [ account_id, security_id ]
    end

    def buy?
      units.positive?
    end

    def income?
      INCOME_LABELS.include?(label)
    end

    # Units that changed place rather than being bought or sold. One with another
    # of these labels and an amount did buy or sell them, with the account's cash.
    def transfer?
      label == Trade::TRANSFER_LABEL || (amount.zero? && MOVEMENT_LABELS.include?(label))
    end

    # The amount or, for a transfer that moved no cash, what the units were worth.
    def worth
      by_price? ? price * units.abs : amount.abs
    end

    def worth_currency
      by_price? ? price_currency : currency
    end

    # What finds the other side of a transfer, as in Portfolio::FlowClassifier:
    # the opposite quantity of the same security on the same day.
    def leg_key
      [ security_id, date, units.abs ]
    end

    private
      def by_price?
        amount.zero? && transfer?
      end
  end

  def initialize(family:, account_ids:)
    @family = family
    @account_ids = account_ids
  end

  # One Row per security and date. A position that cannot be converted into the
  # family currency, for want of any rate for its own, is left out on every date:
  # without its value or without its cost, the whole of the other would pass for a
  # loss or a gain.
  def rows(security_ids, dates)
    load_positions(security_ids, dates)

    gains = Hash.new(0)
    (pairs - @unconvertible.to_a).each do |pair|
      dates.each { |date| gains[[ pair.last, date ]] += gain_of(pair, date) }
    end

    gains.map { |(security_id, date), gain| Row.new(security_id: security_id, date: date, gain: gain) }
  end

  # The securities with units in an open position.
  def open_security_ids
    units = units_last_valued
    trades = trades_since_last_valued
    load_splits(trades.keys.map(&:last) | units.keys.map(&:last))

    (units.keys | trades.keys).select do |pair|
      held = units.fetch(pair, BigDecimal("0")) * split_factor(pair.last, last_valued_on(pair))
      trades.fetch(pair, []).each { |_pair, date, qty| held = units_after(held, qty * split_factor(pair.last, date)) }
      held.abs > NO_UNITS
    end.map(&:last).to_set
  end

  private
    attr_reader :family, :account_ids

    # [account, security] of each position held or traded.
    def pairs
      @first_held.keys | @trades.map(&:pair)
    end

    # The day whose holdings give a position its value from then on: its account's
    # latest snapshot or, for a carried position, its own last one.
    def last_valued_on(pair)
      carried_dates.dig(pair, :valued_on) || snapshot_dates[pair.first] || BEGINNING
    end

    # The day up to which that valuation's units have every trade in them. The
    # provider dates a carried position by its price, but its units are the ones
    # it had when they were imported.
    def units_known_on(pair)
      carried_dates.dig(pair, :imported_on) || last_valued_on(pair)
    end

    # The day up to which the units of a holding of `date` have every trade in them.
    def known_on(pair, date)
      date == last_valued_on(pair) ? units_known_on(pair) : date
    end

    def gain_of(pair, date)
      held = @holdings.dig(pair, [ date, last_valued_on(pair) ].min) || []
      units = held.sum(&:units)
      value = held.sum { |holding| holding.value * rate(holding.currency, holding.date) }
      # Before its first price, a position is worth what it was then.
      value = units * first_unit_worth(pair) if held.any? && before_first_price?(pair, held.first.date)
      state = state_on(pair, date)
      if date > units_known_on(pair)
        units, value = roll_forward(pair, units, value, date)
      elsif date >= last_valued_on(pair)
        units, value = roll_back(pair, units, value, date)
      end

      difference = units - state.units
      invested = state.invested
      invested += difference * state.unit_cost if difference.abs > NO_UNITS
      value - invested
    end

    # The units and value of a position's last valuation, with the trades since.
    def roll_forward(pair, units, value, date)
      @trades_by_pair.fetch(pair, []).each do |trade|
        next unless trade.date > units_known_on(pair) && trade.date <= date

        if trade.buy?
          value += worth_known?(trade) ? family_amount(trade) : @arrival_costs[trade.entry_id]
        elsif units.positive?
          value -= value * [ trade.units.abs / units, 1 ].min
        end
        units = units_after(units, trade.units)
        value = 0 if units.abs <= NO_UNITS
      end

      [ units, value ]
    end

    # A carried position has the trades made until it was imported. Before those,
    # its units at the same price were the ones without them.
    def roll_back(pair, units, value, date)
      later = @trades_by_pair.fetch(pair, []).sum { |trade| trade.date > date && trade.date <= units_known_on(pair) ? trade.units : 0 }
      return [ units, value ] if later.zero? || units.zero?

      [ units - later, value * (units - later) / units ]
    end

    # A sale of more than is held leaves none: the holdings already had part of it.
    def units_after(units, change)
      [ units + change, [ units, 0 ].min ].max
    end

    # The last state on or before `date`. The first one precedes every date.
    def state_on(pair, date)
      states = @states[pair]
      states[(states.bsearch_index { |state| state.date > date } || states.size) - 1]
    end

    def load_positions(security_ids, dates)
      scope = { account_id: account_ids, security_id: security_ids }
      load_splits(security_ids)

      @trades = trade_rows(scope)
      @trades_by_pair = @trades.group_by(&:pair)
      @first_held = held_on_edge(Holding.where(scope).where.not(qty: 0), "MIN")
      @first_priced = first_priced(scope)
      @latest_held = held_on_edge(Holding.where(scope), "MAX")
      @changed_holdings = changed_holdings
      @holdings = holdings_on(scope, dates)
      # A sync can add a holding between these queries.
      @recorded_costs = recorded_costs(scope).slice(*@first_held.keys)
      @transfer_costs = transfer_costs
      @transfer_prices = transfer_prices
      load_rates
      @recorded_costs.each_value { |costs| costs.select! { |cost| rate(cost.currency, cost.date) } }
      @unconvertible = unconvertible_pairs
      add_unbought_moves

      @states = {}
      @arrival_costs = {}
      @returned = Hash.new(BigDecimal("0"))
      trades = @trades.reject { |trade| @unconvertible.include?(trade.pair) }.group_by(&:security_id)
      (pairs - @unconvertible.to_a).group_by(&:last).each { |security_id, held_in| replay(held_in, trades.fetch(security_id, [])) }
    end

    # Replays a security's trades across the accounts it is in. What units moved
    # between two of them cost is only known once replayed, and a recorded cost
    # that covers them depends on it. So it is replayed with those costs until they
    # settle, which takes a pass per account they go through, and more if they come
    # back. If they never do, the recorded costs are left out.
    def replay(held_in, trades)
      moved = moved_legs(trades)
      ordered = replay_order(trades, moved)
      find_returned(held_in, ordered, moved)
      costs = walk(held_in, ordered, moved, {})
      return if costs.empty? || held_in.none? { |pair| @recorded_costs.key?(pair) }

      MAX_REPLAYS.times do
        previous, costs = costs, walk(held_in, ordered, moved, costs)
        return if costs.all? { |entry_id, cost| (cost - previous[entry_id]).abs <= cost.abs * BigDecimal("1e-9") }
      end

      held_in.each { |pair| @recorded_costs.delete(pair) }
      walk(held_in, ordered, moved, {})
    end

    # Finds which units had been withdrawn before: { the trade that moved them in, or
    # the position that appeared with them => how many }.
    def find_returned(held_in, trades, moved)
      away = Hash.new(BigDecimal("0"))
      bring_back = lambda do |key, units, accounts|
        accounts.each do |account_id|
          back = [ away[account_id], units - @returned[key] ].min
          next unless back.positive?

          away[account_id] -= back
          @returned[key] += back
        end
      end
      # A position appears with what its account's trades of that day left in it.
      appear = ->(pair) { bring_back.call(pair, opening_units(pair), away.keys - [ pair.first ]) }
      moved_in = moved.values.to_set
      appeared = held_in.select { |pair| @first_held.key?(pair) }.sort_by { |pair| [ @first_held[pair].first.date, pair.first ] }

      trades.each do |trade|
        appear.call(appeared.shift) while appeared.any? && @first_held[appeared.first].first.date < trade.date

        if withdrawal?(trade, moved)
          away[trade.account_id] += trade.units.abs
        elsif trade.transfer? && trade.buy? && !moved_in.include?(trade.entry_id)
          bring_back.call(trade.entry_id, trade.units, away.keys)
        end
      end
      appeared.each(&appear)
    end

    # Records each position's State at the end of every day it changed. Returns
    # what the units moved between the accounts cost, by the trade that brought
    # them in; `known_costs` is the same from an earlier walk. It leaves out those
    # from positions with returned units, which are not at the cost a provider has
    # for them.
    def walk(held_in, trades, moved, known_costs)
      costs_moved = {}
      with_returned = held_in.select { |pair| @returned.key?(pair) }.to_set
      not_recorded = Set.new
      positions = held_in.index_with do |pair|
        open_position(pair, known_costs).tap { |position| @states[pair] = [ position.state(BEGINNING) ] }
      end

      trades.each do |trade|
        position = positions[trade.pair]

        if trade.buy?
          with_returned << trade.pair if @returned.key?(trade.entry_id) || not_recorded.include?(trade.entry_id)
          cost = if trade.transfer?
            costs_moved[trade.entry_id] || arrival_cost(trade, position)
          else
            trade.income? ? 0 : family_amount(trade)
          end
          position.add(trade, cost)
          position.invested += cost
          @arrival_costs[trade.entry_id] = cost
        else
          cost = position.remove(trade)
          if moved.key?(trade.entry_id)
            costs_moved[moved[trade.entry_id]] = cost
            not_recorded << moved[trade.entry_id] if with_returned.include?(trade.pair)
          end
          position.invested -= if withdrawal?(trade, moved)
            transfer_worth(trade)
          elsif trade.transfer?
            cost
          else
            trade.income? ? 0 : family_amount(trade)
          end
        end

        states = @states[trade.pair]
        states.pop if states.last.date == trade.date
        states << position.state(trade.date)
        with_returned.delete(trade.pair) if states.last.units <= NO_UNITS
      end

      costs_moved.except(*not_recorded)
    end

    # The position before its first trade.
    def open_position(pair, known_costs)
      opening = opening_units(pair)
      recorded = recorded_unit_cost(pair, opening, known_costs)
      unit_cost = recorded || first_unit_worth(pair)
      unit_cost += (first_unit_worth(pair) - unit_cost) * @returned[pair] / opening if @returned.key?(pair)

      Position.new(
        method: cost_basis_methods[pair.first],
        units: opening,
        unit_cost: unit_cost,
        recorded_unit_cost: recorded
      )
    end

    # Units moved out of all the accounts, as far as their trades tell, when there is
    # something to say what they were worth.
    def withdrawal?(trade, moved)
      trade.transfer? && !trade.buy? && !trade.inferred && !moved.key?(trade.entry_id) && !transfer_worth(trade).nil?
    end

    # Each account's trades in their order, with units moved between two accounts
    # leaving the one before they arrive in the other.
    def replay_order(trades, moved)
      return trades if moved.empty?

      by_entry = trades.index_by(&:entry_id)
      departures = moved.to_h { |departure, arrival| [ arrival, by_entry[departure] ] }
      same_day = trades.group_by { |trade| [ trade.account_id, trade.date ] }
      seen = Set.new
      ordered = []

      visit = lambda do |trade|
        next unless seen.add?(trade.entry_id)

        same_day[[ trade.account_id, trade.date ]].each do |earlier|
          break if earlier.entry_id == trade.entry_id

          visit.call(earlier)
        end
        visit.call(departures[trade.entry_id]) if departures.key?(trade.entry_id)
        ordered << trade
      end
      trades.each(&visit)

      ordered
    end

    # { entry that moved units out => entry that brought them in } for the
    # transfers between two of the accounts.
    def moved_legs(trades)
      arrivals, departures = trades.select(&:transfer?).partition(&:buy?)
      waiting = arrivals.group_by(&:leg_key)

      departures.each_with_object({}) do |departure, legs|
        candidates = waiting.fetch(departure.leg_key, [])
        arrival = candidates.find { |trade| trade.account_id != departure.account_id }
        next unless arrival

        candidates.delete(arrival)
        legs[departure.entry_id] = arrival.entry_id
      end
    end

    # The units in the first holding that no trade up to then brought in.
    def opening_units(pair)
      held = @first_held[pair]
      held ? unbought_units(pair, held) : BigDecimal("0")
    end

    # Fewer than none means trades that are not in the holdings, which #gain_of
    # allows for.
    def unbought_units(pair, held)
      known_on = known_on(pair, held.first.date)
      unbought = held.sum(&:units) - @trades_by_pair.fetch(pair, []).sum { |trade| trade.date <= known_on ? trade.units : 0 }
      unbought > NO_UNITS ? unbought : BigDecimal("0")
    end

    # Adds to the trades the units that joined or left the holdings without one, as
    # transfers at what they were worth that day.
    def add_unbought_moves
      moves = @changed_holdings.reject { |pair, _held| @unconvertible.include?(pair) }.flat_map { |pair, held| unbought_moves(pair, held) }
      return if moves.empty?

      @trades = (@trades + moves).each_with_index.sort_by { |trade, index| [ trade.date, index ] }.map(&:first)
      @trades_by_pair = @trades.group_by(&:pair)
    end

    def unbought_moves(pair, held)
      trades = @trades_by_pair.fetch(pair, [])
      first_date = @first_held[pair].first.date
      unbought = opening_units(pair)
      traded = BigDecimal("0")
      next_trade = 0

      held.group_by(&:date).sort.filter_map do |date, day|
        while next_trade < trades.size && trades[next_trade].date <= known_on(pair, date)
          traded += trades[next_trade].units
          next_trade += 1
        end
        next if date <= first_date

        units = day.sum(&:units)
        change = [ units - traded, 0 ].max - unbought
        next if change.abs <= NO_UNITS

        unbought += change
        worth = day.sum { |holding| holding.value * rate(holding.currency, date) }
        TradeRow.new(
          account_id: pair.first, security_id: pair.last, entry_id: [ *pair, date ], date: date, units: change,
          amount: BigDecimal("0"), currency: family.currency, price: units.zero? ? BigDecimal("0") : worth / units,
          price_currency: family.currency, label: Trade::TRANSFER_LABEL, account_currency: family.currency, inferred: true
        )
      end
    end

    # What one unit was worth when the position first appeared: in its first
    # holding with a price or, if it never had one, in its first trade.
    def first_unit_worth(pair)
      held = @first_priced.fetch(pair) { @first_held[pair] }
      first_trade = @trades_by_pair[pair]&.first
      return worth_known?(first_trade) ? family_amount(first_trade) / first_trade.units.abs : BigDecimal("0") unless held

      units = held.sum(&:units)
      units.zero? ? BigDecimal("0") : held.sum { |holding| holding.value * rate(holding.currency, holding.date) } / units
    end

    # What each unit no trade bought cost as recorded, or nil when nothing
    # recorded tells.
    def recorded_unit_cost(pair, opening, known_costs)
      @recorded_costs.fetch(pair, []).lazy.filter_map { |recorded| unbought_unit_cost(pair, recorded, opening, known_costs) }.first
    end

    # The holding records an average over the whole position, so the units a trade
    # did buy are taken out of it at what they cost: each purchase counts once.
    # Units already sold are in no average, so once every unbought one is gone
    # there is nothing to tell. All in the currency of the record, converted on
    # the day the position first appeared, the nearest known to when the units
    # were bought.
    def unbought_unit_cost(pair, recorded, opening, known_costs)
      trades = @trades_by_pair.fetch(pair, [])
      pool = Pool.new(method: cost_basis_methods[pair.first])
      pool.add(opening, nil)

      trades.each do |trade|
        break if trade.date > recorded.date

        if trade.buy?
          cost = cost_in(recorded.currency, trade, known_costs)
          pool.add(trade.units, cost && cost / trade.units, source_id: trade.entry_id)
        else
          pool.remove(trade.units.abs, lot_source_id: trade.lot_source_id)
        end
      end
      return unless pool.unknown_units > NO_UNITS

      cost = recorded.value * pool.units - pool.known_cost
      return if cost.negative?

      cost / pool.unknown_units * rate(recorded.currency, [ @first_held[pair].first.date, trades.first&.date ].compact.min)
    end

    # What units moved in from outside cost: what the user set for them, else what
    # is recorded for the position, else what they were worth when they arrived. The
    # returned ones count at that worth in any case.
    def arrival_cost(trade, position)
      worth = transfer_worth(trade) || position.unit_cost * trade.units
      cost = if @transfer_costs.key?(trade.entry_id)
        transfer_cost(trade)
      elsif position.recorded_unit_cost
        position.recorded_unit_cost * trade.units
      else
        worth
      end

      cost + (worth - cost) * @returned[trade.entry_id] / trade.units
    end

    # What the units of a transfer were worth, at its price or at the position's last
    # one by then. nil when neither tells.
    def transfer_worth(trade)
      return family_amount(trade) if worth_known?(trade)
      # Its holdings have no price yet.
      return first_unit_worth(trade.pair) * trade.units.abs if before_first_price?(trade.pair, trade.date)

      price = @transfer_prices[trade.entry_id]
      price_rate = price && rate(price.currency, price.date)
      price.value * price_rate * trade.units.abs if price_rate
    end

    # ---- Read from the database ----

    def trades_in(scope)
      Entry
        .where(entryable_type: "Trade", account_id: account_ids, date: ..Date.current)
        .joins("JOIN trades ON trades.id = entries.entryable_id")
        .where("trades.qty <> 0")
        .then { |entries| scope.key?(:security_id) ? entries.where(trades: { security_id: scope[:security_id] }) : entries }
        .order(Arel.sql(Holding::AVG_COST_REPLAY_ORDER))
    end

    def trade_rows(scope)
      columns = [
        "entries.account_id", "trades.security_id", "entries.id", "entries.date", "trades.qty", "entries.amount", "entries.currency",
        "trades.price", "trades.currency", "trades.investment_activity_label", Arel.sql("trades.extra->'exchange_rate'"),
        "accounts.currency", "trades.lot_source_entry_id"
      ]

      trades_in(scope).joins(:account).pluck(*columns).map do |row|
        TradeRow.new(*row).tap do |trade|
          factor = split_factor(trade.security_id, trade.date)
          trade.units *= factor
          trade.price = (trade.price || BigDecimal("0")) / factor
          trade.price_currency ||= trade.currency
          trade.own_rate = usable_rate(trade.own_rate)
        end
      end
    end

    # A rate stored on a trade, as Money#exchange_to reads it, or nil.
    def usable_rate(value)
      value.to_d if (value.is_a?(Numeric) || value.is_a?(String)) && ExchangeRate.valid_rate?(value)
    end

    # { pair => { date => [ Held ] } } for the dates each pair is valued on. A day
    # can hold a position in more than one currency.
    def holdings_on(scope, dates)
      valued_on = @first_held.keys.flat_map { |pair| dates.map { |date| [ date, last_valued_on(pair) ].min } }.uniq

      held_rows(Holding.where(scope).where(date: valued_on)).transform_values { |held| held.group_by(&:date) }
    end

    # { pair => [ Held ] } on the first day with a price, for the positions whose
    # first holding had none: a provider can send the units before their price.
    # All that day's holdings, as a row still at 0 then is part of what it held.
    def first_priced(scope)
      unpriced = @first_held.select { |_pair, held| held.all? { |holding| holding.value.zero? } }.keys
      return {} if unpriced.empty?

      accounts, securities = unpriced.transpose
      holdings = Holding.where(scope).where(account_id: accounts.uniq, security_id: securities.uniq, date: ..Date.current).where.not(qty: 0)
      days = holdings.where.not(amount: 0).group(:account_id, :security_id).select("account_id, security_id, MIN(date)")
      held_rows(holdings.where("(holdings.account_id, holdings.security_id, holdings.date) IN (#{days.to_sql})")).slice(*unpriced)
    end

    def before_first_price?(pair, date)
      priced = @first_priced[pair]
      priced.present? && date < priced.first.date
    end

    # { pair => [ Held ] } on the first or the last day (MIN or MAX) of each.
    def held_on_edge(holdings, edge)
      holdings = holdings.where(date: ..Date.current)
      days = holdings.group(:account_id, :security_id).select("account_id, security_id, #{edge}(date)")

      held_rows(holdings.where("(holdings.account_id, holdings.security_id, holdings.date) IN (#{days.to_sql})"))
    end

    # The holdings that show where units joined or left a position without a trade:
    # the days its quantity changed or it was traded, and its last. Read only for
    # the positions whose first and last holdings differ in units no trade brought
    # in, as a position has a holding per day. In the rest, units that came and went
    # in between count at the average cost (see #gain_of).
    def changed_holdings
      pairs = @first_held.keys.select do |pair|
        latest = @latest_held[pair]
        latest && (unbought_units(pair, latest) - opening_units(pair)).abs > NO_UNITS
      end
      return {} if pairs.empty?

      accounts, securities = pairs.transpose
      daily = Holding
        .where(account_id: accounts.uniq, security_id: securities.uniq, date: ..Date.current)
        .group(:account_id, :security_id, :date)
        .select("account_id, security_id, date, SUM(qty) AS qty")
      changes = <<~SQL.squish
        SELECT account_id, security_id, date
        FROM (
          SELECT daily.*, LAG(qty) OVER position AS previous_qty, LEAD(date) OVER position AS next_date
          FROM (#{daily.to_sql}) daily
          WINDOW position AS (PARTITION BY account_id, security_id ORDER BY date)
        ) daily
        WHERE qty IS DISTINCT FROM previous_qty OR next_date IS NULL OR date IN (:traded_on)
      SQL
      traded_on = pairs.flat_map { |pair| @trades_by_pair.fetch(pair, []).map(&:date) }.uniq
      changes = Holding.sanitize_sql_array([ changes, { traded_on: traded_on } ])

      held_rows(Holding.where("(holdings.account_id, holdings.security_id, holdings.date) IN (#{changes})")).slice(*pairs)
    end

    def held_rows(holdings)
      holdings.pluck(:account_id, :security_id, :date, :qty, :amount, :currency)
        .group_by { |account_id, security_id, *| [ account_id, security_id ] }
        .transform_values do |rows|
          rows.map do |_account_id, security_id, date, qty, amount, currency|
            Held.new(date: date, units: qty * split_factor(security_id, date), value: amount, currency: currency)
          end
        end
    end

    # { pair => [ Held ] } where someone said what the position cost, in the order
    # they are asked: what the user set, else what the provider reported last, else
    # first, as units sold since are no longer in its last figure. A cost the app
    # worked out comes from the same trades, so it says nothing of the rest. Rows
    # between the provider's own repeat its figure for a position that may have
    # changed since, so its own go first.
    def recorded_costs(scope)
      recorded = Holding.where(scope).where(date: ..Date.current).where.not(qty: 0).where.not(cost_basis: nil)
      by_user = recorded.where("cost_basis_locked OR cost_basis_source = 'manual'")
      by_provider = recorded.where(cost_basis_locked: false, cost_basis_source: "provider").where("cost_basis > 0")

      [
        by_user.order(:account_id, :security_id, date: :desc),
        by_provider.order(:account_id, :security_id, Arel.sql("account_provider_id IS NULL"), date: :desc),
        by_provider.order(:account_id, :security_id, Arel.sql("account_provider_id IS NULL"), date: :asc)
      ].each_with_object(Hash.new { |hash, pair| hash[pair] = [] }) do |holdings, costs|
        holdings
          .pluck(Arel.sql("DISTINCT ON (account_id, security_id) account_id"), :security_id, :date, :cost_basis, :currency)
          .each do |account_id, security_id, date, cost_basis, currency|
            cost = Held.new(date: date, units: 1, value: cost_basis / split_factor(security_id, date), currency: currency)
            costs[[ account_id, security_id ]] |= [ cost ]
          end
      end
    end

    # { entry => what the user says the units it moved in cost }, in the account's
    # currency.
    def transfer_costs
      arrivals = @trades.select { |trade| trade.transfer? && trade.buy? }
      return {} if arrivals.empty?

      HoldingLot
        .where(account_id: account_ids, source_entry_id: arrivals.map(&:entry_id))
        .where.not(manual_total_cost: nil)
        .pluck(:source_entry_id, :manual_total_cost)
        .to_h
    end

    # { entry => what one unit was worth in the position's last holding by then, as of
    # the day of the transfer } for the transfers with no price of their own.
    def transfer_prices
      unpriced = @trades.select { |trade| trade.transfer? && trade.worth.zero? }
      return {} if unpriced.empty?

      Entry
        .where(id: unpriced.map(&:entry_id))
        .joins("JOIN trades ON trades.id = entries.entryable_id")
        .joins("JOIN holdings ON holdings.account_id = entries.account_id AND holdings.security_id = trades.security_id AND holdings.date <= entries.date")
        .where("holdings.qty > 0")
        .order(Arel.sql("entries.id, holdings.date DESC, holdings.currency"))
        .pluck(Arel.sql("DISTINCT ON (entries.id) entries.id"), "trades.security_id", "entries.date", "holdings.date", "holdings.qty", "holdings.amount", "holdings.currency")
        .to_h do |entry_id, security_id, date, held_on, qty, amount, currency|
          [ entry_id, Held.new(date: date, units: 1, value: amount / (qty * split_factor(security_id, held_on)), currency: currency) ]
        end
    end

    def cost_basis_methods
      @cost_basis_methods ||= Account.where(id: account_ids).pluck(:id, :cost_basis_method).to_h
    end

    # Today's shares per share of `date`, for a security given to #load_splits.
    def split_factor(security_id, date)
      @splits.fetch(security_id, []).reduce(1) { |factor, split| split.ex_date > date ? factor * split.ratio : factor }
    end

    def load_splits(security_ids)
      @splits = Security::Split.where(security_id: security_ids, ex_date: ..Date.current).group_by(&:security_id)
    end

    # Each account's latest holdings date.
    def snapshot_dates
      @snapshot_dates ||= Holding.where(account_id: account_ids, date: ..Date.current).group(:account_id).maximum(:date)
    end

    # { pair => when it was valued and imported } of the open positions last valued
    # before their account's latest snapshot. A provider can date each holding by
    # its own price, so one import can span several days.
    def carried_dates
      @carried_dates ||= begin
        last_dates = Holding.where(account_id: account_ids, date: ..Date.current).group(:account_id, :security_id).maximum(:date)
        latest = last_dates.group_by { |(account_id, _), _| account_id }.transform_values { |rows| rows.map(&:last).max }

        Holding::CurrentForInvestmentAccounts.new(account_ids).relation
          .where(date: ..Date.current)
          .where.not(account_provider_id: nil)
          .group(:account_id, :security_id)
          .pluck(:account_id, :security_id, Arel.sql("MAX(date)"), Arel.sql("MAX(updated_at)"))
          .to_h { |account_id, security_id, date, updated_at| [ [ account_id, security_id ], { valued_on: date, imported_on: updated_at.to_date } ] }
          .select { |pair, dates| dates[:valued_on] == last_dates[pair] && dates[:valued_on] < latest[pair.first] }
      end
    end

    # { pair => quantity } on the day each position was last valued.
    def units_last_valued
      days = Holding.where(account_id: account_ids, date: ..Date.current).group(:account_id).select("account_id, MAX(date)")
      snapshots = Holding.where("(holdings.account_id, holdings.date) IN (#{days.to_sql})").group(:account_id, :security_id).sum(:qty)
      return snapshots if carried_dates.empty?

      accounts, securities = carried_dates.keys.transpose
      carried = Holding
        .where(account_id: accounts, security_id: securities, date: carried_dates.values.pluck(:valued_on))
        .group(:account_id, :security_id, :date)
        .sum(:qty)
      snapshots.merge(carried_dates.to_h { |pair, dates| [ pair, carried.fetch([ *pair, dates[:valued_on] ], 0) ] })
    end

    # { pair => [ [ pair, date, quantity ] ] } of the trades that are not in those
    # quantities.
    def trades_since_last_valued
      earliest = [ *account_ids.map { |account_id| snapshot_dates[account_id] || BEGINNING }, *carried_dates.values.pluck(:imported_on) ].min

      trades_in({}).where("entries.date > ?", earliest)
        .pluck("entries.account_id", "trades.security_id", "entries.date", "trades.qty")
        .map { |account_id, security_id, date, qty| [ [ account_id, security_id ], date, qty ] }
        .select { |pair, date, _qty| date > units_known_on(pair) }
        .group_by(&:first)
    end

    # ---- Currencies ----

    # A trade's size in the family currency. A rate stored on the trade is the one
    # it settled at, so it takes the amount into the account's currency, as in
    # Balance::SyncCache, and the day's rate takes it from there.
    def family_amount(trade)
      trade.worth.zero? ? BigDecimal("0") : trade.worth * family_rate(trade)
    end

    # A transfer can have no price, or one in a currency no rate converts.
    def worth_known?(trade)
      trade.worth.nonzero? && family_rate(trade)
    end

    def family_rate(trade)
      return rate(trade.worth_currency, trade.date) if trade.own_rate.nil? || trade.worth_currency == trade.account_currency

      account_rate = rate(trade.account_currency, trade.date)
      account_rate && trade.own_rate * account_rate
    end

    # What the units a trade brought in count for in a recorded cost, in its
    # currency, or nil when only the record tells. Income paid in the asset is in
    # it for what it was worth, as a reinvestment is.
    def cost_in(currency, trade, known_costs)
      family_cost = known_costs[trade.entry_id] || transfer_cost(trade)
      return family_cost / rate(currency, trade.date) if family_cost
      return if trade.transfer?

      trade.worth_currency == currency ? trade.worth : family_amount(trade) / rate(currency, trade.date)
    end

    # What the user says the units a trade moved in cost.
    def transfer_cost(trade)
      @transfer_costs[trade.entry_id]&.then { |cost| cost * rate(trade.account_currency, trade.date) }
    end

    # The positions with a holding or a trade in a currency no rate converts. What
    # a transfer was worth is only needed when nothing else says what the units cost,
    # so not when they left, nor when they came from another of the accounts.
    def unconvertible_pairs
      held = [ @holdings.transform_values { |days| days.values.flatten }, @first_held, @first_priced, @changed_holdings ].flat_map do |holdings_by_pair|
        holdings_by_pair.select { |_pair, holdings| holdings.any? { |holding| rate(holding.currency, holding.date).nil? } }.keys
      end
      unpriced = @trades.select { |trade| trade.worth.nonzero? && family_rate(trade).nil? }
      traded = unpriced.reject(&:transfer?)
      costed = @trades.select { |trade| @transfer_costs.key?(trade.entry_id) && rate(trade.account_currency, trade.date).nil? }
      excluded = [ *held, *traded.map(&:pair), *costed.map(&:pair) ].to_set
      arrived = unpriced.select { |trade| trade.transfer? && trade.buy? && !@transfer_costs.key?(trade.entry_id) }

      # Leaving out where units came from leaves nothing to say what they cost.
      loop do
        moved_in = moved_legs(@trades.reject { |trade| excluded.include?(trade.pair) }).values.to_set
        uncosted = arrived.reject { |trade| moved_in.include?(trade.entry_id) }.map(&:pair).to_set
        return excluded if uncosted.subset?(excluded)

        excluded.merge(uncosted)
      end
    end

    def rate(currency, date)
      currency == family.currency ? 1 : @rates[[ currency, date ]]
    end

    # Looks up in one query the rate of each currency on each day something in it
    # is converted.
    def load_rates
      needed = @trades.flat_map do |trade|
        currencies = [ trade.currency, trade.price_currency, trade.account_currency, *@recorded_costs.fetch(trade.pair, []).map(&:currency) ]
        currencies.map { |currency| [ currency, trade.date ] }
      end
      held = @holdings.values.flat_map(&:values) + @first_held.values + @first_priced.values + @changed_holdings.values + @recorded_costs.values + @transfer_prices.values
      needed += held.flatten.map { |holding| [ holding.currency, holding.date ] }
      needed += @recorded_costs.flat_map do |pair, costs|
        days = [ *@first_held[pair], *@changed_holdings[pair] ].map(&:date)
        costs.map(&:currency).product(days)
      end
      needed = needed.uniq.reject { |currency, _date| currency.nil? || currency == family.currency }

      @rates = needed.empty? ? {} : stored_rates(needed)
    end

    def stored_rates(needed)
      rate_sql = ExchangeRate.rate_sql(from: "needed.currency", to: ":to", on: "needed.date")
      sql = <<~SQL.squish
        SELECT needed.currency, needed.date, #{rate_sql} AS rate
        FROM unnest(ARRAY[:currencies]::varchar[], ARRAY[:dates]::date[]) AS needed(currency, date)
      SQL
      binds = { to: family.currency, currencies: needed.map(&:first), dates: needed.map(&:last) }

      ExchangeRate.connection.select_all(ExchangeRate.sanitize_sql_array([ sql, binds ])).cast_values
        .to_h { |currency, date, rate| [ [ currency, date ], rate ] }
    end
end
