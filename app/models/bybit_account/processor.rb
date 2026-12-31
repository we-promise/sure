# frozen_string_literal: true

# Turns a Bybit account's stored balances and history into Sure's records:
# today's holdings, the account balance, and an entry for every movement in
# BybitAccount::Activity.
#
# Every coin is a position; only fiat is cash. So a swap between two coins --
# BTC bought with USDT, or a convert of one coin into another -- is two trades
# of equal and opposite amount, one per coin, and moves no cash: valued in USD,
# a USD stablecoin at one dollar and any other coin at its price that day. A
# swap with fiat on one side is one trade whose amount is that fiat.
#
# A coin deposited, withdrawn, or paid as a fee moves units and no cash, so it
# is a trade with a zero amount at the coin's price that day, as Kraken's
# crypto ledger rows are. Its cost is unknown to Sure, so a deposit is labelled
# Transfer.
class BybitAccount::Processor
  SOURCE = "bybit"

  attr_reader :bybit_account

  def initialize(bybit_account)
    @bybit_account = bybit_account
  end

  # The time each quantity-moving entry's movement happened, keyed by the
  # external_id the entry is imported under.
  def self.move_times_by_external_id(bybit_account)
    BybitAccount::Activity.new(bybit_account).events.each_with_object({}) do |event, times|
      external_ids_for(event).each { |external_id| times[external_id] = event.time }
    end
  end

  def self.external_ids_for(event)
    event.is_a?(BybitAccount::Activity::Swap) ? [ "#{event.id}_in", "#{event.id}_out" ] : [ event.id ]
  end

  def process
    return unless account.present?

    holdings_processor = BybitAccount::HoldingsProcessor.new(bybit_account)
    holdings_processor.process
    process_account!
    process_activity
    holdings_processor.discard_overtaken_snapshots

    # The account was created, and anchored, before any of this history
    # existed. Now that it does, the anchor has to precede it.
    account.ensure_opening_anchor_precedes_entries
  end

  private

    def account
      bybit_account.current_account
    end

    def family_currency
      bybit_account.family.currency
    end

    def process_account!
      amount, stale, rate_date = bybit_account.usd_to_family((bybit_account.current_balance || 0).to_d)

      account.update!(balance: amount, cash_balance: 0, currency: family_currency)

      stale_extra = stale ? { "stale_rate" => true, "rate_date_used" => rate_date&.to_s, "rate_target_date" => Date.current.to_s } : { "stale_rate" => false }
      bybit_account.update!(extra: bybit_account.extra.to_h.deep_merge("bybit" => stale_extra))
    end

    def process_activity
      events = BybitAccount::Activity.new(bybit_account).events
      @existing = account.entries.where(source: SOURCE)
                         .pluck(:external_id, :user_modified, Arel.sql("(SELECT trades.extra -> 'bybit' ->> 'price_missing' FROM trades " \
                                                                        "WHERE entries.entryable_type = 'Trade' AND trades.id = entries.entryable_id)"))
                         .to_h { |external_id, user_modified, price_missing| [ external_id, { user_modified:, price_missing: price_missing == "true" } ] }

      warm_prices(events)

      events.each do |event|
        case event
        when BybitAccount::Activity::Swap then process_swap(event)
        when BybitAccount::Activity::Transfer then process_unit_movement(event, qty: event.direction == :in ? event.qty : -event.qty)
        when BybitAccount::Activity::Fee then process_unit_movement(event, qty: -event.qty)
        end
      rescue StandardError => e
        capture("Failed to import Bybit movement #{event.id}: #{e.class}: #{e.message}", level: "error")
      end
    end

    def process_swap(swap)
      return if self.class.external_ids_for(swap).any? { |external_id| @existing.key?(external_id) }
      return if swap.give_qty <= 0 || swap.get_qty <= 0

      give_fiat = BybitAccount.fiat?(swap.give_coin)
      get_fiat = BybitAccount.fiat?(swap.get_coin)
      date = swap.time.to_date

      # Fiat for fiat moves cash between two currencies and no position.
      return if give_fiat && get_fiat

      if give_fiat
        create_trade(swap, "#{swap.id}_in", coin: swap.get_coin, qty: swap.get_qty, amount: swap.give_qty, currency: swap.give_coin, label: "Buy")
      elsif get_fiat
        create_trade(swap, "#{swap.id}_out", coin: swap.give_coin, qty: -swap.give_qty, amount: -swap.get_qty, currency: swap.get_coin, label: "Sell")
      else
        value = swap_value_usd(swap, date)
        return capture("No USD price for #{swap.give_coin} or #{swap.get_coin} on #{date}; Bybit movement #{swap.id} waits for one") if value.nil?

        Entry.transaction do
          create_trade(swap, "#{swap.id}_in", coin: swap.get_coin, qty: swap.get_qty, amount: value, currency: "USD", label: "Buy")
          create_trade(swap, "#{swap.id}_out", coin: swap.give_coin, qty: -swap.give_qty, amount: -value, currency: "USD", label: "Sell")
        end
      end
    end

    # A swap's worth in USD: the stablecoin side's quantity when it has one,
    # else either coin at its price that day.
    def swap_value_usd(swap, date)
      return swap.give_qty if BybitAccount.usd_stablecoin?(swap.give_coin)
      return swap.get_qty if BybitAccount.usd_stablecoin?(swap.get_coin)

      [ [ swap.get_coin, swap.get_qty ], [ swap.give_coin, swap.give_qty ] ].each do |coin, qty|
        price = usd_price_on(coin, date)
        return qty * price if price
      end

      nil
    end

    def create_trade(event, external_id, coin:, qty:, amount:, currency:, label:)
      security = resolve_security(coin)
      raise ArgumentError, "#{coin} cannot be tracked as a security" unless security

      account.entries.create!(
        date: event.time.to_date,
        name: "#{label} #{format_qty(qty)} #{coin}",
        amount: amount,
        currency: currency,
        external_id: external_id,
        source: SOURCE,
        entryable: Trade.new(
          security: security,
          qty: qty,
          price: (amount.abs / qty.abs).round(10),
          currency: currency,
          investment_activity_label: label,
          extra: { "bybit" => { "movement_id" => event.id } }
        )
      )
    end

    # Units in or out with no cash leg: a deposit, a withdrawal, or a fee taken
    # in a coin. Fiat moved this way is cash, and a transaction.
    def process_unit_movement(event, qty:)
      existing = @existing[event.id]
      return reprice(event) if existing && existing[:price_missing] && !existing[:user_modified]
      return if existing

      if BybitAccount.fiat?(event.coin)
        create_cash_movement(event, qty)
      else
        create_unit_trade(event, qty)
      end
    end

    def create_unit_trade(event, qty)
      security = resolve_security(event.coin)
      raise ArgumentError, "#{event.coin} cannot be tracked as a security" unless security

      price = usd_price_on(event.coin, event.time.to_date)
      label = unit_label(event)
      extra = { "movement_id" => event.id }
      extra["price_missing"] = true if price.nil?

      account.entries.create!(
        date: event.time.to_date,
        name: "#{unit_name(event)} #{format_qty(qty)} #{event.coin}",
        amount: 0,
        currency: "USD",
        external_id: event.id,
        source: SOURCE,
        entryable: Trade.new(security: security, qty: qty, price: price || 0, currency: "USD",
                             investment_activity_label: label, extra: { "bybit" => extra })
      )
    end

    # A coin's price can be missing on one sync and found on the next.
    def reprice(event)
      price = usd_price_on(event.coin, event.time.to_date)
      return if price.nil?

      trade = account.entries.find_by!(external_id: event.id).entryable
      extra = trade.extra.deep_dup
      extra["bybit"]&.delete("price_missing")
      trade.update!(price: price, extra: extra)
    end

    # Sure's convention: negative is money in.
    def create_cash_movement(event, qty)
      fee = event.is_a?(BybitAccount::Activity::Fee)

      account.entries.create!(
        date: event.time.to_date,
        name: "#{unit_name(event)} #{format_qty(qty)} #{event.coin}",
        amount: -qty,
        currency: event.coin,
        external_id: event.id,
        source: SOURCE,
        entryable: Transaction.new(
          kind: fee ? "standard" : "funds_movement",
          investment_activity_label: fee ? "Fee" : (qty.positive? ? "Contribution" : "Withdrawal"),
          extra: { "bybit" => { "movement_id" => event.id } }
        )
      )
    end

    def unit_label(event)
      event.is_a?(BybitAccount::Activity::Fee) ? "Fee" : Trade::TRANSFER_LABEL
    end

    def unit_name(event)
      return "Fee" if event.is_a?(BybitAccount::Activity::Fee)

      event.direction == :in ? "Deposit" : "Withdrawal"
    end

    def format_qty(qty)
      qty.abs.round(8).to_s("F").sub(/\.?0+\z/, "")
    end

    def resolve_security(coin)
      @securities ||= {}
      @securities.fetch(coin) { @securities[coin] = Onchain::SecurityResolver.resolve(symbol: coin, canonicalize: false) }
    end

    # One bulk price request per coin for the span its movements cover, so the
    # per-movement lookups below are database reads.
    def warm_prices(events)
      spans = {}
      events.each do |event|
        coins = event.is_a?(BybitAccount::Activity::Swap) ? event.coins : [ event.coin ]
        coins.reject { |coin| BybitAccount.fiat?(coin) || BybitAccount.usd_stablecoin?(coin) }.each do |coin|
          date = event.time.to_date
          span = (spans[coin] ||= [ date, date ])
          span[0] = date if date < span[0]
          span[1] = date if date > span[1]
        end
      end

      spans.each do |coin, (from, to)|
        resolve_security(coin)&.import_provider_prices(start_date: from, end_date: to)
      rescue StandardError => e
        capture("Could not load #{coin} prices: #{e.message}")
      end
    end

    # A coin's USD price on a date, or nil when Sure has none.
    def usd_price_on(coin, date)
      return 1.to_d if BybitAccount.usd_stablecoin?(coin)

      price = resolve_security(coin)&.prices&.find_by(date: date)
      return nil if price&.price.blank? || price.price.zero?

      Money.new(price.price, price.currency).exchange_to("USD", date: date).amount
    rescue Money::ConversionError
      nil
    end

    def capture(message, level: "warn")
      DebugLogEntry.capture(
        category: "provider_sync_error",
        level: level,
        message: message,
        source: self.class.name,
        provider_key: "bybit",
        family: bybit_account.family,
        account_provider: bybit_account.account_provider
      )
    end
end
