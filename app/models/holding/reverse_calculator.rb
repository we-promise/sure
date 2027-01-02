class Holding::ReverseCalculator
  include Holding::TradeCalculatorHelpers

  # Providers whose older holdings are not read as snapshots. Plaid dates a
  # sync's rows by the newest price in the payload, not by the day the
  # quantities were observed, so an older Plaid row's date is not the date of
  # its count (see #4317). An older date of these providers sets nothing: no
  # security's count is reset there, and the trades alone carry the
  # provider's history back from its latest snapshot. That latest snapshot is
  # still the provider's whole portfolio, as Account#current_holdings reads
  # it, since #4317 writes every Plaid holding of a sync on one date. Their
  # older rows are still read as prices.
  LATEST_SNAPSHOT_ONLY_PROVIDERS = %w[PlaidAccount].freeze

  # Providers whose older snapshots also say what is not held. Any other
  # processor can skip a position, a coin that did not resolve or a price
  # that was missing, and still write the rest, and nothing on the rows tells
  # that from a sale. So an older snapshot of theirs sets only the positions
  # it reports, and one it leaves out keeps the count the walk brought to it.
  WHOLE_SNAPSHOT_PROVIDERS = %w[SimplefinAccount].freeze

  attr_reader :account, :portfolio_snapshot

  def initialize(account, portfolio_snapshot:, security_ids: nil)
    @account = account
    @portfolio_snapshot = portfolio_snapshot
    @security_ids = security_ids
  end

  # Every lot of each security, the opening lot included, once #calculate has run.
  def lots_by_security
    lots_from(@lot_books)
  end

  # What each sale of each security took from which lot, once #calculate has run.
  def lot_disposals_by_security
    disposals_from(@lot_books)
  end

  # Securities whose provider quantity is below what their trades add up to.
  attr_reader :clamped_security_ids

  def calculate
    Rails.logger.tagged("Holding::ReverseCalculator") do
      precompute_cost_basis
      holdings = calculate_holdings
      Holding.gapfill(holdings)
    end
  end

  private
    # Reverse calculators will use the existing holdings as a source of security ids and prices
    # since it is common for a provider to supply "current day" holdings but not all the historical
    # trades that make up those holdings.
    def portfolio_cache
      @portfolio_cache ||= Holding::PortfolioCache.new(account, use_holdings: true, security_ids: @security_ids)
    end

    def calculate_holdings
      # Start with each provider's latest snapshot, or with no provider
      # holdings the portfolio snapshot passed in from the materializer,
      # brought forward to today first (see #starting_portfolio).
      #
      # Every security a provider has ever reported is in it, at zero if that
      # provider's latest snapshot no longer has it. A position that is gone
      # -- a sold fund, a sweep fund that settled -- then gets zero rows after
      # its last snapshot, instead of Holding.gapfill carrying its last
      # quantity forward to today.
      #
      # The walk keeps each provider's quantities apart (see
      # #apply_provider_snapshots) and sums them per security for each day.
      portfolio = starting_portfolio

      # Today's portfolio walked back through the trades and splits alone, as
      # #precompute_cost_basis replays them, for the days an older snapshot
      # holds what the trades do not explain (see #build_holdings). It is kept
      # by provider too, so each share rounds across a split as it does in
      # `portfolio`, and the two differ only where an older snapshot set a
      # quantity. A provider's latest snapshot is today's position, so both
      # walks take its reported count again on its date: brought to today
      # across a split and back, it can come out a digit off, and splits
      # before that date multiply the digit to the bound that marks a
      # quantity the trades do not explain.
      explained = portfolio

      holdings = []

      # The latest price seen for each security as the walk goes back in time,
      # for the dates nothing else can price (see #carry_price?).
      @carried_prices = latest_provider_prices
      @unpriced_days = []

      Date.current.downto(account.start_date).each do |date|
        portfolio = apply_provider_snapshots(portfolio, date)
        explained = apply_provider_snapshots(explained, date, latest_only: true)

        # If current day, always use holding prices (since that's what Plaid gives us).  For historical values, use market data (since Plaid doesn't supply historical prices)
        holdings.concat(build_holdings(total_portfolio(portfolio), date, explained: total_portfolio(explained), price_source: date == Date.current ? "holding" : nil))

        today_trades = portfolio_cache.get_trades(date: date)
        portfolio = step_back(portfolio, today_trades, date)
        explained = step_back(explained, today_trades, date)
      end

      holdings + priced_from_day_before(holdings)
    end

    # From the close of `date` to the close of the day before: the day's
    # trades, which carry no provider, are undone, then its splits.
    def step_back(portfolio, trades, date)
      portfolio
        .merge(nil => transform_portfolio(portfolio[nil], trades, direction: :reverse))
        .transform_values { |quantities| undo_splits(quantities, date) }
    end

    # The portfolio as it stands today, kept by provider as the walk keeps it
    # (see #apply_provider_snapshots).
    #
    # Each provider starts from its own latest snapshot. Two providers rarely
    # sync on the same day, and starting both from the latest date across the
    # account left out the one that synced earlier: its shares were missing
    # from today and came back on its snapshot date, so the account held more
    # the day before than today with no trade in between. A provider's latest
    # snapshot is everything it holds, so a security it reported before and
    # not there is at zero for it.
    #
    # Under nil is what no provider reports: the securities known only from
    # trades, at zero. With no provider holdings at all it is the portfolio
    # snapshot passed in from the materializer.
    def starting_portfolio
      @starting_portfolio ||= begin
        by_provider = latest_provider_portfolios
        { nil => snapshot_portfolio.except(*by_provider.values.flat_map(&:keys)) }.merge(by_provider)
      end
    end

    # { account_provider_id => { security_id => qty } }: each provider's
    # latest snapshot, read as #apply_provider_snapshots reads it on its date,
    # brought forward to today.
    def latest_provider_portfolios
      latest_reported_portfolios.to_h do |provider_id, quantities|
        date = latest_snapshot_dates[provider_id]

        [ provider_id, quantities.to_h { |security_id, qty| [ security_id, brought_to_today(security_id, qty, date) ] } ]
      end
    end

    # { account_provider_id => { security_id => qty } }: each provider's
    # latest snapshot at the count it reported on its date.
    def latest_reported_portfolios
      latest_snapshot_dates.to_h do |provider_id, date|
        [ provider_id, snapshot_quantities(provider_id, provider_snapshots[date][provider_id]) ]
      end
    end

    # { account_provider_id => the date of its latest snapshot }
    def latest_snapshot_dates
      @latest_snapshot_dates ||= provider_snapshots.keys.sort.each_with_object({}) do |date, latest|
        provider_snapshots[date].each_key { |provider_id| latest[provider_id] = date }
      end
    end

    # The portfolio snapshot passed in, brought forward to today.
    def snapshot_portfolio
      # A snapshot that reports no dates is read as current, which is what this
      # did before there were any.
      dates = portfolio_snapshot.effective_dates || {}

      portfolio_snapshot.to_h.to_h do |security_id, qty|
        [ security_id, brought_to_today(security_id, qty, dates[security_id]) ]
      end
    end

    # A quantity observed at the close of `date`, as it stands today.
    #
    # The walk below starts at `Date.current` and undoes its way back, so it
    # reads a snapshot as today's position. A provider snapshot is often older
    # than that -- a sync that failed and retried late, or a provider that had
    # not refreshed -- and a split that went ex in between has already changed
    # the share count the provider reported. Left alone, today's holding kept
    # the pre-split quantity, and the walk then *undid* that same split on the
    # way past, so the history came out short as well.
    #
    # Each quantity is carried forward by the splits between the day it was
    # observed and today. Trades in that window are a separate, older gap: this
    # calculator has always assumed the snapshot already includes them, and
    # nothing here changes that.
    def brought_to_today(security_id, qty, date)
      factor = portfolio_cache.split_factor_between(security_id, date, Date.current)
      factor == 1 ? qty : Security::Split.scale(qty, factor)
    end

    # A provider's older holdings are what the account held at the close of
    # their date. Start that day from them, rather than from the positions
    # carried back from today, so the days before derive from them: a day
    # between two syncs takes the later one, not today's quantities. An older
    # date of a provider in LATEST_SNAPSHOT_ONLY_PROVIDERS sets nothing.
    #
    # A provider's latest snapshot is where its quantities start (see
    # #starting_portfolio), read as today's position: the trades dated after
    # it are already in it. Most providers date it the day they sync, but
    # Plaid dates it by its newest price while the quantities are as of the
    # sync, and a snapshot that has not refreshed since is still the latest
    # position known. Reaching its date sets the provider's quantities again,
    # at the count it reported rather than one scaled across splits and back,
    # and leaves the trades undone since in place.
    #
    # `portfolio` is { account_provider_id => { security_id => qty } }. Each
    # provider sets only its own quantities, so an account linked to two
    # providers that both hold a security keeps the other provider's share
    # when one of them drops it. Under nil is what no provider snapshot has
    # set: the securities known only from trades, and the trades undone
    # since, which carry no provider. An older snapshot already includes the
    # trades before it, so what they explain of a security it sets leaves nil
    # there (see #unexplained_by_snapshots).
    #
    # With `latest_only`, only a provider's latest snapshot is applied, as the
    # walk of the trades alone takes it (see #calculate_holdings).
    def apply_provider_snapshots(portfolio, date, latest_only: false)
      latest, older = (provider_snapshots[date] || {}).partition { |provider_id, _| date == latest_snapshot_dates[provider_id] }.map(&:to_h)
      older = latest_only ? {} : older.except(*latest_snapshot_only_provider_ids)

      latest = latest.to_h { |provider_id, positions| [ provider_id, snapshot_quantities(provider_id, positions) ] }
      older = older.to_h do |provider_id, positions|
        [ provider_id, whole_snapshot_provider_ids.include?(provider_id) ? snapshot_quantities(provider_id, positions) : positions ]
      end

      portfolio
        .merge(nil => unexplained_by_snapshots(portfolio, older))
        .merge(latest.merge(older)) { |_provider_id, held, reported| (held || {}).merge(reported) }
    end

    # What is left under nil once the older snapshots of a date are applied.
    #
    # A trade carries no provider, so the change in a provider's own count
    # says whether an undone trade was its: from 5 shares to none, it takes
    # an undone buy of 5 with it, and from none to none it takes nothing. What
    # is left belongs to another provider that holds the security and has not
    # reported it on this date. With no such provider, the snapshots are all
    # there is to know about the security, and nothing is left.
    def unexplained_by_snapshots(portfolio, snapshots)
      reported = snapshots.values.flat_map(&:keys).uniq

      reported.each_with_object(portfolio[nil].dup) do |security_id, remaining|
        undone = remaining.delete(security_id)
        next if undone.nil? || undone.zero?
        next unless held_by_another_provider?(portfolio, snapshots, security_id)

        change = snapshots.sum do |provider_id, quantities|
          held = portfolio.dig(provider_id, security_id) || 0
          quantities.fetch(security_id, held) - held
        end
        explained = undone.positive? ? change.clamp(0, undone) : change.clamp(undone, 0)

        remaining[security_id] = undone - explained
      end
    end

    # Whether a provider holds the security that none of `snapshots` sets it for.
    def held_by_another_provider?(portfolio, snapshots, security_id)
      portfolio.any? do |provider_id, quantities|
        next false if provider_id.nil? || snapshots[provider_id]&.key?(security_id)

        (quantities[security_id] || 0).nonzero?
      end
    end

    # The quantities a provider's positions on one date set when they are its
    # whole portfolio, which also says what is *not* held: the securities it
    # reported that are missing from that date are at zero. Every provider's
    # latest snapshot is read so, as Holding::PortfolioSnapshot reads it, and
    # the older ones of WHOLE_SNAPSHOT_PROVIDERS.
    def snapshot_quantities(provider_id, positions)
      reported_security_ids[provider_id].to_h { |id| [ id, 0 ] }.merge(positions)
    end

    def latest_snapshot_only_provider_ids
      @latest_snapshot_only_provider_ids ||= provider_ids_of(LATEST_SNAPSHOT_ONLY_PROVIDERS)
    end

    def whole_snapshot_provider_ids
      @whole_snapshot_provider_ids ||= provider_ids_of(WHOLE_SNAPSHOT_PROVIDERS)
    end

    def provider_ids_of(provider_types)
      account.account_providers.where(provider_type: provider_types).pluck(:id).to_set
    end

    # { security_id => qty } summed over every provider's quantities.
    def total_portfolio(portfolio)
      portfolio.values.reduce({}) do |total, quantities|
        total.merge(quantities) { |_security_id, a, b| a + b }
      end
    end

    # { date => { account_provider_id => { security_id => qty } } } from the
    # provider-sourced holdings. A provider can have two rows for a security
    # on one date, in two currencies, as after a remap onto a security it
    # also reports, so its quantity is their sum.
    def provider_snapshots
      @provider_snapshots ||= account.holdings
        .where.not(account_provider_id: nil)
        .pluck(:date, :account_provider_id, :security_id, :qty)
        .each_with_object({}) do |(date, provider_id, security_id, qty), snapshots|
          positions = ((snapshots[date] ||= {})[provider_id] ||= {})
          positions[security_id] = (positions[security_id] || 0) + qty
        end
    end

    # { account_provider_id => Set[security_id] }: every security each
    # provider has reported.
    def reported_security_ids
      @reported_security_ids ||= provider_snapshots.values.each_with_object({}) do |by_provider, reported|
        by_provider.each do |provider_id, positions|
          (reported[provider_id] ||= Set.new).merge(positions.keys)
        end
      end
    end

    # The price on each security's most recent provider holding that holds
    # it and converts to the account's currency, to start the carry from. A
    # zero row marks a closed position and keeps whatever price that provider
    # last had, while another provider can still hold the security at its
    # own. A holding with no exchange rate to the account's currency has no
    # price to carry, so the next one down is tried: another provider's on the
    # same date, in another currency, else an older one.
    def latest_provider_prices
      provider_holdings = account.holdings.where.not(account_provider_id: nil).where.not(qty: 0)
      provider_holdings = provider_holdings.where(security_id: @security_ids.to_a) if @security_ids

      provider_holdings
        .order(date: :desc, id: :asc)
        .pluck(:security_id, :date, :price, :currency)
        .each_with_object({}) do |(security_id, date, amount, currency), prices|
          next if prices.key?(security_id)

          price = account_currency_price(amount, currency, date)
          next if price.nil?

          prices[security_id] = Security::Price.new(security_id: security_id, date: date, price: price, currency: account.currency)
        end
    end

    # { security_id => the security's most recent provider holding }
    def latest_provider_holdings
      @latest_provider_holdings ||= account.holdings.where.not(account_provider_id: nil)
        .select("DISTINCT ON (security_id) security_id, date, price, currency")
        .order(:security_id, date: :desc)
        .reject { |holding| @security_ids && !@security_ids.include?(holding.security_id) }
        .index_by(&:security_id)
    end

    # A zero quantity row only has to exist (see #carry_price?), so with no
    # price it can be given, it takes its provider's price unconverted: the
    # figure Holding::PortfolioCache#get_price falls back to, and worth
    # nothing at zero shares.
    def zero_quantity_price(security_id, date)
      holding = latest_provider_holdings[security_id]
      return unless holding

      Security::Price.new(security_id: security_id, date: date, price: holding.price, currency: account.currency)
    end

    # A provider can report a position at no units and a value, as SimpleFIN
    # does for an annuity ("shares" 0, "market_value" 1200). Its zero is not a
    # closed position, so a day without a snapshot carries that value rather
    # than nothing: the provider rows of the snapshot each provider read on
    # or before `date`, else, before its first, the earliest after it, as the
    # walk carries every other position back from a later snapshot. A
    # snapshot that does not hold the security, or holds it at no value,
    # closed it for that provider, and it adds nothing.
    #
    # The values of every provider and currency add up, in the account's
    # currency at the rate of `date`, as Balance::SyncCache values a row of
    # that day. Without a rate a value counts as it is, as it does there, and
    # since the row is in the account's currency, it is marked at 1:1 here,
    # where Balance::SyncCache can no longer tell.
    #
    # [amount, whether a value counted at 1:1]
    def valued_zero_quantity_value(security_id, date)
      holdings = valued_zero_quantity_holdings[security_id]
      return [ 0, false ] unless holdings

      counted = reported_security_ids.flat_map do |provider_id, security_ids|
        next [] unless security_ids.include?(security_id)

        dates = snapshot_dates(provider_id, security_id)
        later = dates.bsearch_index { |snapshot_date| snapshot_date > date } || dates.size
        holdings.fetch([ provider_id, dates[[ later - 1, 0 ].max] ], [])
      end
      converted = counted.map { |holding| account_currency_price(holding.amount, holding.currency, date) }

      [ counted.zip(converted).sum { |holding, amount| amount || holding.amount }, converted.any?(&:nil?) ]
    end

    # { security_id => { [account_provider_id, date] => provider holdings } }
    # for the rows at no units and a value.
    def valued_zero_quantity_holdings
      @valued_zero_quantity_holdings ||= account.holdings
        .where.not(account_provider_id: nil)
        .where(qty: 0)
        .where.not(amount: 0)
        .group_by(&:security_id)
        .transform_values { |holdings| holdings.group_by { |holding| [ holding.account_provider_id, holding.date ] } }
    end

    # The dates of the provider's snapshots that say what it holds of the
    # security, oldest first, as the walk reads them: only the latest for one
    # in LATEST_SNAPSHOT_ONLY_PROVIDERS, every one for one in
    # WHOLE_SNAPSHOT_PROVIDERS, and for the others the latest and those that
    # report the security.
    def snapshot_dates(provider_id, security_id)
      latest = latest_snapshot_dates[provider_id]
      return [ latest ] if latest_snapshot_only_provider_ids.include?(provider_id)

      @snapshot_dates ||= provider_snapshots.keys.sort.each_with_object(Hash.new { |h, k| h[k] = [] }) do |date, dates|
        provider_snapshots[date].each_key { |id| dates[id] << date }
      end
      dates = @snapshot_dates[provider_id]
      return dates if whole_snapshot_provider_ids.include?(provider_id)

      dates.select { |date| date == latest || provider_snapshots[date][provider_id].key?(security_id) }
    end

    # The conversion Holding::PortfolioCache#get_price applies, so a carried
    # price is in the same currency as every other price in the walk. Nil
    # without an exchange rate: the amount is not in the account's currency.
    def account_currency_price(amount, currency, date)
      Money.new(amount, currency).exchange_to(account.currency, date: date).amount
    rescue Money::ConversionError
      nil
    end

    # A security with no market data (offline) is priced only by its provider
    # holdings and trades, so on any other date it has no price and no row,
    # and before its first snapshot the account reads as if it never held it.
    # For those, the nearest later known price stands in. A security with
    # market data is left to it: a date it cannot price is a gap in that data,
    # not something to fill with a figure from another day.
    #
    # A zero quantity is worth nothing at any price, so it takes the carried
    # price whatever the security: the row only has to exist, to stop
    # Holding.gapfill from extending a position that has gone. A position a
    # provider reports at no units and a value is the exception (see
    # #valued_zero_quantity_value).
    def carry_price?(security_id, qty)
      qty.zero? || offline_security_ids.include?(security_id)
    end

    def offline_security_ids
      @offline_security_ids ||= portfolio_cache.get_securities.select(&:offline?).map(&:id).to_set
    end

    # The carried price as it applies on `date`. It is per share as of its own
    # date, and a split in between changed what one share is.
    def carried_price(security_id, date)
      carried = @carried_prices[security_id]
      return unless carried

      price = if date > carried.date
        factor = portfolio_cache.split_factor_between(security_id, carried.date, date)
        carried.price.to_d * factor.denominator / factor.numerator
      else
        factor = portfolio_cache.split_factor_between(security_id, date, carried.date)
        carried.price.to_d * factor.numerator / factor.denominator
      end

      Security::Price.new(security_id: security_id, date: date, price: price, currency: carried.currency)
    end

    # The day's own price, else, where #carry_price? allows, the carried one.
    #
    # Today reads holding prices first. A security with no holding today, as
    # when only a provider that synced earlier holds it, can still have a
    # quote for today, which comes before a price carried from another day
    # and before Holding.gapfill copying the day before.
    #
    # A price with no exchange rate to the account's currency is written on
    # its own date as Holding::PortfolioCache#get_price gives it, unconverted,
    # and marked so (Holding::PortfolioCache#price_at_parity?), as is a
    # calculated row's price an earlier rebuild kept at 1:1. This calculator
    # never carries either back to an earlier day, but the days after it that
    # have no price of their own still take it, mark included (see
    # #priced_from_day_before), as Holding.gapfill gave it to them before.
    #
    # [price, whether it is at 1:1], or nil.
    def price_on(security_id, qty, date, price_source)
      carry = carry_price?(security_id, qty)
      sources = [ price_source, nil ].uniq

      sources.each do |source|
        price = portfolio_cache.get_price(security_id, date, source: source)
        next unless price

        at_parity = portfolio_cache.price_at_parity?(security_id, date, source: source)
        @carried_prices[security_id] = price unless at_parity
        return [ price, at_parity ]
      end

      carried = carried_price(security_id, date) if carry
      [ carried, false ] if carried
    end

    def transform_portfolio(previous_portfolio, trade_entries, direction: :forward)
      new_quantities = previous_portfolio.dup

      trade_entries.each do |trade_entry|
        trade = trade_entry.entryable
        security_id = trade.security_id
        qty_change = trade.qty
        qty_change = qty_change * -1 if direction == :reverse
        new_quantities[security_id] = (new_quantities[security_id] || 0) + qty_change
      end

      new_quantities
    end

    # Walking back from the close of `date` to the close of the day before: once
    # the day's trades are undone, a split that went ex on `date` is undone too,
    # since it took effect at that day's open (#249).
    def undo_splits(portfolio, date)
      portfolio.to_h do |security_id, qty|
        ratio = portfolio_cache.get_split_ratio(security_id, date)
        [ security_id, ratio ? Security::Split.unscale(qty, ratio) : qty ]
      end
    end

    # A date nothing prices is left for #priced_from_day_before.
    def build_holdings(portfolio, date, explained:, price_source: nil)
      portfolio.filter_map do |security_id, qty|
        next if @security_ids && !@security_ids.include?(security_id)

        price, at_parity = price_on(security_id, qty, date, price_source)
        price ||= zero_quantity_price(security_id, date) if qty.zero?

        if price.nil?
          @unpriced_days << [ security_id, date, qty, explained[security_id] ]
          next
        end

        holding_data(security_id, date, qty, price, explained[security_id], price_at_parity: at_parity || false)
      end
    end

    # A date the walk has a quantity for and nothing prices, as for a
    # security with market data on a day its quotes miss. Holding.gapfill
    # copied the row before it whole, with its quantity, though a trade or an
    # older snapshot can have changed that since. The day keeps its own
    # quantity and takes the price of the nearest earlier row, across any
    # split in between, as Holding.gapfill would, with that row's 1:1 mark. A
    # date before the security's first price still has no row.
    def priced_from_day_before(holdings)
      priced = holdings.group_by(&:security_id).transform_values { |rows| rows.sort_by(&:date) }

      @unpriced_days.filter_map do |security_id, date, qty, explained_qty|
        rows = priced[security_id] || []
        index = rows.bsearch_index { |row| row.date >= date } || rows.size
        next if index.zero?

        before = rows[index - 1]
        price = Security::Split.unscale(before.price, portfolio_cache.split_factor_between(security_id, before.date, date))
        holding_data(
          security_id, date, qty,
          Security::Price.new(security_id: security_id, date: date, price: price, currency: before.currency),
          explained_qty,
          price_at_parity: before.price_at_parity
        )
      end
    end

    # A quantity that differs from what the trades explain (`explained_qty`)
    # came from an older snapshot: the trades say nothing of what its other
    # shares cost, or which of their lots the missing ones were, so its cost
    # is unknown that day. A difference of up to OPENING_RESIDUAL_BOUND is a
    # split's rounding, as #open_lots reads a shortfall.
    #
    # The amount adds the value of any position held at no units (see
    # #valued_zero_quantity_value) to the units at their price. Like every
    # row here it is in the account's currency, so a rebuild writes over the
    # row an earlier one wrote for the day. The row is marked at 1:1 when its
    # price was kept so for want of a rate, or such a value counted as it is.
    def holding_data(security_id, date, qty, price, explained_qty, price_at_parity:)
      unexplained = (qty - (explained_qty || 0)).abs > Holding::LotBook::OPENING_RESIDUAL_BOUND
      valued_amount, valued_at_parity = valued_zero_quantity_value(security_id, date)

      Holding::HoldingData.new(
        account_id: account.id,
        security_id: security_id,
        date: date,
        qty: qty,
        price: price.price,
        currency: price.currency,
        price_at_parity: price_at_parity || valued_at_parity,
        amount: qty * price.price + valued_amount,
        cost_basis: unexplained ? nil : cost_basis_for(security_id, date),
        cost_basis_unknown: unexplained || transferred_by?(security_id, date) || @clamped_security_ids.include?(security_id)
      )
    end

    def precompute_cost_basis
      @cost_basis_snapshots = Hash.new { |h, k| h[k] = [] }
      # Spans [start, end) during which a security still holds transferred-in units
      # of unknown cost. `end` is nil while a span is still open at the last trade.
      @unknown_spans = Hash.new { |h, k| h[k] = [] }
      @lot_books = Hash.new { |h, k| h[k] = Holding::LotBook.new(method: account.cost_basis_method) }
      open_unknown_start = {}

      # get_trades is already in replay order (date, created_at, acquisitions
      # before disposals, then id).
      # Re-sorting by date alone is unstable and could reorder same-day trades,
      # which matters because the lot book is order-sensitive once sells relieve.
      trades = portfolio_cache.get_trades
      # A scheduled trade has not happened yet, so it explains none of today's
      # position.
      trades = trades.reject { |te| te.date > Date.current }
      # A scoped run (a remap, a price sync) replays only its own securities;
      # the cache holds every trade in the account.
      trades = trades.select { |te| @security_ids.include?(te.entryable.security_id) } if @security_ids
      events = replay_events(trades)

      # A reverse-synced account can hold shares before its first imported trade,
      # because the provider gives current holdings rather than full history. Seed
      # each running position by walking the snapshot back through every imported
      # trade and split, so "position back at zero" reflects the real position,
      # not just the trades we happen to have. Across a split, "snapshot minus
      # net trades" is not that: the trades before it are in pre-split shares.
      # The walk starts from today's portfolio and undoes every split on the
      # way, rounding each provider's share as #calculate_holdings does (see
      # #opening_positions).
      snapshot = total_portfolio(starting_portfolio)
      traded = trades.map { |te| te.entryable.security_id }.uniq
      positions = opening_positions(traded, events)
      # The snapshot covers the whole account; a scoped run books only its own.
      baselines = snapshot.merge(positions)
      baselines = baselines.slice(*@security_ids) if @security_ids
      open_lots(baselines, traded: traded)

      with_manual_cost_bases(events).each do |event|
        if event.is_a?(ManualCostBasis)
          security_id = event.security_id
          next unless positions[security_id].positive?

          book = @lot_books[security_id]
          restate_at_manual_cost_basis(book, event, positions[security_id])
          record_cost_basis(security_id, event.date)
          # The user costed the units held, transferred-in ones included.
          if open_unknown_start[security_id] && book.lots.all?(&:unit_cost)
            @unknown_spans[security_id] << [ open_unknown_start[security_id], event.date ]
            open_unknown_start.delete(security_id)
          end
          next
        end

        if event.is_a?(Security::Split)
          security_id = event.security_id
          next unless positions.key?(security_id)

          positions[security_id] = Security::Split.scale(positions[security_id], event.ratio)
          @lot_books[security_id].split(event.ratio)
          record_cost_basis(security_id, event.ex_date)
          next
        end

        trade_entry = event
        trade = trade_entry.entryable
        security_id = trade.security_id
        previous_position = positions[security_id]
        positions[security_id] += trade.qty
        costed = manual_lot_cost?(trade_entry)

        if trade.internal_movement? && !costed
          # Inbound transfers make the basis unknown from that date on, unless
          # the user has said what the lot cost; outbound transfers only remove
          # units, so relieve them at the running average.
          if trade.qty.positive?
            open_unknown_start[security_id] ||= trade_entry.date
            @lot_books[security_id].add_unknown(trade.qty, source_id: trade_entry.id, acquired_on: trade_entry.date)
          else
            @lot_books[security_id].apply(effective_trade_price(trade, date: trade_entry.date), trade.qty)
          end
          record_cost_basis(security_id, trade_entry.date)
        else
          book = @lot_books[security_id]
          # Buys raise the basis; sells relieve quantity at the running average, and a
          # full liquidation resets it so a later repurchase starts from a clean basis.
          price = costed ? manual_unit_cost(trade_entry) : effective_trade_price(trade, date: trade_entry.date)
          book.apply(price, trade.qty, source_id: trade_entry.id, acquired_on: trade_entry.date,
            lot_source_id: trade.lot_source_entry_id)

          # Record the basis after each trade — including nil once a position is fully
          # closed — so cost_basis_for returns nil for the sold-out span instead of a
          # stale figure carried forward from the last buy.
          record_cost_basis(security_id, trade_entry.date)
        end

        # Close an open unknown span only on a genuine downward crossing through
        # zero. A position that was already non-positive — e.g. a gapped import
        # whose reconstructed baseline is negative — never held these units, so
        # opening and closing must not collapse onto the same trade.
        if open_unknown_start[security_id] && previous_position.positive? && positions[security_id] <= 0
          @unknown_spans[security_id] << [ open_unknown_start[security_id], trade_entry.date ]
          open_unknown_start.delete(security_id)
        end
      end

      # Spans still open at the last trade stay unknown through to the present.
      open_unknown_start.each { |security_id, start| @unknown_spans[security_id] << [ start, nil ] }

      # Splitting the snapshot back and forward again rounds; the opening lot
      # takes it (or the last open lot, once sold), so the lots add up to the
      # provider's quantity.
      snapshot.each do |security_id, qty|
        next unless @lot_books.key?(security_id)

        @lot_books[security_id].settle_opening(qty, bound: Holding::LotBook::OPENING_RESIDUAL_BOUND)
      end
    end

    # { security_id => qty } for each security in the replay before its
    # first trade or split: today's portfolio walked back through all of them
    # as the walk of the trades alone in #calculate_holdings takes it, so a
    # share rounds across a split the same way in both. Each provider's
    # quantities are undone apart and summed after, from the count the
    # provider reported on its latest snapshot's date, which is where that
    # walk takes the count again (see #apply_provider_snapshots); the splits
    # after that date are left out. A snapshot older than the account's
    # history that walk never reaches, so the provider's share starts from
    # its count brought to today and every split is undone, as there. The
    # trades, which carry no provider, are undone under nil.
    #
    # A position no imported trade touches still runs through the replay:
    # splits restate its units, and a figure the user locked on it applies.
    # A security outside a scoped run is left out.
    def opening_positions(traded, events)
      untraded = total_portfolio(starting_portfolio).keys - traded
      untraded &= @security_ids if @security_ids
      security_ids = traded + untraded
      reported = latest_reported_portfolios
      portfolio = starting_portfolio.to_h do |provider_id, quantities|
        [ provider_id, (walk_reaches_latest_snapshot?(provider_id) ? reported[provider_id] : quantities).slice(*security_ids) ]
      end
      portfolio[nil] = traded.index_with(0).merge(portfolio[nil])

      events.reverse_each do |event|
        if event.is_a?(Security::Split)
          portfolio.each do |provider_id, quantities|
            next unless quantities.key?(event.security_id)
            next if walk_reaches_latest_snapshot?(provider_id) && event.ex_date > latest_snapshot_dates[provider_id]

            quantities[event.security_id] = Security::Split.unscale(quantities[event.security_id], event.ratio)
          end
        else
          portfolio[nil][event.entryable.security_id] -= event.entryable.qty
        end
      end

      # A lock on a security the replay never held reads it at zero.
      Hash.new(0).merge(total_portfolio(portfolio))
    end

    # Whether the walk in #calculate_holdings, from today back to the
    # account's start date, reaches the provider's latest snapshot.
    def walk_reaches_latest_snapshot?(provider_id)
      provider_id.present? && latest_snapshot_dates[provider_id] >= account.start_date
    end

    # Units held before the first imported trade (or, with no trades, all the
    # provider reports) are the opening lot. Its cost is unknown to the trades,
    # so it stays out of the average, and sales relieve it like any other lot.
    # A traded position whose provider quantity is below its trades' total has
    # nothing to open and is recorded as clamped. A shortfall within the drift a
    # split's rounding leaves (OPENING_RESIDUAL_BOUND) is not one: there is
    # nothing to open either, but the trades still explain the position.
    def open_lots(baselines, traded:)
      @clamped_security_ids = Set.new
      baselines.each do |security_id, qty|
        if qty < -Holding::LotBook::OPENING_RESIDUAL_BOUND && traded.include?(security_id)
          @clamped_security_ids << security_id
        else
          @lot_books[security_id].add_unknown(qty)
        end
      end
    end

    # Trades and splits in the order they took effect. A split goes first on its
    # ex-date: it happens at the open, and that day's trades are already in
    # post-split shares. `trades` is chronological and kept in its own order.
    def replay_events(trades)
      events = trades.each_with_index.map { |entry, index| [ entry.date, 1, index, entry ] }
      events += portfolio_cache.get_splits.map { |split| [ split.ex_date, 0, 0, split ] }
      events.sort_by { |date, kind, index, _| [ date, kind, index ] }.map(&:last)
    end

    # The replay's events with each locked figure placed after its date's
    # trades, as the basis of the units held at the end of that day.
    def with_manual_cost_bases(events)
      locks = manual_cost_bases.values.flat_map(&:values)
      return events if locks.empty?

      keyed = events.each_with_index.map { |event, index| [ event.is_a?(Security::Split) ? event.ex_date : event.date, 0, index, event ] }
      keyed += locks.map { |lock| [ lock.date, 1, 0, lock ] }
      keyed.sort_by { |date, kind, index, _| [ date, kind, index ] }.map(&:last)
    end

    # [date, cost basis, whether the cost is unknown]: under fifo, whether an
    # open lot's cost is; under average, whether the pool took an unpriced buy.
    # A transfer-in leaves the average where it was, so its entry repeats the
    # last figure.
    def record_cost_basis(security_id, date)
      book = @lot_books[security_id]
      unknown = account.cost_basis_fifo? ? book.unknown_cost? : book.unpriced?
      @cost_basis_snapshots[security_id] << [ date, book.average_cost, unknown ]
    end

    # Under fifo a transfer-in or an unpriced buy stops mattering once its lot
    # is sold, so the book's own answer on the day counts; under average either
    # is unknown until the position closes.
    def transferred_by?(security_id, date)
      recorded = cost_basis_snapshot(security_id, date)&.last || false
      return recorded if account.cost_basis_fifo?

      recorded || @unknown_spans[security_id].any? { |start, stop| start <= date && (stop.nil? || date < stop) }
    end

    # A clamped position holds fewer units than its trades bought, so no
    # figure drawn from those trades is the position's.
    def cost_basis_for(security_id, date)
      return nil if transferred_by?(security_id, date) || @clamped_security_ids.include?(security_id)

      cost_basis_snapshot(security_id, date)&.second
    end

    # The last entry on or before `date`.
    def cost_basis_snapshot(security_id, date)
      snapshots = @cost_basis_snapshots[security_id]
      lo, hi, result = 0, snapshots.size - 1, nil
      while lo <= hi
        mid = (lo + hi) / 2
        if snapshots[mid][0] <= date
          result = snapshots[mid]
          lo = mid + 1
        else
          hi = mid - 1
        end
      end
      result
    end
end
