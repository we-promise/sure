# Per-account, per-day balances in the family's currency over a date range.
#
# Mirrors Balance::ChartSeriesBuilder's query (the latest balance on or before
# each day, and the latest exchange rate on or before it, else the earliest
# after it but never after the assessment date, so assessing a past date never
# uses a rate published later), but does not sum: zakat weighs every account differently, and a
# missing rate must surface as a warning on that account instead of silently
# dropping it from a total.
class Zakat::DailyBalances
  Row = Data.define(:date, :account_id, :currency, :end_balance, :cash_balance, :non_cash_balance, :rate, :has_balance) do
    def missing_rate? = rate.nil?
    def converted(amount) = rate ? amount * rate : nil
    def value = converted(end_balance)
    def cash_value = converted(cash_balance)
    def non_cash_value = converted(non_cash_balance)
  end

  attr_reader :account_ids, :currency, :start_date, :end_date

  def initialize(account_ids:, currency:, start_date:, end_date:)
    @account_ids = account_ids
    @currency = currency
    @start_date = start_date
    @end_date = end_date
  end

  # { account_id => { date => Row } }
  def by_account
    @by_account ||= rows.group_by(&:account_id).transform_values { |list| list.index_by(&:date) }
  end

  def dates
    (start_date..end_date).to_a
  end

  # The earliest balance date across the accounts, so callers know how much
  # history exists before trusting a detected hawl start.
  def earliest_balance_date
    return nil if account_ids.empty?

    Balance.where(account_id: account_ids).minimum(:date)
  end

  def rows
    return [] if account_ids.empty? || start_date > end_date

    @rows ||= ActiveRecord::Base.connection.select_all(
      ActiveRecord::Base.sanitize_sql_array([ query, {
        account_ids: account_ids,
        target_currency: currency,
        start_date: start_date,
        end_date: end_date
      } ])
    ).map do |r|
      has_balance = !r["end_balance"].nil?
      account_currency = r["currency"]
      rate = if account_currency == currency
        BigDecimal("1")
      elsif r["rate"]
        BigDecimal(r["rate"].to_s)
      end

      Row.new(
        date: r["date"].to_date,
        account_id: r["account_id"],
        currency: account_currency,
        end_balance: BigDecimal((r["end_balance"] || 0).to_s),
        cash_balance: BigDecimal((r["end_cash_balance"] || 0).to_s),
        non_cash_balance: BigDecimal((r["end_non_cash_balance"] || 0).to_s),
        rate: rate,
        has_balance: has_balance
      )
    end
  end

  private
    def query
      <<~SQL
        WITH dates AS (
          SELECT generate_series(DATE :start_date, DATE :end_date, interval '1 day')::date AS date
        ),
        selected_accounts AS (
          SELECT accounts.id, accounts.currency
          FROM accounts
          WHERE accounts.id = ANY(array[:account_ids]::uuid[])
        )
        SELECT
          d.date,
          a.id AS account_id,
          a.currency,
          last_bal.end_balance,
          last_bal.end_cash_balance,
          last_bal.end_non_cash_balance,
          er.rate
        FROM dates d
        CROSS JOIN selected_accounts a
        LEFT JOIN LATERAL (
          SELECT b.end_balance, b.end_cash_balance, b.end_non_cash_balance
          FROM balances b
          WHERE b.account_id = a.id
            AND b.currency = a.currency
            AND b.date <= d.date
          ORDER BY b.date DESC
          LIMIT 1
        ) last_bal ON TRUE
        LEFT JOIN LATERAL (
          SELECT COALESCE(
            (SELECT er.rate FROM exchange_rates er
             WHERE er.from_currency = a.currency AND er.to_currency = :target_currency
               AND er.date <= d.date AND er.rate > 0
             ORDER BY er.date DESC LIMIT 1),
            (SELECT er.rate FROM exchange_rates er
             WHERE er.from_currency = a.currency AND er.to_currency = :target_currency
               AND er.date > d.date AND er.date <= :end_date AND er.rate > 0
             ORDER BY er.date ASC LIMIT 1)
          ) AS rate
        ) er ON a.currency <> :target_currency
        ORDER BY d.date, a.id
      SQL
    end
end
