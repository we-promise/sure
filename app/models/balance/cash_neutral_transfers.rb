# Values trades that moved units without moving cash, such as coins arriving
# at or leaving a self-custody wallet, or a crypto deposit on an exchange.
# Their entry amount is 0, so without this their value would only ever show
# up as that day's market change.
#
# Valued by Trade#units_value_money, which converts with the same stored rate
# Balance::SyncCache uses, so the breakdown, the activity row and the
# calculation agree. A transfer with no rate is left out rather than counted
# at a made-up one.
class Balance::CashNeutralTransfers
  def initialize(account)
    @account = account
  end

  # @param entries [Enumerable<Entry>] trade entries
  # @return [Array(BigDecimal, BigDecimal)] value received and value sent, in
  #   the account's currency
  def values(entries)
    values = entries.select { |entry| cash_neutral?(entry) }.filter_map { |entry| value_of(entry) }

    [ values.select(&:positive?).sum, values.select(&:negative?).sum.abs ]
  end

  # The same values for one day, read from the database. Keeps only the
  # entries Balance::SyncCache keeps, so this matches what the calculator
  # counted: an entry in another currency with no rate to the account's is
  # dropped there, and must not be counted here either.
  # @return [Money] value received minus value sent
  def net_on(date)
    entries = account.entries.excluding_pending.excluding_split_parents
                     .where(date: date, entryable_type: "Trade", amount: 0)
                     .includes(:entryable)
                     .select { |entry| kept_by_sync_cache?(entry) }
    received, sent = values(entries)

    Money.new(received - sent, account.currency)
  end

  private
    attr_reader :account

    def cash_neutral?(entry)
      entry.trade? && entry.amount.zero? && entry.entryable.qty.to_d.nonzero?
    end

    def kept_by_sync_cache?(entry)
      entry.amount_money.exchange_to(account.currency, date: entry.date, custom_rate: entry.entryable.exchange_rate)
      true
    rescue Money::ConversionError
      false
    end

    def value_of(entry)
      trade = entry.entryable
      value = trade.units_value_money(account.currency)&.amount
      return unless value

      trade.qty.negative? ? -value : value
    end
end
