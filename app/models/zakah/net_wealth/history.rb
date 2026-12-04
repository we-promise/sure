# The balance rows, stored rates and unconverted records a walk over from..to
# reads, each kind loaded in one query.
class Zakah::NetWealth::History
  # In the account currency: the day's end balance, its cash part, and the
  # balance the day started from (nil on a first row whose start the
  # calculator assumed).
  Row = Data.define(:date, :total, :cash, :start_total)

  attr_reader :rates

  def initialize(accounts, from:, to:, currency:)
    ids = accounts.map(&:id)
    @rows = load_rows(ids, from, to)
    @first_rows = load_first_rows(ids)
    @unconverted_since = Zakah::NetWealth::MissingRates.since(accounts, through: [ to, Date.current ].min)
    @rates = load_rates(accounts, from, to, currency)
  end

  # The latest row on or before the date: a balance holds until the next row.
  def row_on(account, date)
    rows = @rows.fetch(account.id, [])
    index = rows.bsearch_index { |row| row.date > date } || rows.size
    rows[index - 1] if index.positive?
  end

  def first_row(account) = @first_rows[account.id]

  # The date of the earliest record sync couldn't convert into the account's
  # currency, or nil.
  def unconverted_since(account) = @unconverted_since[account.id]

  private
    # Rows in the account's own currency, as Balance::ChartSeriesBuilder reads them.
    def balances(ids)
      Balance.joins(:account).where(account_id: ids).where("balances.currency = accounts.currency")
    end

    # Every row in the range, after the latest one before it, which still
    # holds on the range's first days.
    def load_rows(ids, from, to)
      rows = one_row_per_account(balances(ids).where(date: ...from), :desc).transform_values { |row| [ row ] }
      balances(ids).where(date: from..to).order(:date)
        .pluck(:account_id, :date, :end_balance, :end_cash_balance, :start_balance)
        .each { |account_id, *values| (rows[account_id] ||= []) << Row.new(*values) }
      rows
    end

    # One row per account, the first in the given date order.
    def one_row_per_account(scope, direction)
      scope.select("DISTINCT ON (balances.account_id) balances.*")
        .order("balances.account_id").order(date: direction)
        .to_a.to_h { |balance| [ balance.account_id, row_from(balance) ] }
    end

    def row_from(balance)
      Row.new(balance.date, balance.end_balance, balance.end_cash_balance, balance.start_balance)
    end

    # A first row's start is a balance the calculator was given only for a
    # linked account, whose history is worked back from the provider's
    # balance, or for a manual one whose opening anchor is on or before it.
    # Otherwise the forward calculator assumed a zero
    # (Balance::ForwardCalculator#opening_starting_balances): an entry was
    # backfilled before the anchor, or there is no anchor at all.
    def load_first_rows(ids)
      linked = Account.linked.where(id: ids).pluck(:id).to_set
      anchored_on = Valuation.opening_anchor.joins(:entry).where(entries: { account_id: ids })
                             .pluck("entries.account_id", "entries.date").to_h
      one_row_per_account(balances(ids), :asc).to_h do |account_id, row|
        anchor = anchored_on[account_id]
        recorded = linked.include?(account_id) || (anchor.present? && anchor <= row.date)
        [ account_id, recorded ? row : row.with(start_total: nil) ]
      end
    end

    def load_rates(accounts, from, to, currency)
      earliest = [ from, *@rows.values.flatten.map(&:date) ].min
      Zakah::Rates.load(from: accounts.map(&:currency), to: [ currency ], dates: earliest..to)
    end
end
