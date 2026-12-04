# The balance rows, holdings, stored rates and unconverted records a walk
# reads, each kind loaded in bulk.
class Zakah::NetWealth::History
  Row = Data.define(:date, :total, :cash)
  FirstRow = Data.define(:date, :start_total)

  # A holding on a row's date, its currency normalised (nil when unknown);
  # cash: it is of a cash security (Security.cash_for).
  Position = Data.define(:currency, :amount, :cash)

  attr_reader :rate_windows

  def initialize(accounts, from:, to:, currency:, cash_only_ids:)
    @accounts = accounts
    @through = [ to, Date.current ].min
    ids = accounts.map(&:id)
    @rows = load_rows(ids, from, to)
    @first_rows = load_first_rows(ids)
    @positions = load_positions(accounts.select { |account| account.balance_type == :investment }.map(&:id))
    @rate_windows = build_rate_windows(accounts, from, to, currency, cash_only_ids)
  end

  # The import check can use the windows before valuation reads stored rates.
  def rates = @rates ||= load_rates

  # The latest row on or before the date: a balance holds until the next row.
  def row_on(account, date)
    rows = @rows.fetch(account.id, [])
    index = rows.bsearch_index { |row| row.date > date } || rows.size
    rows[index - 1] if index.positive?
  end

  def first_row(account) = @first_rows[account.id]

  # The date of the earliest record sync couldn't convert into the account's
  # currency, or nil.
  def unconverted_since(account)
    @unconverted_since ||= Zakah::NetWealth::MissingRates.since(@accounts, through: @through)
    @unconverted_since[account.id]
  end

  def positions_on(account, date) = @positions.fetch([ account.id, date ], [])

  private
    # Rows in the account's own currency, as Balance::ChartSeriesBuilder reads them.
    def balances(ids)
      Balance.joins(:account).where(account_id: ids).where("balances.currency = accounts.currency")
    end

    # Every row in the range, after the latest one before it, which still
    # holds on the range's first days.
    def load_rows(ids, from, to)
      carry_forward = Balance.where(date: ...from).order(date: :desc)
      rows = one_row_per_account(ids, carry_forward, :date, :end_balance, :end_cash_balance)
        .to_h { |account_id, *values| [ account_id, [ Row.new(*values) ] ] }
      balances(ids).where(date: from..to).order(:date)
        .pluck(:account_id, :date, :end_balance, :end_cash_balance)
        .each { |account_id, *values| (rows[account_id] ||= []) << Row.new(*values) }
      rows
    end

    def one_row_per_account(ids, scope, *columns)
      row = scope.where("balances.account_id = accounts.id AND balances.currency = accounts.currency")
                 .select(:account_id, *columns).limit(1)
      # Keep the balances alias so pluck uses Balance's date and amount types.
      Balance.from("accounts").where(accounts: { id: ids })
        .joins("JOIN LATERAL (#{row.to_sql}) balances ON TRUE")
        .pluck(:account_id, *columns)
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
      first = Balance.order(date: :asc)
      one_row_per_account(ids, first, :date, :start_balance).to_h do |account_id, date, start_balance|
        anchor = anchored_on[account_id]
        recorded = linked.include?(account_id) || (anchor.present? && anchor <= date)
        [ account_id, FirstRow.new(date, recorded ? start_balance : nil) ]
      end
    end

    # The holdings behind the rows that were read. Only investment-type
    # accounts build their balance rows from holdings.
    def load_positions(ids)
      dates = @rows.values.flatten.map(&:date).uniq
      return {} if ids.empty? || dates.empty?

      Holding.joins(:security).where(account_id: ids, date: dates)
        .pluck(:account_id, :date, :currency, :amount, "securities.kind")
        .group_by { |account_id, date, *| [ account_id, date ] }
        .transform_values do |list|
          list.map { |*, currency, amount, kind| Position.new(Family.normalize_currency_code(currency), amount, kind == "cash") }
        end
    end

    def build_rate_windows(accounts, from, to, currency, cash_only_ids)
      windows = Hash.new { |pairs, pair| pairs[pair] = [] }
      accounts.each do |account|
        rows = @rows[account.id]
        source = Family.normalize_currency_code(account.currency)
        next if rows.blank? || source.nil?

        windows[[ source, currency ]] << ([ from, rows.first.date ].max..to) if source != currency
        cash_only = cash_only_ids.include?(account.id)
        rows.each_with_index do |row, index|
          positions = positions_on(account, row.date)
          next if positions.empty?

          # The check uses the row's date, but cash is valued on every day
          # the row is carried forward.
          first_day = [ from, row.date ].max
          next_row = rows[index + 1]
          last_day = next_row ? next_row.date - 1 : to
          next if first_day > last_day

          positions.each do |position|
            code = position.currency
            next if code.nil?

            windows[[ code, source ]] << (row.date..row.date) if code != source
            windows[[ code, currency ]] << (first_day..last_day) if cash_only && position.cash && code != currency
          end
        end
      end
      windows
    end

    def load_rates = Zakah::Rates.load(rate_windows)
end
