# Finds the days a provider's price feed stalled for a security: the provider
# reported one price for at least MIN_TRADING_DAYS trading days in a row while
# the security's stored market price, in the same currency, moved. Those days
# are valued at the stored market price; the provider's quantity stands.
#
# The latest provider snapshot is the current position and is never judged,
# whatever its date. A run the snapshot still reports at the same price is
# left as reported until the provider's price moves: until then nothing shows
# whether its totals are frozen too. A closed position (0 units) ends a run.
# A row Sure has already repriced keeps the provider's figures in
# provider_price and provider_amount, so each sync judges the feed as the
# provider reported it.
class Holding::StuckProviderPrices
  MIN_TRADING_DAYS = 3
  # On the last day before the run, the provider's price was still live, so a
  # quoted market price further from it than this is likely another listing
  # or security.
  MAX_START_GAP = BigDecimal("0.05")
  # A row repriced before provider_amount was kept has only provider_price.
  REPORTED_AMOUNT = Arel.sql("COALESCE(provider_amount, qty * provider_price, amount)")

  Row = Data.define(:id, :security_id, :currency, :date, :qty, :reported_price, :reported_amount, :provider_price, :account_provider_id)
  Run = Data.define(:rows, :market_prices)

  def initialize(account, security_ids: nil)
    @account = account
    @security_ids = security_ids
  end

  # Writes the market price onto each stuck row, and gives a row repriced on
  # an earlier sync back its provider price once it is no longer stuck.
  def apply!
    stuck = runs.flat_map { |run| run.rows.filter_map { |row| [ row, run.market_prices[row.date] ] if run.market_prices[row.date] } }
    stuck_ids = stuck.map { |row, _| row.id }.to_set

    stuck.each do |row, price|
      unchanged(row).update_all(price: price, amount: row.qty * price, provider_price: row.reported_price, provider_amount: row.reported_amount)
    end

    repriced_rows.each do |row|
      next if stuck_ids.include?(row.id)

      unchanged(row).update_all(price: row.provider_price, amount: row.reported_amount, provider_price: nil, provider_amount: nil)
    end

    # Logged when a run first shows up or grows, not on every sync after.
    runs.each { |run| capture(run) unless logged?(run) }
  end

  private
    attr_reader :account

    def runs
      @runs ||= provider_rows.group_by { |row| [ row.security_id, row.currency ] }.flat_map do |(security_id, currency), rows|
        chunks = rows.chunk_while { |a, b| a.qty.nonzero? && b.qty.nonzero? && a.reported_price == b.reported_price }.to_a
        chunks.each_cons(2).filter_map do |earlier_rows, run_rows|
          next if earlier_rows.last.qty.zero?
          next if run_rows.equal?(chunks.last) && still_reported?(run_rows.last)

          market = run_rows.filter_map { |row| (price = market_price(security_id, currency, row.date)) && [ row.date, price ] }.to_h
          quoted = run_rows.filter_map { |row| market[row.date] if quoted?(security_id, currency, row.date) }
          next if quoted.size < MIN_TRADING_DAYS || quoted.uniq.size < 2
          next unless close_to_live_price?(earlier_rows, security_id, currency)

          Run.new(rows: run_rows, market_prices: market)
        end
      end
    end

    # The last day of the earlier price with a quoted market price is where the
    # feed was last seen live. A run that starts a security's history has no
    # such day, so nothing shows the market price is this security's at all,
    # and it is left as reported. A live price of zero gives an infinite gap,
    # never a close one.
    def close_to_live_price?(earlier_rows, security_id, currency)
      live = earlier_rows.reverse_each.find { |row| quoted?(security_id, currency, row.date) }
      return false unless live

      ((market_price(security_id, currency, live.date) - live.reported_price).abs / live.reported_price) <= MAX_START_GAP
    end

    def provider_rows
      @provider_rows ||= begin
        scope = account.holdings.where.not(account_provider_id: nil)
        scope = scope.where(date: ...account.latest_provider_holdings_snapshot_date)
        scope = scope.where(security_id: @security_ids) if @security_ids
        scope.order(:date)
          .pluck(:id, :security_id, :currency, :date, :qty, Arel.sql("COALESCE(provider_price, price)"),
                 REPORTED_AMOUNT, :provider_price, :account_provider_id)
          .map { |values| Row.new(*values) }
      end
    end

    # The latest snapshot holds the position at the run's price.
    def still_reported?(row)
      @latest_reported ||= begin
        scope = account.holdings.where.not(account_provider_id: nil).where.not(qty: 0)
          .where(date: account.latest_provider_holdings_snapshot_date)
        scope = scope.where(security_id: @security_ids) if @security_ids
        scope.pluck(:security_id, :currency, Arel.sql("COALESCE(provider_price, price)")).to_set
      end
      @latest_reported.include?([ row.security_id, row.currency, row.reported_price ])
    end

    # Every row Sure repriced, the latest snapshot included: a repriced row
    # becomes it when the rows after it are deleted, and is no longer judged.
    def repriced_rows
      @repriced_rows ||= begin
        scope = account.holdings.where.not(account_provider_id: nil).where.not(provider_price: nil)
        scope = scope.where(security_id: @security_ids) if @security_ids
        scope.pluck(:id, :security_id, :currency, :date, :qty, :provider_price, REPORTED_AMOUNT, :provider_price, :account_provider_id)
          .map { |values| Row.new(*values) }
      end
    end

    # A provider write since the read changed the row; the next sync judges it.
    def unchanged(row)
      Holding.where(id: row.id, qty: row.qty, provider_price: row.provider_price)
        .where("COALESCE(provider_price, price) = ?", row.reported_price)
    end

    def market_price(security_id, currency, date)
      market_prices[[ security_id, currency, date ]]&.price
    end

    def quoted?(security_id, currency, date)
      market_prices[[ security_id, currency, date ]]&.carried_forward == false
    end

    def market_prices
      @market_prices ||= Security::Price
        .where(security_id: provider_rows.map(&:security_id).uniq, date: provider_rows.map(&:date).uniq)
        .index_by { |price| [ price.security_id, price.currency, price.date ] }
    end

    def logged?(run)
      DebugLogEntry.where(account: account, source: self.class.name)
        .where("metadata @> ?", run_key(run).to_json)
        .exists?
    end

    def capture(run)
      first = run.rows.find { |row| run.market_prices[row.date] }
      account_provider = AccountProvider.find_by(id: first.account_provider_id)
      DebugLogEntry.capture(
        category: "provider_sync",
        level: "warn",
        message: "Provider price unchanged for #{run.market_prices.size} days while the market price moved; valued at the market price",
        source: self.class.name,
        account: account,
        account_provider: account_provider,
        provider_key: account_provider&.provider_name,
        metadata: run_key(run).merge(
          provider_price: first.reported_price.to_s,
          market_price: run.market_prices[first.date].to_s
        )
      )
    end

    def run_key(run)
      first = run.rows.find { |row| run.market_prices[row.date] }
      {
        security_id: first.security_id,
        currency: first.currency,
        first_stuck_date: first.date.iso8601,
        last_stuck_date: run.rows.last.date.iso8601
      }
    end
end
