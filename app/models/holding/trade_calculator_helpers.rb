# Shared helpers for holding calculators (ForwardCalculator / ReverseCalculator).
# Expects the including class to expose an `account` reader and a
# `portfolio_cache`.
module Holding::TradeCalculatorHelpers
  # A per-share figure the user locked, and the units it was set for.
  ManualCostBasis = Data.define(:security_id, :date, :cost, :qty, :locked_at)

  private
    # The per-share figures the user locked on this account's holdings, by
    # security and date, in the account's currency as the lot books count.
    # Each is the basis of the units held at the end of its date, up to the
    # quantity it was set for (nil: every unit held), so the calculators
    # restate the position there and roll later trades forward from it. Rows a
    # lock was only carried onto (cost_basis_carried) are not the user's
    # statement, so they are left out. The figure is the one the user stated
    # (cost_basis_locked_unit_cost), not the blend the lock row may show; a
    # lock without one reads cost_basis. A figure with no rate for its day is
    # left out too, rather than read as the account's currency.
    def manual_cost_bases
      @manual_cost_bases ||= begin
        stated = Arel.sql("COALESCE(holdings.cost_basis_locked_unit_cost, holdings.cost_basis)")
        scope = account.holdings.where(cost_basis_locked: true, cost_basis_carried: false)
          .where("COALESCE(holdings.cost_basis_locked_unit_cost, holdings.cost_basis) IS NOT NULL")
        scope = scope.where(security_id: @security_ids) if @security_ids
        # Account-currency rows sort last, so on a date locked in two currencies they win.
        scope.order(Arel.sql("holdings.currency = #{ActiveRecord::Base.connection.quote(account.currency)}"))
          .pluck(:security_id, :date, stated, :currency, :cost_basis_locked_qty, :cost_basis_locked_at)
          .each_with_object(Hash.new { |h, k| h[k] = {} }) do |(security_id, date, cost, currency, qty, locked_at), bases|
            converted = currency == account.currency ? cost : manual_cost_in_account_currency(cost, currency, date)
            bases[security_id][date] = ManualCostBasis.new(security_id:, date:, cost: converted, qty:, locked_at:) if converted
          end
      end
    end

    # Restates a security's lot book at the user's figure for the `held` units
    # at the end of its date. Units in lots from trades entered after the
    # figure keep their own cost, whatever the trades' dates: a sale entered
    # later relieves every lot, so the units the figure still covers are what
    # is held less what those later lots still hold, never more than the
    # quantity it was set for. A lock from before the time was recorded
    # covers the quantity it was set for.
    def restate_at_manual_cost_basis(book, lock, held)
      covered = lock.qty.nil? ? held : [ lock.qty, held ].min
      if lock.locked_at
        entered_later = book.lots.sum(BigDecimal("0")) { |lot| entered_after?(lot.source_id, lock.locked_at) ? lot.qty : 0 }
        covered = [ covered, held - entered_later ].min.clamp(0, held)
      end
      book.restate(lock.cost, held_qty: held, covered_qty: covered) { |lot| trade_entry_order[lot.source_id] }
    end

    def entered_after?(source_id, time)
      created_at = trade_entry_created_at[source_id]
      created_at.present? && created_at > time
    end

    def trade_entry_created_at
      @trade_entry_created_at ||= portfolio_cache.get_trades.to_h { |entry| [ entry.id, entry.created_at ] }
    end

    # Each trade entry's place in the order it was entered.
    def trade_entry_order
      @trade_entry_order ||= portfolio_cache.get_trades
        .sort_by { |entry| [ entry.created_at, entry.id ] }
        .each_with_index.to_h { |entry, index| [ entry.id, index ] }
    end

    def manual_cost_in_account_currency(cost, currency, date)
      Money.new(cost, currency).exchange_to(account.currency, date: date).amount
    rescue Money::ConversionError
      nil
    end

    # A book that keeps no lots (the tracker before lots) has none to give.
    def lots_from(books)
      books.filter_map { |security_id, book| [ security_id, book.ledger ] if book.respond_to?(:ledger) }.to_h
    end

    def disposals_from(books)
      books.filter_map { |security_id, book| [ security_id, book.disposals ] if book.respond_to?(:disposals) }.to_h
    end

    # The cost per unit the user set for the lot an acquisition opened: the
    # parcel's total over the units the trade brought in, so later splits and
    # sales scale it like any other lot cost. nil where the lot has none, and
    # where its figure has no rate into the account's currency or no longer
    # fits the unit cost column in it (#manual_lot_cost? tells these apart from
    # a lot with none).
    def manual_unit_cost(trade_entry)
      return unless manual_lot_cost?(trade_entry)

      total, currency = manual_lot_costs[trade_entry.id]
      # Converted here, not for every lot up front: a lookup can ask the provider.
      # Nothing is nothing in any currency.
      total = manual_cost_in_account_currency(total, currency, trade_entry.date) if total.nonzero? && currency != account.currency
      unit_cost = total / trade_entry.entryable.qty if total
      unit_cost if unit_cost && unit_cost < HoldingLot::MAX_UNIT_COST
    end

    # Whether the user set what the lot cost. Their figure then stands in for
    # the trade's price even when it cannot be converted: the cost is unknown,
    # not the price they replaced.
    def manual_lot_cost?(trade_entry)
      trade_entry.entryable.qty&.positive? && manual_lot_costs.key?(trade_entry.id)
    end

    # The users' totals, each with its currency. Keyed by the acquiring entry,
    # which is unique in the account. Not scoped to the run's securities: a
    # trade can move to another security before its lot does, and its lot's
    # figure still applies to it.
    def manual_lot_costs
      @manual_lot_costs ||= HoldingLot.derived.where(account_id: account.id).where.not(manual_total_cost: nil)
        .to_h { |lot| [ lot.source_entry_id, [ lot.manual_total_cost, lot.manual_cost_currency ] ] }
    end

    # Converts a trade's price into the account's currency at the rate of the
    # day it was made, or nil when there is no rate for that day.
    def converted_trade_price(trade, date:)
      convert_to_account_currency(trade.price, trade, date: date)
    end

    # Same, for the fee the trade was charged.
    def converted_trade_fee(trade, date:)
      fee = trade.fee || 0
      return fee if fee.zero?

      convert_to_account_currency(fee, trade, date: date)
    end

    # What the units actually cost, per unit.
    #
    # An acquisition fee is part of the cost of the position, so it belongs in
    # the basis. Providers record it on the trade -- `trades.fee` -- but nothing
    # reads it, so the basis, and every gain derived from it, understates what
    # the purchase cost. The only way to get a fee-inclusive basis today is to
    # fold the fee into `price` by hand, which loses the fee as a separate fact.
    #
    # Only acquisitions are adjusted. The cost-basis tracker relieves a disposal
    # at the running average and never reads its price, so a disposal's fee has
    # no effect on the basis here. That fee belongs on the proceeds side, in
    # Trade#calculate_realized_gain_loss, which does not deduct it yet. A
    # disposal's price is returned unchanged rather than as a fee-adjusted figure
    # that nothing should use.
    def effective_trade_price(trade, date:)
      price = converted_trade_price(trade, date: date)
      return price unless trade.qty&.positive?

      fee = converted_trade_fee(trade, date: date)
      return nil if price.nil? || fee.nil?
      return price if fee.zero?

      price + (fee / trade.qty)
    end

    # The rate on the trade's own day: a basis is what was paid then, and must
    # not drift with the exchange rate afterwards. A rate the trade carries
    # itself (`extra["exchange_rate"]`, e.g. IBKR's fx_rate_to_base) comes
    # first. Cash in a different foreign currency uses its own dated rate. No rate means
    # the amount in the account's currency is unknown -- not the raw figure,
    # which is what a rate of 1.0 would give -- the same answer
    # Trade#calculate_realized_gain_loss gives.
    def convert_to_account_currency(amount, trade, date:)
      Money.new(amount, trade.currency)
        .exchange_to(account.currency, date: date, custom_rate: trade.exchange_rate)
        .amount
    rescue Money::ConversionError
      nil
    end
end
