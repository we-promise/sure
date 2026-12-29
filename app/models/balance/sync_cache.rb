class Balance::SyncCache
  # Significant digits of a unit price taken from a holding's amount and quantity.
  UNIT_PRICE_DIGITS = 30

  # A holding's price and amount are stored at four places, so a unit under
  # 0.00005 reads 0 beside the amount. That rounding moves an amount of
  # PRECISE_AMOUNT or more by at most 0.005%, and a position worth less than
  # SMALLEST_STORED_VALUE can read 0 in both.
  PRECISE_AMOUNT = 1
  SMALLEST_STORED_VALUE = BigDecimal("0.0001")

  # start_date skips entries before it; only safe when the caller seeds balances from a persisted prior day.
  #
  # `report_missing_rates: false` is for read paths. A page render must not
  # write diagnostics for data the next sync will inspect anyway.
  def initialize(account, start_date: nil, report_missing_rates: true)
    @account = account
    @start_date = start_date
    @report_missing_rates = report_missing_rates
    @unconvertible_entry_count = 0
    @unconvertible_holding_count = 0
  end

  # How many entries were left out of the balance calculation because no exchange rate was
  # available to convert them into the account's currency. Populated once `converted_entries`
  # has run; zero on a healthy sync.
  def unconvertible_entry_count
    entries_by_date
    @unconvertible_entry_count
  end

  # How many holdings were counted at a 1:1 rate for the same reason, overstating or
  # understating the holdings total by the FX gap. Populated once `holdings_value_by_date`
  # has run; zero on a healthy sync.
  def unconvertible_holding_count
    holdings_value_by_date
    @unconvertible_holding_count
  end

  # Every entry the calculation uses: settled, without split parents or
  # future-dated ones, and converted into the account's currency.
  def entries
    converted_entries
  end

  def get_valuation(date)
    entries_by_date[date]&.find { |e| e.valuation? }
  end

  def get_holdings_value(date)
    holdings_value_by_date[date] || 0
  end

  # The quantities of `security_id` in the priced holdings of the day before
  # `date` and of `date`: 0 when they hold none or have no price for it. A
  # position too small to show in either column still counts beside a day whose
  # price is itself stored as 0, if at that day's amount per unit it is too
  # small as well (all but a few units of such a security can leave in a day).
  # Indexed per security on first ask, so a sync that never asks builds no
  # index.
  def valued_holding_qtys(security_id, date)
    before, on = [ date.prev_day, date ].map { |day| valued_holdings(security_id).fetch(day, []) }

    [
      before.sum(&:qty) + qty_too_small_to_value(security_id, date.prev_day, beside: on),
      on.sum(&:qty) + qty_too_small_to_value(security_id, date, beside: before)
    ]
  end

  # The trades of `security_id` on `date`. A day's trades are grouped once,
  # on the first ask.
  def get_security_trades(security_id, date)
    @security_trades ||= {}
    @security_trades[date] ||= get_entries(date).select(&:trade?).group_by { |e| e.entryable.security_id }
    @security_trades[date].fetch(security_id, [])
  end

  # The price the priced holdings value a unit of `security_id` at on `date`,
  # in the account's currency and converted as their value is, for moving
  # `qty` units of it. The day's row is asked first, then the day before's if
  # that held shares (a position that left whole, with nothing recorded after
  # it), in the shares of `date`: a split going ex that day leaves the position
  # worth what it was.
  #
  # The amount is what the balance books, and the stored price may be rounded
  # short of it, so a row that holds all of `qty` gives its amount over its
  # quantity: the amount's rounding, over a row at least as big as `qty`, costs
  # the flow no more than its own. A row that holds less gives its price (the
  # amount of what is left says little of the price of what went).
  #
  # A price stored as 0 says nothing, so such a row gives its amount over its
  # quantity, if the amount is precise enough or the row holds what the day's
  # cashless transfers net to; otherwise the day before's is asked, unless its
  # price is above 0, which a day stored at 0 shows to be out of date. Which
  # row is asked never depends on `qty`, so a day's transfers share it. nil
  # when neither row can give a price.
  def valued_holding_price(security_id, date, qty:)
    rows = valued_holdings(security_id)
    on = rows[date]&.first
    before = rows[date.prev_day]&.find { |h| h.qty.positive? }
    before = nil if on&.price&.zero? && before&.price&.positive?
    candidates = [ on, before ].compact
    holds = ->(h, moved) { qty_in_shares_of(h, security_id, date) >= moved.abs }
    row = candidates.find do |h|
      h.price.positive? || h.amount >= PRECISE_AMOUNT || holds.(h, transferred_qty(security_id, date))
    end
    return nil unless row

    unit_price = row.price.zero? || holds.(row, qty) ? row.amount.div(row.qty, UNIT_PRICE_DIGITS) : row.price
    rate = holding_rate(row.currency, row.date)
    price = rate.is_a?(Money::ConversionError) ? unit_price : unit_price * rate
    ratio = split_ratio(security_id, date) if row.date != date
    ratio ? Security::Split.unscale(price, ratio) : price
  end

  # The ratio of the split of `security_id` going ex on `date`, nil when there
  # is none. Loaded per security on first ask.
  def split_ratio(security_id, date)
    @split_ratios ||= {}
    @split_ratios[security_id] ||= Security::Split.where(security_id: security_id).to_h { |split| [ split.ex_date, split.ratio ] }
    @split_ratios[security_id][date]
  end

  # True when that date's holdings value counted a holding at 1:1, so the
  # balance built from it is wrong by the FX gap: converted here for want of a
  # rate (see #holdings_value_by_date), or priced so by the holdings calculator
  # (Holding::PortfolioCache#price_at_parity?), which stores it in the
  # account's currency and marks the row. A zero-amount row, such as a
  # sold-out position the calculator still prices, misstates nothing.
  def holdings_valued_at_parity?(date)
    holdings_valuation.parity_dates.include?(date)
  end

  def get_entries(date)
    entries_by_date[date]&.select { |e| e.transaction? || e.trade? } || []
  end

  # Every entry converted to the account currency, in date order.
  def entries
    converted_entries
  end

  # One replay per loan per cache, so a calculator that asks twice does not
  # walk the ledger twice.
  def loan_principal_payments(loan)
    @loan_principal_payments ||= {}
    @loan_principal_payments[loan.id] ||= Loan::PrincipalPayments.for(loan, entries: entries)
  end

  private
    attr_reader :account

    def entries_by_date
      @entries_by_date ||= converted_entries.group_by(&:date)
    end

    HoldingsValuation = Data.define(:totals, :parity_dates)

    def holdings_value_by_date
      holdings_valuation.totals
    end

    def holdings_valuation
      @holdings_valuation ||= begin
        missing_rate_pairs = []
        parity_dates = Set.new
        priced_at_parity_count = 0

        totals = account.holdings.each_with_object(Hash.new(0)) do |h, acc|
          rate = holding_rate(h.currency, h.date)
          if rate.is_a?(Money::ConversionError)
            # Fall back to a 1:1 rate, which misstates the holding by the FX gap. Excluding it
            # instead would be worse here: `BaseCalculator#derive_cash_balance_on_date_from_total`
            # derives cash as `total_balance - holdings_value`, so a dropped holding reappears
            # as phantom cash. Report it rather than silently accepting the wrong number.
            converted = h.amount
            @unconvertible_holding_count += 1
            parity_dates << h.date unless h.amount.zero?
            missing_rate_pairs |= [ [ rate.from_currency, rate.to_currency ] ]
          else
            converted = h.amount * rate
          end
          if h.price_at_parity
            priced_at_parity_count += 1
            parity_dates << h.date unless h.amount.zero?
          end
          acc[h.date] += converted
        end

        # A row the holdings calculator priced at 1:1 is already in the account's
        # currency, so its pair is not known here; it is counted beside the rest.
        at_parity_count = @unconvertible_holding_count + priced_at_parity_count
        if at_parity_count.positive?
          report_missing_rates(
            message: "Valued #{at_parity_count} #{"holding".pluralize(at_parity_count)} at a 1:1 rate: no exchange rate available",
            counts: { unconvertible_holding_count: @unconvertible_holding_count, priced_at_parity_holding_count: priced_at_parity_count },
            missing_rate_pairs: missing_rate_pairs
          )
        end

        HoldingsValuation.new(totals: totals, parity_dates: parity_dates)
      end
    end

    # The rate holdings in `currency` on `date` are converted at, or the error
    # where there is none (they count 1:1). Looked up once, so the holdings
    # value and a transfer of the position can't disagree.
    def holding_rate(currency, date)
      @holding_rates ||= {}
      @holding_rates[[ currency, date ]] ||= begin
        Money.new(1, currency).exchange_to(account.currency, date: date).amount
      rescue Money::ConversionError => error
        error
      end
    end

    # The rows that give the position a value: a price, or, where the price is
    # under the stored scale and reads 0, an amount for a quantity held. A day
    # with a price above 0 takes only such rows.
    def valued_holdings(security_id)
      @valued_holdings ||= {}
      @valued_holdings[security_id] ||= holdings_by_security.fetch(security_id, []).select { |h| valued?(h) }
        .group_by(&:date)
        .transform_values { |rows| rows.select { |h| h.price.positive? }.presence || rows }
    end

    # What the cashless transfers of `security_id` on `date` net to, summed once.
    def transferred_qty(security_id, date)
      @transferred_qtys ||= {}
      @transferred_qtys[[ security_id, date ]] ||= get_security_trades(security_id, date)
        .select { |e| e.amount.zero? && e.entryable.cashless_transfer? && !e.entryable.conversion_leg?(e.source) }
        .sum { |e| e.entryable.qty }
    end

    def valued?(holding)
      holding.price.positive? || (holding.price.zero? && holding.qty.positive? && holding.amount.positive?)
    end

    # The quantity of the rows of `date` with neither price nor amount, when a
    # row `beside` them (the other day of the pair) has its price stored as 0
    # and its amount per unit puts them under the smallest stored value too.
    def qty_too_small_to_value(security_id, date, beside:)
      reference = beside.find { |h| h.price.zero? }
      return 0 unless reference

      qty = blank_holdings(security_id).fetch(date, []).sum(&:qty)
      qty * reference.amount < SMALLEST_STORED_VALUE * reference.qty ? qty : 0
    end

    # The rows that hold a quantity with neither price nor amount.
    def blank_holdings(security_id)
      @blank_holdings ||= {}
      @blank_holdings[security_id] ||= holdings_by_security.fetch(security_id, [])
        .select { |h| h.qty.positive? && h.price.zero? && h.amount.zero? }
        .group_by(&:date)
    end

    # A holding `row`'s quantity in the shares of `date`.
    def qty_in_shares_of(row, security_id, date)
      ratio = split_ratio(security_id, date) if row.date != date
      ratio ? Security::Split.scale(row.qty, ratio) : row.qty
    end

    # Grouped in one pass on the first ask, so a sync that moves many
    # securities reads the holdings once.
    def holdings_by_security
      @holdings_by_security ||= account.holdings.group_by(&:security_id)
    end

    def converted_entries
      # Scheduled (future-dated) entries are excluded from balance calculations
      # entirely -- they must not affect the account's current balance until
      # their date arrives. A daily sync naturally picks them up once "today"
      # reaches their date (see Entry#scheduled?).
      @converted_entries ||= begin
        missing_rate_pairs = []

        converted = entries_scope.to_a.filter_map do |e|
          custom_rate = e.entryable.exchange_rate if e.entryable.respond_to?(:exchange_rate)

          # Use Money#exchange_to with custom rate if available, standard lookup otherwise.
          # Mutate the entry in place rather than dup'ing — these instances are scoped to
          # this sync-cache only and never persisted, so avoiding the dup eliminates a
          # large amount of ActiveModel::Attribute allocations during sync.
          # to_a materializes independent instances; no AR identity map is active during sync,
          # so callers holding a reference to the same association will never see these mutations.
          begin
            # A trade that moved no cash is worth none at any rate. It stays
            # even with no rate to look up: the holdings value what it moved.
            new_amount = e.trade? && e.amount.zero? ? 0 : e.amount_money.exchange_to(
              account.currency,
              date: e.date,
              custom_rate: custom_rate
            ).amount
          rescue Money::ConversionError => error
            # Drop the entry instead of converting it at a made-up rate. A 1:1 fallback here
            # would silently misstate the balance by the size of the FX gap (see #1143), and
            # raising would abandon the whole account's balances over a single entry.
            @unconvertible_entry_count += 1
            missing_rate_pairs |= [ [ error.from_currency, error.to_currency ] ]
            next
          end

          e.amount = new_amount
          e.currency = account.currency
          e
        end

        if @unconvertible_entry_count.positive?
          report_missing_rates(
            message: "Excluded #{@unconvertible_entry_count} #{"entry".pluralize(@unconvertible_entry_count)} from balance calculation: no exchange rate available",
            counts: { unconvertible_entry_count: @unconvertible_entry_count },
            missing_rate_pairs: missing_rate_pairs
          )
        end

        converted
      end
    end

    def entries_scope
      scope = account.entries.excluding_pending.excluding_split_parents.where(date: ..Date.current).includes(:entryable).order(:date)
      @start_date ? scope.where(date: @start_date..) : scope
    end

    def report_missing_rates(message:, counts:, missing_rate_pairs:)
      return unless @report_missing_rates

      DebugLogEntry.capture(
        category: "sync",
        level: "warn",
        source: "Balance::SyncCache",
        message: message,
        account: account,
        family: account.family,
        provider_key: exchange_rate_provider_key,
        metadata: {
          account_currency: account.currency,
          missing_rate_pairs: missing_rate_pairs.map { |from, to| "#{from}->#{to}" }
        }.merge(counts)
      )
    end

    # Which FX backend was in use when the rate came up missing, so support can filter
    # these entries by provider. `ExchangeRate.provider_name` raises on an unrecognized
    # configuration — diagnostics must never fail the sync.
    def exchange_rate_provider_key
      ExchangeRate.provider_name
    rescue StandardError
      nil
    end
end
