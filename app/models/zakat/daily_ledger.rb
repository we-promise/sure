# Every account's balance for every day in a range, from the materialized
# `balances` table, carried forward over days with no row and converted to the
# family currency. History comes only from here, so a back-dated edit shows up
# as soon as Sure re-materializes balances after the sync.
class Zakat::DailyLedger
  Value = Data.define(:total, :cash)

  attr_reader :warnings, :first_dates

  def initialize(accounts, start_date:, end_date:, currency:, fx: nil)
    @accounts = accounts
    @start_date = start_date
    @end_date = end_date
    @currency = currency
    @fx = fx || Zakat::FxTable.new(accounts.map(&:currency), to: currency, start_date: start_date, end_date: end_date)
    @warnings = []
    @first_dates = {}
  end

  def dates
    (@start_date..@end_date).to_a
  end

  # { account_id => { date => Value } } with values in the family currency.
  def values
    @values ||= build
  end

  private
    def build
      raw = load_rows
      result = {}

      @accounts.each do |account|
        rows = raw[account.id] || {}
        @first_dates[account.id] = rows.keys.min
        last = nil
        result[account.id] = dates.to_h do |date|
          last = rows[date] if rows.key?(date)
          [ date, convert(account, last, date) ]
        end
      end

      @warnings << :approx_fx if @fx.approximate?
      @warnings << :missing_fx if @fx.missing.any?
      earliest = @first_dates.values.compact.min
      @warnings << :missing_history if earliest && earliest > @start_date
      @warnings.uniq!
      result
    end

    def convert(account, row, date)
      return Value.new(total: BigDecimal("0"), cash: BigDecimal("0")) if row.nil?

      total = @fx.convert(row[0], account.currency, date) || BigDecimal("0")
      cash = @fx.convert(row[1], account.currency, date) || BigDecimal("0")
      Value.new(total: total, cash: cash)
    end

    # { account_id => { date => [end_balance, end_cash_balance] } }, including the
    # last row before the range so carrying forward starts from a real value.
    def load_rows
      ids = @accounts.map(&:id)
      rows = Hash.new { |h, k| h[k] = {} }

      scope = Balance.joins(:account).where(account_id: ids).where("balances.currency = accounts.currency")

      scope.where(date: ...@start_date)
           .select("DISTINCT ON (balances.account_id) balances.account_id, balances.date, balances.end_balance, balances.end_cash_balance")
           .order("balances.account_id, balances.date DESC")
           .each { |b| rows[b.account_id][@start_date] = [ b.end_balance, b.end_cash_balance ] }

      scope.where(date: @start_date..@end_date)
           .pluck("balances.account_id", "balances.date", "balances.end_balance", "balances.end_cash_balance")
           .each { |account_id, date, total, cash| rows[account_id][date] = [ total, cash ] }

      rows
    end
end
