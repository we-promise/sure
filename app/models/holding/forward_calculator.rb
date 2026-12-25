class Holding::ForwardCalculator
  include Holding::TradeCalculatorHelpers

  attr_reader :account

  def initialize(account, security_ids: nil)
    @account = account
    @security_ids = security_ids
    # The lots of each security, which also give the weighted-average cost
    # basis, relieving sells so the figure stays correct after a position is
    # fully sold and repurchased.
    @lot_books = Hash.new { |h, k| h[k] = Holding::LotBook.new(method: account.cost_basis_method) }
    # Securities whose position has taken in a transfer. A coin moved in was
    # acquired at a price nothing here knows, and averaging the purchases alone
    # would apply their price to units that never cost it.
    @transferred_security_ids = Set.new
  end

  # Every lot of each security, once #calculate has run.
  def lots_by_security
    lots_from(@lot_books)
  end

  # What each sale of each security took from which lot, once #calculate has run.
  def lot_disposals_by_security
    disposals_from(@lot_books)
  end

  def clamped_security_ids
    Set.new
  end

  # holdings_from: the first day to return holdings for. Every trade is still
  # replayed from the account's start, as the lots need them all; only the
  # holding rows begin there, each as the full calculation has it on that day.
  def calculate(holdings_from: nil)
    return calculate_from(holdings_from) if holdings_from && holdings_from > account.start_date

    Rails.logger.tagged("Holding::ForwardCalculator") do
      current_portfolio = generate_starting_portfolio
      next_portfolio = {}
      holdings = []

      account.start_date.upto(Date.current).each do |date|
        trades = portfolio_cache.get_trades(date: date)
        next_portfolio = apply_trades(apply_splits(current_portfolio, date), trades)
        apply_manual_cost_bases(next_portfolio, date)
        holdings.concat(build_holdings(next_portfolio, date))
        current_portfolio = next_portfolio
      end

      Holding.gapfill(holdings)
    end
  end

  # The first day before `before` on which a security in scope's units from
  # the trades differ from stored_quantities[[security_id, date]], or nil.
  # A missing entry counts as a difference. Only days with a price count,
  # since only those get a row of their own. Rows written before a backdated
  # trade was entered, edited or deleted no longer match it. Quantities are
  # replayed as #calculate does, splits at the open and then the day's
  # trades. The lot books and transfer marks are left alone, so #calculate
  # can still run after it.
  def first_day_quantities_differ(stored_quantities, before:)
    portfolio = empty_portfolio
    in_scope = portfolio.keys

    account.start_date.upto(before.prev_day) do |date|
      portfolio = portfolio.to_h do |security_id, qty|
        ratio = portfolio_cache.get_split_ratio(security_id, date)
        [ security_id, ratio ? Security::Split.scale(qty, ratio) : qty ]
      end
      portfolio_cache.get_trades(date: date).each do |trade_entry|
        trade = trade_entry.entryable
        portfolio[trade.security_id] = (portfolio[trade.security_id] || 0) + trade.qty
      end

      in_scope.each do |security_id|
        next if stored_quantities[[ security_id, date ]] == portfolio[security_id]
        return date if portfolio_cache.get_price(security_id, date)
      end
    end

    nil
  end

  private
    # The days before `from` are replayed without building their holdings,
    # except each security's last priced day before it. Gapfill carries that
    # row on to `from` as it does in the full calculation, through any split
    # and across days with no price, so every row it returns from `from` on is
    # the one the full calculation returns.
    def calculate_from(from)
      Rails.logger.tagged("Holding::ForwardCalculator") do
        seed_dates = last_priced_dates_before(from)
        current_portfolio = generate_starting_portfolio
        holdings = []

        account.start_date.upto(Date.current).each do |date|
          trades = portfolio_cache.get_trades(date: date)
          next_portfolio = apply_trades(apply_splits(current_portfolio, date), trades)
          apply_manual_cost_bases(next_portfolio, date)
          if date >= from
            holdings.concat(build_holdings(next_portfolio, date))
          elsif (seeded = seed_dates[date])
            holdings.concat(build_holdings(next_portfolio.slice(*seeded), date))
          end
          current_portfolio = next_portfolio
        end

        Holding.gapfill(holdings).select { |holding| holding.date >= from }
      end
    end

    # The securities whose last priced day before `from` is each date. A
    # security with no price before it has nothing to carry.
    def last_priced_dates_before(from)
      security_ids = portfolio_cache.get_securities.map(&:id)
      security_ids &= @security_ids if @security_ids
      last_day = from.prev_day
      start_date = account.start_date

      last_priced = security_ids.to_h do |security_id|
        [ security_id, last_day.downto(start_date).find { |day| portfolio_cache.get_price(security_id, day) } ]
      end
      last_priced.compact.group_by(&:last).transform_values { |pairs| pairs.map(&:first) }
    end

    def portfolio_cache
      @portfolio_cache ||= Holding::PortfolioCache.new(account, security_ids: @security_ids)
    end

    def empty_portfolio
      securities = portfolio_cache.get_securities
      securities.each_with_object({}) { |security, hash| hash[security.id] = 0 }
    end

    def generate_starting_portfolio
      empty_portfolio
    end


    def build_holdings(portfolio, date, price_source: nil)
      portfolio.map do |security_id, qty|
        next if @security_ids && !@security_ids.include?(security_id)

        price = portfolio_cache.get_price(security_id, date, source: price_source)

        if price.nil?
          next
        end

        Holding::HoldingData.new(
          account_id: account.id,
          security_id: security_id,
          date: date,
          qty: qty,
          price: price.price,
          currency: price.currency,
          price_at_parity: portfolio_cache.price_at_parity?(security_id, date, source: price_source),
          amount: qty * price.price,
          cost_basis: cost_basis_for(security_id, price.currency),
          cost_basis_unknown: cost_unknown?(security_id)
        )
      end.compact
    end

    # A split takes effect at the open of its ex-date, before that day's trades,
    # which are already in post-split shares (#249). It scales the position and
    # its lot book together, so total cost carries across unchanged.
    def apply_splits(opening_portfolio, date)
      opening_portfolio.to_h do |security_id, qty|
        ratio = portfolio_cache.get_split_ratio(security_id, date)
        next [ security_id, qty ] unless ratio

        @lot_books[security_id].split(ratio)
        [ security_id, Security::Split.scale(qty, ratio) ]
      end
    end

    # Applies the day's trades in order and returns the resulting portfolio, so the
    # caller does not walk the same trades again to compute quantities.
    #
    # Buys raise a security's weighted-average cost basis; sells relieve quantity at
    # the running average and a full liquidation resets it, so a later repurchase
    # starts from a clean basis. Tracking the running position here lets an inbound
    # transfer's "unknown" mark release the moment the position hits zero — even when
    # a same-day sell-off and repurchase net back to a positive end-of-day quantity.
    def apply_trades(opening_portfolio, trade_entries)
      portfolio = opening_portfolio.dup

      trade_entries.each do |trade_entry|
        trade = trade_entry.entryable
        security_id = trade.security_id
        previous_quantity = portfolio[security_id] || 0
        manual_cost = manual_unit_cost(trade_entry)

        if trade.internal_movement? && manual_cost.nil?
          # An inbound transfer brings in units at a price nothing here knows, so
          # it makes the whole position's cost basis unknowable, unless the user
          # has said what its lot cost. An outbound transfer only removes units,
          # so relieve them at the running average (like a sell) rather than
          # leaving them to contaminate a later buy.
          if trade.qty.positive?
            @transferred_security_ids << security_id
            @lot_books[security_id].add_unknown(trade.qty, source_id: trade_entry.id, acquired_on: trade_entry.date)
          else
            @lot_books[security_id].apply(effective_trade_price(trade, date: trade_entry.date), trade.qty)
          end
        else
          price = manual_cost || effective_trade_price(trade, date: trade_entry.date)
          @lot_books[security_id].apply(price, trade.qty, source_id: trade_entry.id, acquired_on: trade_entry.date,
            lot_source_id: trade.lot_source_entry_id)
        end

        portfolio[security_id] = previous_quantity + trade.qty

        # Release the "unknown" mark only on a genuine downward crossing through
        # zero: a position that was already non-positive never held these units, so
        # opening and closing must not collapse onto the same trade.
        @transferred_security_ids.delete(security_id) if previous_quantity.positive? && portfolio[security_id] <= 0
      end

      portfolio
    end

    # A figure the user locked for a date is the basis of the units held at
    # the end of it, including transferred-in units nothing else could cost.
    # The position is unknown again only while a lot of unknown cost entered
    # after the figure is still held.
    def apply_manual_cost_bases(portfolio, date)
      manual_cost_bases.each do |security_id, by_date|
        lock = by_date[date]
        qty = portfolio[security_id]
        next unless lock && qty&.positive?

        book = @lot_books[security_id]
        restate_at_manual_cost_basis(book, lock, qty)
        @transferred_security_ids.delete(security_id) if book.lots.all?(&:unit_cost)
      end
    end

    # Returns the current cost basis for a security, or nil if nothing is held
    # or the position contains transferred-in units of unknown cost.
    def cost_basis_for(security_id, currency)
      return nil if cost_unknown?(security_id)

      @lot_books[security_id].average_cost
    end

    # Under fifo a transfer-in or an unpriced buy stops mattering once its lot
    # is sold, so the book answers; under average either is unknown until the
    # position closes.
    def cost_unknown?(security_id)
      return @lot_books[security_id].unknown_cost? if account.cost_basis_fifo?

      @transferred_security_ids.include?(security_id) || @lot_books[security_id].unpriced?
    end
end
