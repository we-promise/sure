class Holding < ApplicationRecord
  include Monetizable, Gapfillable

  monetize :amount

  # Cost basis source priority (higher = takes precedence)
  COST_BASIS_SOURCE_PRIORITY = {
    nil => 0,
    "provider" => 1,
    "calculated" => 2,
    "manual" => 3
  }.freeze

  COST_BASIS_SOURCES = %w[manual calculated provider].freeze

  belongs_to :account
  belongs_to :security
  belongs_to :account_provider, optional: true
  belongs_to :provider_security, class_name: "Security", optional: true

  validates :qty, :currency, :date, :price, :amount, presence: true
  validates :qty, :price, :amount, numericality: { greater_than_or_equal_to: 0 }
  validates :external_id, uniqueness: { scope: :account_id }, allow_blank: true
  validates :cost_basis_source, inclusion: { in: COST_BASIS_SOURCES }, allow_nil: true

  scope :chronological, -> { order(:date) }
  scope :for, ->(security) { where(security_id: security).order(:date) }
  scope :with_locked_cost_basis, -> { where(cost_basis_locked: true) }
  scope :with_unlocked_cost_basis, -> { where(cost_basis_locked: false) }

  delegate :ticker, to: :security

  # Answers derived from the attributes go when a change to them is saved,
  # as on #reload: `changed?` is false again by then and cannot tell.
  after_save :forget_derived_answers

  def name
    security.name || ticker
  end

  def weight
    return nil unless amount
    return 0 if amount.zero?

    # Never divide by less than the holdings (this one included), so negative
    # cash cannot push a weight past 100%. As InvestmentStatement#weight_denominator.
    value = amount_in_account_currency
    denominator = [ account.balance, account.current_holdings_total, value ].max
    denominator.positive? ? value / denominator * 100 : 1
  end

  # The stored per-share cost when it is a real value:
  # - If locked (user-set), trust the value even if 0 (valid for airdrops)
  # - If worked out from the trades and lots, trust 0 too: a lot the user
  #   says cost nothing, or a buy at a price of 0
  # - Otherwise require positive since providers sometimes return 0 when unknown
  def known_cost_basis
    cost_basis if cost_basis.present? && (cost_basis_locked? || cost_basis.positive? || cost_basis_source == "calculated")
  end

  # Returns average cost per share, or nil if unknown.
  #
  # Uses pre-computed cost_basis if available (set during materialization),
  # otherwise falls back to calculating from trades. Returns nil when cost
  # basis cannot be determined (no trades and no provider cost_basis).
  def avg_cost
    # Use stored cost_basis if available (eliminates N+1 queries)
    return stored_avg_cost if known_cost_basis

    # A caller that has many holdings can compute the fallback for all of
    # them in one query and hand each its answer (.preload_avg_costs), so a
    # page that lists every position does not run calculate_avg_cost's two
    # queries per holding. nil is a valid preloaded answer: "unknown". It
    # answers for the attributes it was computed from, so a holding changed
    # since then computes its own.
    return @preloaded_avg_cost if defined?(@preloaded_avg_cost) && !changed?

    # Fallback to calculation for holdings without pre-computed cost_basis
    replayed_avg_cost
  end

  # known_cost_basis as average cost per share, or nil when there is none to
  # trust. Never queries, so a caller with a better fallback than replaying
  # through this holding's date (Trade#realized_gain_loss) can skip that replay.
  def stored_avg_cost
    Money.new(known_cost_basis, currency) if known_cost_basis
  end

  # The weighted-average cost of the position immediately before `entry`,
  # replayed from this security's trades as calculate_avg_cost does, or nil
  # when it is unknown. Realized gain prices a sale at this figure: average
  # cost does not move on a sale, but a sale that closes the position leaves
  # a row with nothing held and no basis, so `avg_cost` has no figure to give.
  #
  # Trades count when they sort strictly before `entry` in Entry.chronological
  # order, so a buy earlier the same day counts and the sale itself does not.
  # A split with an ex-date on or before the sale's date counts, since a split
  # applies at the open of its ex-date. Units a sale sells beyond the position
  # are priced at the acquisitions that cover them (.shortfall_cover_cost),
  # and the figure is the cost per unit across the whole sale.
  #
  # The trades alone miss what a provider or the user says the position cost,
  # so the replay starts over from their latest figures (.cost_anchors_before).
  # When neither gives a cost, a provider's first figure may still be on the
  # row it zeroed since (#zeroed_provider_cost).
  def avg_cost_before(entry)
    anchors = self.class.cost_anchors_before([ [ self, entry ] ]).first
    calculate_avg_cost(through: entry.date, before: entry, anchors: anchors) || zeroed_provider_cost(anchors) do
      account.trades.with_entry.where(security_id: security_id, entries: { date: date..entry.date }).where("trades.qty > 0").exists?
    end
  end

  # #avg_cost_before for many sales, as { entry id => Money or nil }, from
  # [ holding, entry ] pairs: the same trades, read through the same SQL
  # (.avg_cost_trades), replayed by the same code (.replay_avg_cost), with the
  # same lot rules and the same figures to start over from
  # (.cost_anchors_before), so the batch cannot answer differently from a sale
  # on its own. One query reads the trades, one the splits and one the figures,
  # however many sales there are. Each sale comes once, with its one basis
  # holding: the answers are keyed by the sale. A sale whose own entry is not
  # among the trades read, as an unsaved one's is not, or has moved to another
  # day since it was loaded, has no key.
  def self.avg_costs_before(pairs)
    return {} if pairs.empty?

    repeated = pairs.filter_map { |_, entry| entry.id }.tally.select { |_, count| count > 1 }.keys
    raise ArgumentError, "more than one holding for the sales #{repeated.join(", ")}" if repeated.any?

    # Sales of one position replay the same trades, so each position is read once.
    position = ->(holding) { [ holding.account_id, holding.security_id, holding.currency ] }
    readers = pairs.map(&:first).uniq(&position).index_by(&position)
    rows = avg_cost_trades(readers.values, Arel.sql("entries.created_at"), Arel.sql("entries.id")).group_by(&:first)
    splits = Security::Split.where(security_id: pairs.map { |holding, _| holding.security_id }.uniq).order(:ex_date).to_a.group_by(&:security_id)

    pairs.zip(cost_anchors_before(pairs)).each_with_object({}) do |((holding, entry), anchors), costs|
      trades = rows.fetch(readers.fetch(position.call(holding)).id, [])
      # They are in the replay's order, so the sale's place is its cutoff.
      cutoff = trades.index { |row| row.last == entry.id && row.second == entry.date }
      next if cutoff.nil?

      fifo, clamped = trades.first.values_at(AVG_COST_FIFO, AVG_COST_CLAMPED)
      average = unless fifo || (clamped && anchors.empty?)
        qty = entry.entryable.try(:qty).to_d
        sale_qty = -qty if qty.negative?
        replay_avg_cost(trades.each_with_index.map { |row, index| row[1..4] + [ index < cutoff, row[-2] ] }, splits.fetch(holding.security_id, []),
                        qty: holding.qty, date: holding.date, through: entry.date, currency: holding.currency, sale_qty: sale_qty, anchors: anchors)
      end
      costs[entry.id] = average || holding.zeroed_provider_cost(anchors) do
        trades.any? { |_, date, qty| qty.positive? && date.between?(holding.date, entry.date) }
      end
    end
  end

  # What a provider last reported for the units held before each sale's day,
  # and what the user last locked, as .replay_avg_cost starts over from them:
  # an array of CostAnchor per [ holding, entry ] pair, in the pairs' order,
  # in one query. A row a lock was only carried onto states neither, nor does
  # a provider's row that still shows a figure the user released. On a day with
  # rows in two currencies the account's wins, as in the calculators. A figure
  # in another currency converts at the last rate stored up to its day, else
  # the next one after it, and is unknown when none is stored.
  def self.cost_anchors_before(pairs)
    wanted = [ pairs.map { |holding, _| holding.account_id }, pairs.map { |holding, _| holding.security_id },
               pairs.map { |holding, _| holding.currency }, pairs.map { |_, entry| entry.date } ]
    stated = find_by_sql([ cost_anchors_sql, *wanted ]).group_by { |row| row["place"] }

    (1..pairs.size).map do |place|
      stated.fetch(place, []).uniq(&:id).map do |row|
        CostAnchor.new(date: row.date, qty: row.qty, unit_cost: row["unit_cost"], locked: row.cost_basis_locked?,
                       locked_at: row.cost_basis_locked_at)
      end
    end
  end

  # .cost_anchors_before's query: for each sale, the latest row a provider
  # reported a cost on and the latest one the user locked, oldest first. The
  # two can be the same row.
  def self.cost_anchors_sql
    unit_rate = ExchangeRate.rate_sql(from: "stated.currency", to: "wanted.currency", on: "stated.date")
    <<~SQL.squish
      SELECT stated.*, wanted.place, stated.cost_basis * #{unit_rate} AS unit_cost
      FROM unnest(ARRAY[?]::uuid[], ARRAY[?]::uuid[], ARRAY[?]::text[], ARRAY[?]::date[])
        WITH ORDINALITY AS wanted(account_id, security_id, currency, cutoff, place)
      JOIN accounts ON accounts.id = wanted.account_id
      CROSS JOIN (VALUES (FALSE), (TRUE)) AS pick(locked)
      CROSS JOIN LATERAL (
        SELECT holdings.* FROM holdings
        WHERE holdings.account_id = wanted.account_id
          AND holdings.security_id = wanted.security_id
          AND holdings.date < wanted.cutoff
          AND holdings.qty > 0
          AND NOT holdings.cost_basis_carried
          AND CASE WHEN pick.locked THEN holdings.cost_basis_locked
              ELSE holdings.account_provider_id IS NOT NULL AND holdings.cost_basis > 0
                AND (holdings.cost_basis_locked OR holdings.cost_basis_source IS DISTINCT FROM 'manual') END
        ORDER BY holdings.date DESC, (holdings.currency = accounts.currency) DESC, holdings.id
        LIMIT 1
      ) AS stated
      ORDER BY wanted.place, stated.date, stated.cost_basis_locked, pick.locked
    SQL
  end
  private_class_method :cost_anchors_sql

  # The cost a provider reported on the day the position was sold and left on
  # the row when it zeroed it. The row no longer tells how many units that
  # covered, so it prices none when units came in from that day through the
  # sale's, which the block answers, and none that an earlier figure
  # (`anchors`) speaks for.
  def zeroed_provider_cost(anchors)
    return unless qty.zero? && account_provider_id && cost_basis_source == "provider"

    stored_avg_cost unless anchors.any? || yield
  end

  # The avg-cost fallback for holdings in accounts that sell by fifo, by
  # holding id.
  # What a fifo position holds is its open lots, not a share of every
  # purchase, so the figure is their mean, as Holding::LotBook#average_cost
  # gives it; the opening lot stays out, as it does there. The stored lots
  # are the position as it stands, so they answer only for its latest row,
  # and only while they add up to it (HoldingLot.in_partition). Any other
  # row, or an open lot with no cost, is unknown: the trades' pooled average
  # is the average method's figure, not this one.
  def self.fifo_avg_costs(holdings, open_lots: nil)
    open_lots ||= open_lots_for(holdings)
    open_by_holding = holdings.to_h { |holding| [ holding, open_lots[holding.id]&.reject(&:opening?) ] }
    rates = lot_rates(open_by_holding)

    open_by_holding.to_h do |holding, open|
      value = if open&.any? && open.none? { |lot| lot.unit_cost.nil? }
        costs = open.map { |lot| lot_cost_in(lot, holding.currency, rates) }
        Money.new(costs.sum / open.sum(&:qty), holding.currency) if costs.none?(&:nil?)
      end
      [ holding.id, value ]
    end
  end

  # What an open lot cost, in `currency`. A provider can report a holding in
  # another currency than its lots, and a cost basis is what was paid then, so
  # the lot converts at the rate stored for the day it was acquired, as a
  # costed lot does in .avg_cost_lot_joins_sql, and is unknown without one: a
  # neighbouring day's rate is not used, nor is the provider, since costs are
  # read while a page renders.
  def self.lot_cost_in(lot, currency, rates)
    cost = lot.qty * lot.unit_cost
    from = Money::Currency.new(lot.currency).iso_code
    to = Money::Currency.new(currency).iso_code
    return cost if from == to

    rate = rates[[ from, to, lot.acquired_on ]]
    cost * rate if rate
  end
  private_class_method :lot_cost_in

  # The stored rates .lot_cost_in can need for these open lots, by
  # [from, to, date], in one query.
  def self.lot_rates(open_by_holding)
    wanted = open_by_holding.flat_map do |holding, open|
      Array(open).map { |lot| [ Money::Currency.new(lot.currency).iso_code, Money::Currency.new(holding.currency).iso_code, lot.acquired_on ] }
    end.uniq.reject { |from, to, _| from == to }

    ExchangeRate.where(from_currency: wanted.map(&:first).uniq, to_currency: wanted.map(&:second).uniq, date: wanted.map(&:third).uniq)
      .pluck(:from_currency, :to_currency, :date, :rate).to_h { |from, to, date, rate| [ [ from, to, date ], rate ] }
  end
  private_class_method :lot_rates

  # Each holding's open lots, by holding id, the opening lot first and then by
  # acquisition: an array for the position's latest row while its stored lots
  # add up to it (HoldingLot.in_partition), and nil for any other row, since
  # the lots are the position as it stands. Four queries for any number of
  # holdings.
  def self.open_lots_for(holdings)
    return {} if holdings.empty?

    account_ids = holdings.map(&:account_id).uniq
    security_ids = holdings.map(&:security_id).uniq
    readable = HoldingLot.in_partition(account_ids, security_ids)
    latest = Holding.where(account_id: account_ids, security_id: security_ids).group(:account_id, :security_id).maximum(:date)
    lots = HoldingLot.where(account_id: account_ids, security_id: security_ids).where("holding_lots.qty > 0")
      .left_joins(:source_entry).select("holding_lots.*, entries.entryable_id AS trade_id")
      .order(Arel.sql("holding_lots.acquired_on ASC NULLS FIRST"), "holding_lots.created_at")
      .group_by { |lot| [ lot.account_id, lot.security_id ] }

    holdings.to_h do |holding|
      key = [ holding.account_id, holding.security_id ]
      [ holding.id, (lots.fetch(key, []) if readable.include?(key) && latest[key] == holding.date) ]
    end
  end

  # #calculate_avg_cost for every holding given: the same trades, read through
  # the same SQL (.avg_cost_row_sql), replayed by the same code
  # (.replay_avg_cost), with the same lot rules (a clamped position has no
  # cost; a fifo one reads its open lots, all of them together through
  # .fifo_avg_costs), so the batch cannot answer differently from the
  # holding on its own. The trades of every holding come back in one query and
  # the splits in another, however many holdings there are. Holdings with a
  # stored cost basis are skipped, since #avg_cost never reaches the fallback
  # for them. So are holdings with unsaved changes, unsaved ones included: the
  # query reads the stored row, which is not what they hold. A caller that
  # has read the holdings' open lots (.open_lots_for) passes them as
  # `open_lots`, so they are not read again.
  def self.preload_avg_costs(holdings, open_lots: nil)
    pending = holdings.reject { |holding| holding.known_cost_basis || holding.changed? }
    return if pending.empty?

    rows = avg_cost_trades(pending) { |trades| trades.where("entries.date <= cur.date") }
      .group_by(&:first)

    # A holding with no trades has nothing to replay, so its splits are not read.
    traded = pending.select { |holding| rows.key?(holding.id) }
    splits = traded.empty? ? {} : Security::Split.where(security_id: traded.map(&:security_id).uniq, ex_date: ..traded.map(&:date).max)
      .order(:ex_date).to_a.group_by(&:security_id)

    # The account decides fifo. A holding with no row (no buy dated on or
    # before it, as with a provider row that predates its trade) still reads
    # its lots, so its account is looked up; nothing extra runs otherwise.
    unrowed = pending.reject { |holding| rows.key?(holding.id) }
    fifo_account_ids = unrowed.any? ? Account.where(id: unrowed.map(&:account_id).uniq, cost_basis_method: "fifo").pluck(:id).to_set : Set.new
    lot_costs = fifo_avg_costs(pending.select { |holding| rows.key?(holding.id) ? rows[holding.id].first[AVG_COST_FIFO] : fifo_account_ids.include?(holding.account_id) },
                               open_lots: open_lots)

    pending.each do |holding|
      holding_rows = rows.fetch(holding.id, [])
      value = if holding_rows.first&.at(AVG_COST_CLAMPED)
        nil
      elsif lot_costs.key?(holding.id)
        lot_costs[holding.id]
      else
        trade_rows = holding_rows.map { |row| row[1..4] + [ true ] }
        replay_avg_cost(trade_rows, splits.fetch(holding.security_id, []).select { |split| split.ex_date <= holding.date },
                        qty: holding.qty, date: holding.date, through: holding.date, currency: holding.currency)
      end
      holding.preload_avg_cost(value)
    end
  end

  # The trades behind each holding given, in one query, in the order they are
  # replayed: [ holding id, date, qty, unit cost, internal movement?, fifo
  # account?, clamped position?, *columns ]. A block narrows them.
  AVG_COST_FIFO = 5
  AVG_COST_CLAMPED = 6
  def self.avg_cost_trades(holdings, *columns)
    unit_cost, internal_movement = avg_cost_row_sql(holding_currency: "cur.currency", account_currency: "accounts.currency")
    trades = Holding.from("holdings cur")
      .joins(<<~SQL.squish)
        JOIN accounts ON accounts.id = cur.account_id
        JOIN entries ON entries.account_id = cur.account_id
          AND entries.entryable_type = 'Trade'
        JOIN trades ON trades.id = entries.entryable_id AND trades.security_id = cur.security_id
        LEFT JOIN exchange_rates ON (
          exchange_rates.date = entries.date AND
          exchange_rates.from_currency = trades.currency AND
          exchange_rates.to_currency = cur.currency
        )
      SQL
      .joins(avg_cost_lot_joins_sql(holding_currency: "cur.currency"))
      .where("cur.id IN (?)", holdings.map(&:id))
    trades = yield(trades) if block_given?

    trades.reorder(Arel.sql("cur.id, #{AVG_COST_REPLAY_ORDER}"))
      .pluck(Arel.sql("cur.id"), Arel.sql("entries.date"), Arel.sql("trades.qty"), Arel.sql(unit_cost), Arel.sql(internal_movement),
             Arel.sql("accounts.cost_basis_method = 'fifo'"), Arel.sql(<<~SQL.squish), *columns)
               EXISTS (
                 SELECT 1 FROM holding_lots clamped_lots
                 WHERE clamped_lots.account_id = cur.account_id
                   AND clamped_lots.security_id = cur.security_id
                   AND clamped_lots.clamped
               )
             SQL
  end
  private_class_method :avg_cost_trades

  # The order the calculators replay trades in (Holding::PortfolioCache#trades):
  # by date, then as entered, and a buy before a sale entered with it, as an
  # import stamps a day's trades with one created_at; then by id.
  AVG_COST_REPLAY_ORDER = "entries.date ASC, entries.created_at ASC, (trades.qty < 0) ASC, entries.id ASC".freeze

  # HoldingLot#manual_cost_currency of the lot joined as `lots`.
  LOT_COST_CURRENCY_SQL = "COALESCE(lots.manual_total_cost_currency, lots.currency)".freeze

  # The per-trade columns the replay reads, as SQL over `trades`, `entries` and
  # an `exchange_rates` row joined for the trade's day into the holding's
  # currency: the unit cost in the holding's currency, fee included on a
  # purchase (Holding::TradeCalculatorHelpers#effective_trade_price), or NULL
  # when a foreign trade has no usable rate; and whether it is an internal
  # movement. `holding_currency` and `account_currency` are SQL expressions.
  # The query also joins .avg_cost_lot_joins_sql: a trade whose lot the user
  # has costed counts at that cost, a transfer in included, so it is no
  # internal movement here.
  #
  # The rate a trade carries itself (extra["exchange_rate"], e.g. IBKR's
  # fx_rate_to_base) comes before the table's, as in the calculators and
  # Balance::SyncCache, but it is into the account's currency, so it only
  # applies to a holding in that currency; one a provider holds in another
  # currency converts at the table's rate alone. A rate written to `extra`
  # directly can be a plain decimal string, which Trade's validation and
  # Money#exchange_to both accept, so that counts too; anything else, an
  # exponent or an absurd length included, is not cast. A number is held to 20
  # integer digits by size, so multiplying it by the price cannot overflow the
  # query. A rate of zero or less converts nothing, so it counts as missing.
  def self.avg_cost_row_sql(holding_currency:, account_currency:)
    own_rate = <<~SQL.squish
      CASE jsonb_typeof(trades.extra->'exchange_rate')
        WHEN 'number' THEN CASE WHEN abs((trades.extra->>'exchange_rate')::numeric) < 1e20
                                THEN (trades.extra->>'exchange_rate')::numeric END
        WHEN 'string' THEN CASE WHEN trades.extra->>'exchange_rate' ~ '^[[:space:]]*[+-]?([0-9]{1,20}([.][0-9]{0,20})?|[.][0-9]{1,20})[[:space:]]*$'
                                THEN (trades.extra->>'exchange_rate')::numeric END
      END
    SQL
    rate = "CASE WHEN #{holding_currency} = #{account_currency} THEN COALESCE(#{own_rate}, exchange_rates.rate) ELSE exchange_rates.rate END"
    factor = "CASE WHEN trades.currency <> #{holding_currency} THEN CASE WHEN #{rate} > 0 THEN #{rate} END ELSE 1 END"
    lot_factor = "CASE WHEN lots.manual_total_cost = 0 OR #{holding_currency} = #{LOT_COST_CURRENCY_SQL} THEN 1 WHEN lot_rates.rate > 0 THEN lot_rates.rate END"
    lot_unit_cost = "lots.manual_total_cost / trades.qty * #{lot_factor}"
    unit_cost = <<~SQL.squish
      CASE
        WHEN lots.id IS NOT NULL THEN CASE WHEN #{lot_unit_cost} < #{HoldingLot::MAX_UNIT_COST.to_i} THEN #{lot_unit_cost} END
        WHEN trades.qty > 0 THEN (trades.price + COALESCE(trades.fee, 0) / trades.qty) * #{factor}
      END
    SQL
    internal_movement = sanitize_sql_array([ "COALESCE(trades.investment_activity_label IN (?), FALSE) AND lots.id IS NULL", Trade::INTERNAL_MOVEMENT_LABELS ])

    [ unit_cost, internal_movement ]
  end

  # The joins .avg_cost_row_sql reads a costed lot through: `lots`, the lot an
  # acquisition opened when the user has set what it cost, and `lot_rates`,
  # the rate on the acquisition's day from the currency the cost was saved in
  # into the holding's. A cost basis is what was paid then, so a
  # lot in a holding of another currency converts at that day's rate, or the
  # latest in the few days before it, as the calculators do
  # (ExchangeRate.find_or_fetch_rate), and is unknown without one. The cost is spread over the units the acquisition
  # brought in, so a later split rescales it in the replay (Holding::LotBook
  # #split) like any other lot's. The argument is a SQL expression.
  def self.avg_cost_lot_joins_sql(holding_currency:)
    <<~SQL.squish
      LEFT JOIN holding_lots lots ON lots.account_id = entries.account_id
        AND lots.source_entry_id = entries.id
        AND lots.manual_total_cost IS NOT NULL
        AND trades.qty > 0
      LEFT JOIN LATERAL (
        SELECT fx.rate FROM exchange_rates fx
        WHERE lots.id IS NOT NULL AND fx.rate > 0
          AND fx.from_currency = #{LOT_COST_CURRENCY_SQL} AND fx.to_currency = #{holding_currency}
          AND fx.date BETWEEN entries.date - #{ExchangeRate::NEAREST_RATE_LOOKBACK_DAYS} AND entries.date
        ORDER BY fx.date DESC LIMIT 1
      ) lot_rates ON TRUE
    SQL
  end

  # Replacing the cost replaces the #trend derived from it.
  def preload_avg_cost(value)
    @preloaded_avg_cost = value
    remove_instance_variable(:@trend) if defined?(@trend)
  end

  # A reload replaces the attributes, so an answer computed from the old ones
  # must go with them -- including #trend, which is derived from avg_cost,
  # and #day_change, which is derived from amount and date.
  def reload(*)
    forget_derived_answers
    super
  end

  def trend
    @trend ||= calculate_trend
  end

  # Day change based on previous holding snapshot (same account/security/currency)
  # Returns a Trend struct similar to other trend usages or nil if no prior snapshot.
  def day_change
    # Memoize even when nil to avoid repeated queries during a request lifecycle
    return @day_change if instance_variable_defined?(:@day_change)

    return (@day_change = nil) unless amount_money

    prev = account.holdings
                 .where(security_id: security_id, currency: currency)
                 .where("date < ?", date)
                 .order(date: :desc)
                 .first

    @day_change = prev&.amount_money ? Trend.new(current: amount_money, previous: prev.amount_money) : nil
  end

  def trades
    account.entries.where(entryable: account.trades.where(security: security)).reverse_chronological
  end

  def destroy_holding_and_entries!
    transaction do
      account.entries.where(entryable: account.trades.where(security: security)).destroy_all
      destroy
    end

    account.sync_later
  end

  # Returns the priority level for the current source (higher = better)
  def cost_basis_source_priority
    COST_BASIS_SOURCE_PRIORITY[cost_basis_source] || 0
  end

  # Check if this holding's cost_basis can be overwritten by the given source
  def cost_basis_replaceable_by?(new_source)
    return false if cost_basis_locked?

    new_priority = COST_BASIS_SOURCE_PRIORITY[new_source] || 0

    # Special case: when user unlocks a manual cost_basis, they're opting into
    # recalculation. Allow only "calculated" source to replace it (from trades).
    # This is the whole point of the unlock action.
    if cost_basis_source == "manual"
      return new_source == "calculated"
    end

    # Allow refreshes from the same source (e.g., new trades change calculated cost basis,
    # or providers send updated cost basis).
    new_priority >= cost_basis_source_priority
  end

  # The position's open lots, the opening lot first and then by acquisition.
  # The stored lots are the position as it stands, so only its latest row
  # shows them, and only while they add up to it (HoldingLot.in_partition).
  def open_lots
    return HoldingLot.none unless date == account.holdings.where(security_id: security_id).maximum(:date)
    return HoldingLot.none unless HoldingLot.in_partition([ account_id ], [ security_id ]).include?([ account_id, security_id ])

    HoldingLot.where(account_id: account_id, security_id: security_id).where("qty > 0")
      .order(Arel.sql("acquired_on ASC NULLS FIRST"), :created_at)
  end

  # Whether the provider supplies the position's cost: its latest row, the one
  # its lots describe, holds a provider's figure. Restatement leaves a
  # provider's rows alone, so a lot cost set under it would change nothing the
  # position shows.
  def provider_cost_position?
    latest = account.holdings.where(security_id: security_id).order(date: :desc, id: :asc).first
    latest.present? && latest.cost_basis_source == "provider" && latest.known_cost_basis.present?
  end

  # Set cost_basis from user input (locks the value). The figure covers the
  # units held now; a trade entered later is not covered by it, whatever its date.
  def set_manual_cost_basis!(value)
    update!(
      cost_basis: value,
      cost_basis_source: "manual",
      cost_basis_locked: true,
      cost_basis_carried: false,
      cost_basis_locked_qty: qty,
      cost_basis_locked_unit_cost: value,
      cost_basis_locked_at: Time.current
    )
  end

  # Unlock cost_basis to allow provider/calculated updates. A lock rolls
  # forward to later rows (Holding::Materializer), so unlocking also releases
  # this position's earlier locks, which would otherwise roll forward again
  # on the next sync, and the rows they were carried onto. A carried row
  # loses the figure too, for the next sync to work out again. A later lock
  # the user set is theirs and stays, with the rows carried from it. A lock
  # carries only within its currency, so other currencies' locks stay too.
  # A released lock keeps no trace of the quantity and figure it was set for.
  RELEASED_LOCK = { cost_basis_locked_qty: nil, cost_basis_locked_unit_cost: nil, cost_basis_locked_at: nil }.freeze

  def unlock_cost_basis!
    transaction do
      if cost_basis_carried?
        update!(cost_basis_locked: false, cost_basis_carried: false, cost_basis: nil, cost_basis_source: nil, **RELEASED_LOCK)
      else
        update!(cost_basis_locked: false, **RELEASED_LOCK)
      end

      position = account.holdings.where(security_id: security_id, currency: currency, cost_basis_locked: true)
      next_lock = position.where(cost_basis_carried: false).where("date > ?", date).minimum(:date)
      carried = position.where(cost_basis_carried: true)
      carried = carried.where("date < ?", next_lock) if next_lock
      carried.update_all(cost_basis_locked: false, cost_basis_carried: false, cost_basis: nil, cost_basis_source: nil, updated_at: Time.current, **RELEASED_LOCK)
      position.where(cost_basis_carried: false).where("date < ?", date).update_all(cost_basis_locked: false, updated_at: Time.current, **RELEASED_LOCK)
    end
  end

  # Check if this holding's security can be changed by provider sync
  def security_replaceable_by_provider?
    !security_locked?
  end

  # Check if user has remapped this holding to a different security
  # Also verifies the provider_security record still exists (FK should prevent deletion, but be safe)
  def security_remapped?
    provider_security_id.present? && security_id != provider_security_id && provider_security.present?
  end

  # Remap this holding (and all other holdings for the same security) to a different security
  # Also moves all trades for the old security to the new security
  # If the target security already has holdings on some dates, merge by combining qty/amount
  def remap_security!(new_security)
    return if new_security.id == security_id

    old_security = security

    transaction do
      # Find (date, currency) pairs where the new security already has holdings (collision keys)
      # Currency must match to merge - can't combine holdings denominated in different currencies
      collision_keys = account.holdings
        .where(security: new_security)
        .where(date: account.holdings.where(security: old_security).select(:date))
        .pluck(:date, :currency)
        .to_set

      # Process each holding for the old security. Lock the rows as they are
      # loaded, under the old security's predicate: Postgres re-checks the
      # WHERE after waiting for a lock, so a row another remap, reset or
      # delete changed first is not returned, and a row returned here cannot
      # be moved or deleted until this transaction ends. Locking by id after
      # loading would merge or overwrite a row that already moved.
      account.holdings.where(security: old_security).lock.find_each do |holding|
        if collision_keys.include?([ holding.date, holding.currency ])
          # Collision: merge into existing holding for new_security (same date AND currency).
          # Lock the target too, so a concurrent delete waits for this merge,
          # or wins first and makes find_by! raise, rather than the merge
          # writing onto a gone row.
          existing = account.holdings.lock.find_by!(security: new_security, date: holding.date, currency: holding.currency)
          merged_qty = existing.qty + holding.qty
          merged_amount = existing.amount + holding.amount

          merged_basis = merged_cost_basis_attrs(existing, holding, merged_qty)

          # amount / qty, as the calculators write amount = qty x price with
          # a positive price; that holds for a negative merged row too. Two
          # rows priced differently can net to a qty and an amount of opposite
          # signs, where that ratio would be negative. The materializer prices
          # this row at the target security's own price for the date, so keep
          # the target's price then. A merge that nets to zero units gets a
          # zero price even if the amounts leave a remainder, as before.
          merged_price = if merged_qty.zero?
            0
          elsif (merged_amount.negative? && merged_qty.positive?) || (merged_amount.positive? && merged_qty.negative?)
            existing.price
          else
            merged_amount / merged_qty
          end

          # Preserve provider tracking from the holding being destroyed
          # so subsequent syncs can find the merged holding
          merge_attrs = {
            qty: merged_qty,
            amount: merged_amount,
            price: merged_price
          }.merge(merged_basis)
          merge_attrs[:external_id] ||= holding.external_id if existing.external_id.blank? && holding.external_id.present?
          merge_attrs[:provider_security_id] ||= holding.provider_security_id || old_security.id if existing.provider_security_id.blank?
          merge_attrs[:account_provider_id] ||= holding.account_provider_id if existing.account_provider_id.blank? && holding.account_provider_id.present?
          merge_attrs[:security_locked] = true # Lock merged holding to prevent provider overwrites

          # Holdings are derived rows the materializer rebuilds (with
          # upsert_all, skipping validations), and a merged qty or amount can
          # legitimately be negative, e.g. after a full in-kind transfer out.
          # The >= 0 validations guard user edits and must not veto the merge,
          # so write only these columns. update_columns skips updated_at,
          # which update! set and other readers rely on, so set it here.
          # Destroy the source row first: its external_id is under a unique
          # index on (account_id, external_id) and is being moved onto
          # existing.
          holding.destroy!
          existing.update_columns(merge_attrs.merge(updated_at: Time.current))
        else
          # No collision: update to new security. Write only the columns this
          # remap owns, for the same reason as the merge above: a negative
          # derived row must still move.
          # The row is locked, so update_columns should always write it; it
          # returns false rather than raising if not, so fail and roll back.
          moved = holding.update_columns(
            security_id: new_security.id,
            security_locked: true,
            provider_security_id: holding.provider_security_id || old_security.id,
            updated_at: Time.current
          )
          raise ActiveRecord::RecordNotSaved.new("Holding #{holding.id} was deleted during remap", holding) unless moved
        end
      end

      # Move all trades for old security to new security, and their lots
      account.trades.where(security: old_security).update_all(security_id: new_security.id)
      lots = account.holding_lots.where(security: old_security)
      HoldingLot.move!(derived: lots.derived, opening: lots.opening, to: new_security)
    end

    # Reload self to reflect changes (may raise RecordNotFound if self was destroyed)
    begin
      reload
    rescue ActiveRecord::RecordNotFound
      nil
    end
  end

  # Reset security (and all related holdings) back to what the provider originally sent
  # Note: This moves ALL trades for current_security back to original_security. If the user
  # had legitimate trades for the target security before remapping, those would also be moved.
  # In practice this is rare since SimpleFIN doesn't provide trades, and Plaid trades would
  # typically be for real tickers not CUSTOM: ones. A more robust solution would track which
  # trades were moved during remap, but that adds significant complexity for an edge case.
  def reset_security_to_provider!
    return unless provider_security_id.present?

    current_security = security
    original_security = provider_security

    # Guard against deleted provider_security (shouldn't happen due to FK, but be safe)
    return unless original_security.present?

    transaction do
      # Reset ALL holdings that were remapped from this provider_security
      # Write only the columns the reset owns, so a negative derived row
      # still moves back (see remap_security!). Lock the rows as they are
      # loaded, under this predicate, for the same reason as there. Holdings
      # go before trades, in the order remap_security! takes them, so a remap
      # and a reset of the same security cannot each wait on the other.
      account.holdings.where(security: current_security, provider_security: original_security).lock.find_each do |holding|
        reset = holding.update_columns(
          security_id: original_security.id,
          security_locked: false,
          provider_security_id: nil,
          updated_at: Time.current
        )
        # As in remap_security!: should the write miss, fail and roll back
        # the rows already reset.
        raise ActiveRecord::RecordNotSaved.new("Holding #{holding.id} was deleted during reset", holding) unless reset
      end

      # Move trades back (see note above about limitation)
      account.trades.where(security: current_security).update_all(security_id: original_security.id)
      lots = account.holding_lots.where(security: current_security)
      HoldingLot.move!(derived: lots.derived, opening: lots.opening.where(origin_security: original_security), to: original_security)
    end

    # Reload self to reflect changes
    reload
  end

  # Check if cost_basis is known (has a source and positive value)
  def cost_basis_known?
    cost_basis.present? && cost_basis.positive? && cost_basis_source.present?
  end

  # Human-readable source label for UI display
  def cost_basis_source_label
    return nil unless cost_basis_source.present?

    I18n.t("holdings.cost_basis_sources.#{cost_basis_source}")
  end

  # The units held at the end of `date` and what each cost, by a provider's or
  # the user's word rather than by the trades. `locked_at` is when the user set
  # it, where that was recorded.
  CostAnchor = Data.define(:date, :qty, :unit_cost, :locked, :locked_at)

  # The replay #calculate_avg_cost and .preload_avg_costs share: walks `rows`
  # ([date, qty, unit cost, internal movement?, replayed?, entered at], oldest
  # first in AVG_COST_REPLAY_ORDER; only `anchors` need the last one) and
  # `splits` (ex-date order) as the calculators do, starting from the position
  # the rows do not explain, and returns the average cost in `currency`, or
  # nil when it is unknown. With `sale_qty`,
  # the units sold by the first row not replayed, the figure is that sale's
  # cost per unit: the average for the units held and the covering
  # acquisitions' cost for the rest.
  #
  # Only the book's figures are read, so it keeps no lots: a sale relieves no
  # lot and leaves the pool's average as it stood (see Holding::LotBook), so a
  # position with thousands of trades replays in time linear in its trades.
  #
  # At each of `anchors` (oldest first, all before `through`) the book starts
  # over from the quantity and cost the anchor states, whatever the rows
  # before it say. Units the rows hold beyond it stay out of the average, as
  # the opening position does. Whether an anchor already includes a trade of
  # its own date shows in its quantity: it applies where the replayed position
  # comes closest to it that day, at the end of the day on a tie. A figure the
  # user locked outranks a provider's later one until the position closes, as
  # it does in the calculators. Where the sale that closes it falls on the
  # lock's own date but was entered after the lock was set, units bought back
  # that day are not the ones it was set for, so it no longer applies.
  def self.replay_avg_cost(rows, all_splits, qty:, date:, through:, currency:, sale_qty: nil, anchors: [])
    book = Holding::LotBook.new(track_lots: false)
    transferred = false
    position = opening_position(rows, all_splits, qty: qty, date: date)
    # The opening position and each transfer in are lots of unknown cost, as
    # the calculators book them, so a sale from them relieves units the book
    # holds rather than leaving a shortfall the next buy would fill.
    book.add_unknown(position)
    splits, later_splits = all_splits.partition { |split| split.ex_date <= through }

    apply_splits = lambda do |up_to|
      while splits.any? && splits.first.ex_date <= up_to
        ratio = splits.shift.ratio
        book.split(ratio)
        position = Security::Split.scale(position, ratio)
      end
    end

    locked = false
    closest = nil
    closed_on = closed_at = nil
    start_over = lambda do |anchor|
      next if anchor.locked_at && closed_on == anchor.date && closed_at > anchor.locked_at

      gap = (position - anchor.qty).abs
      next if (locked && !anchor.locked) || (closest && gap > closest)

      closest = gap
      locked = anchor.locked
      transferred = false
      book = Holding::LotBook.new(track_lots: false)
      book.buy(anchor.unit_cost, anchor.qty)
      book.add_unknown(position - anchor.qty)
    end
    anchors = anchors.dup
    apply_anchors = lambda do |up_to|
      while anchors.any? && anchors.first.date <= up_to
        apply_splits.call(anchors.first.date)
        start_over.call(anchors.first)
        break if anchors.first.date == up_to

        anchors.shift
        closest = nil
      end
    end

    rows.each do |trade_date, trade_qty, unit_cost, internal_movement, replayed, entered_at|
      break unless replayed

      apply_anchors.call(trade_date)
      apply_splits.call(trade_date)
      previous_position = position

      # Units moved in were acquired at a price nothing here knows -- a coin
      # bought at 30k and moved in at 60k would report no gain -- so they
      # make the whole position's cost unknown. Units moved out are relieved
      # at the running average, like a sell.
      if internal_movement && trade_qty.positive?
        transferred = true
        book.add_unknown(trade_qty)
      else
        book.apply(unit_cost, trade_qty)
      end

      position += trade_qty
      # Only a genuine downward crossing through zero clears the mark, as in
      # the calculators: a position that was never positive held no units. The
      # lock ends with the position, as do units an anchor stated beyond it.
      if previous_position.positive? && position <= 0
        transferred = locked = false
        closed_on, closed_at = trade_date, entered_at
        book.sell(book.open_qty)
      end
    end
    apply_anchors.call(through)
    apply_splits.call(through)

    average = book.average_cost unless transferred
    held = [ sale_qty, book.open_qty ].min if sale_qty
    if held && held < sale_qty
      return nil if held.positive? && average.nil?

      cover = shortfall_cover_cost(rows.drop_while { |row| row[4] }.drop(1), later_splits,
                                   ahead: book.shortfall, short: sale_qty - held)
      return nil unless cover

      average = ((average || 0) * held + cover) / sale_qty
    end
    return nil unless average

    # Rounded to the scale `cost_basis` is stored at, so the figure is the one
    # the next materialization writes, not one a per-unit fee leaves at
    # 214.99999... when the stored basis reads 215. A cost too small for that
    # scale keeps its precision rather than rounding to a free position.
    rounded = average.round(columns_hash["cost_basis"].scale)
    Money.new(rounded.zero? && !average.zero? ? average : rounded, currency)
  end

  # What `short` units sold beyond the position cost, priced as
  # Holding::LotBook prices a fifo sale's shortfall (#add_lot and #cover): the
  # acquisitions in `rows`, those after the sale, fill the oldest shortfall
  # first, `ahead` being what earlier sales left uncovered, each at its own
  # cost. nil when an acquisition that covers it has no known cost (a transfer
  # in, a buy with no rate), when a split comes first (#split: a cover after
  # it is in other shares), or when the rows never cover it all.
  def self.shortfall_cover_cost(rows, splits, ahead:, short:)
    cost = BigDecimal("0")
    rows.each do |trade_date, trade_qty, unit_cost, internal_movement|
      return nil if splits.any? { |split| split.ex_date <= trade_date }
      next unless trade_qty.positive?

      ahead_filled = [ trade_qty, ahead ].min
      ahead -= ahead_filled
      filled = [ trade_qty - ahead_filled, short ].min
      next unless filled.positive?
      return nil if internal_movement || unit_cost.nil?

      cost += filled * unit_cost
      short -= filled
      return cost if short.zero?
    end
    nil
  end

  # The position held before the first of `rows`: this holding's quantity
  # with every trade and split up to its date undone, latest first. A split
  # applies at the open of its ex-date, so it is undone after that day's
  # trades.
  def self.opening_position(rows, splits, qty:, date:)
    position = qty.to_d
    pending = splits.select { |split| split.ex_date <= date }

    rows.reverse_each do |trade_date, trade_qty|
      next if trade_date > date

      position = Security::Split.unscale(position, pending.pop.ratio) while pending.any? && pending.last.ex_date > trade_date
      position -= trade_qty
    end
    pending.reverse_each { |split| position = Security::Split.unscale(position, split.ratio) }

    position
  end

  private
    # The cost basis columns for a remap merge of `moved` into `existing`.
    # The merged figure is made of the rows that hold units: a negative row
    # is units gone, not units bought, so it adds no cost, as a sale leaves
    # the per-share basis unchanged, and a lock on it is dropped with it.
    # Both holding units: the weighted blend. A figure the user locked on
    # either of those rows locks the result, so the next sync keeps it;
    # otherwise the result keeps the source of the target, or of the moved
    # row when the target holds none. A row a lock was only carried onto
    # (cost_basis_carried) is not the user's statement, so it locks nothing.
    # If any of them has no known basis (an unlocked 0 is none, as in
    # #known_cost_basis), the merged basis is unknown and unlocked: never
    # state a cost for units nobody costed. A merge that leaves no units
    # held keeps the target's basis.
    def merged_cost_basis_attrs(existing, moved, merged_qty)
      return {} unless merged_qty.positive?

      held = [ existing, moved ].select { |row| row.qty.positive? }
      unlocked = { cost_basis_locked: false, cost_basis_carried: false, **RELEASED_LOCK }
      return { cost_basis: nil, cost_basis_source: nil, **unlocked } if held.any? { |row| row.known_cost_basis.nil? }

      locks = held.select { |row| row.cost_basis_locked? && !row.cost_basis_carried? }
      blend = held.sum { |row| row.known_cost_basis * row.qty } / held.sum(&:qty)
      return { cost_basis: blend, cost_basis_source: held.first.cost_basis_source, **unlocked } if locks.empty?

      { cost_basis: blend, cost_basis_source: "manual", cost_basis_locked: true, cost_basis_carried: false, **merged_lock(locks, blend) }
    end

    # The lock the survivor states. One lock keeps its own units, figure and
    # time. Two cannot both fit in one row's lock, and mixing their times would
    # misjudge which trades either covered, so they become a new lock, set at
    # the merge, on every unit held at the blend: each row's basis already
    # applies its own lock, so that is what the user's two figures say now.
    def merged_lock(locks, blend)
      return locks.first.slice(*RELEASED_LOCK.keys).symbolize_keys if locks.one?

      { cost_basis_locked_qty: locks.sum(&:qty), cost_basis_locked_unit_cost: blend, cost_basis_locked_at: Time.current }
    end

    def forget_derived_answers
      remove_instance_variable(:@replayed_avg_cost) if defined?(@replayed_avg_cost)
      remove_instance_variable(:@preloaded_avg_cost) if defined?(@preloaded_avg_cost)
      remove_instance_variable(:@trend) if defined?(@trend)
      remove_instance_variable(:@day_change) if defined?(@day_change)
    end

    def amount_in_account_currency(unconvertible: amount)
      return amount if currency == account.currency

      Money.new(amount, currency).exchange_to(account.currency, date: date).amount
    rescue Money::ConversionError
      unconvertible
    end
    public :amount_in_account_currency

    def calculate_trend
      return nil unless amount_money
      return nil if avg_cost.nil? # Can't calculate trend without cost basis (0 is valid for airdrops)

      start_amount = qty * avg_cost

      Trend.new \
        current: amount_money,
        previous: start_amount
    end

    # calculate_avg_cost through this holding's date, once per instance, nil
    # included: a page asks a holding for its average cost several times, and
    # each answer would replay the whole history. Only this default cut-off is
    # kept; avg_cost_before replays to its own.
    def replayed_avg_cost
      return @replayed_avg_cost if defined?(@replayed_avg_cost)

      @replayed_avg_cost = calculate_avg_cost
    end

    # The weighted-average cost of the position on this holding's date, worked
    # out from the trades the way the holding calculators work it out
    # (Holding::ForwardCalculator#apply_trades), so a holding with no stored
    # basis shows the figure the next materialization would store: sells are
    # relieved at the running average, a split rescales the position at the
    # open of its ex-date, and a transfer in makes the cost unknown until the
    # position is closed. Returns nil when the cost is unknown.
    #
    # `through` is the last day replayed, the holding's own date by default.
    # `before`, an entry on that day, stops the replay just short of it
    # (avg_cost_before), and `anchors` are the figures it starts over from.
    #
    # The replay starts from the position the trades do not explain, as
    # Holding::ReverseCalculator#precompute_cost_basis seeds it from the
    # provider's snapshot: a reverse-synced account can hold shares from
    # before its first imported trade, and a sale that empties the imported
    # trades then leaves those still held, so a transfer among them stays
    # unknown. This holding's quantity, walked back through the trades and
    # splits up to its date, is that opening position; for a forward-synced
    # or manual account it is zero.
    #
    # Two lot rules come first. A clamped position holds fewer units than the
    # trades bought (see Holding::ReverseCalculator), so no figure drawn from
    # those trades alone is its cost. A fifo position holds its open lots
    # (.fifo_avg_costs), which are the position as it stands, so they say
    # nothing about the cost just before an earlier sale, and the trades'
    # pooled average is the average method's figure, not fifo's.
    def calculate_avg_cost(through: date, before: nil, anchors: [])
      return nil if before && account.cost_basis_fifo?
      return nil if anchors.empty? && HoldingLot.where(account_id: account_id, security_id: security_id, clamped: true).exists?
      return self.class.fifo_avg_costs([ self ])[id] if account.cost_basis_fifo?

      splits = Security::Split.where(security_id: security_id).order(:ex_date)
      splits = splits.where(ex_date: ..[ through, date ].max) unless before
      sale_qty = -before.entryable.qty if before && before.entryable.try(:qty).to_d.negative?
      self.class.replay_avg_cost(avg_cost_trade_rows(through: through, before: before), splits.to_a,
                                 qty: qty, date: date, through: through, currency: currency, sale_qty: sale_qty, anchors: anchors)
    end

    # This security's trades up to this holding's date and up to the replay's
    # cutoff -- `through`, or strictly before the entry `before` in the same
    # order -- oldest first in AVG_COST_REPLAY_ORDER, as
    # [date, qty, unit cost, internal movement?, replayed?, entered at] (see
    # .avg_cost_row_sql). Both sets are a prefix of that order, so the replayed
    # rows lead and one query serves the walk back to the opening position and
    # the replay. With `before`, the trades after it come too, since what
    # covers a sale beyond the position comes later.
    def avg_cost_trade_rows(through:, before:)
      quoted = { holding_currency: self.class.connection.quote(currency), account_currency: self.class.connection.quote(account.currency) }
      unit_cost, internal_movement = self.class.avg_cost_row_sql(**quoted)
      lot_joins = self.class.avg_cost_lot_joins_sql(holding_currency: quoted[:holding_currency])

      cutoff = ActiveRecord::Base.sanitize_sql_array(
        if before
          # A row comparison, so it sorts exactly as AVG_COST_REPLAY_ORDER does.
          [ "(entries.date, entries.created_at, (trades.qty < 0), entries.id) < (?, ?, ?, ?)",
            before.date, before.created_at, before.entryable.try(:qty).to_d.negative?, before.id ]
        else
          [ "entries.date <= ?", through ]
        end
      )

      account.trades
        .with_entry
        .joins(ActiveRecord::Base.sanitize_sql_array([
          "LEFT JOIN exchange_rates ON (
            exchange_rates.date = entries.date AND
            exchange_rates.from_currency = trades.currency AND
            exchange_rates.to_currency = ?
          )", currency
        ]))
        .joins(lot_joins)
        .where(security_id: security_id)
        .then { |trades| before ? trades : trades.where("(#{cutoff}) OR entries.date <= ?", date) }
        .reorder(Arel.sql(AVG_COST_REPLAY_ORDER))
        .pluck(Arel.sql("entries.date"), Arel.sql("trades.qty"), Arel.sql(unit_cost), Arel.sql(internal_movement), Arel.sql("COALESCE(#{cutoff}, FALSE)"), Arel.sql("entries.created_at"))
    end
end
