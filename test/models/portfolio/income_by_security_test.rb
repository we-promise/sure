require "test_helper"

# Income attributed to a security, and the bucket for the income that cannot be.
#
# The daily rows are scope-wide, so attribution needs its own read of the
# entries. What these tests hold it to is the property that makes the table
# honest: whatever is attributed plus whatever is not is the total the daily
# rows (and so the bars above the table, and the drivers table) report -- for
# every shape a dividend can be stored in.
class Portfolio::IncomeBySecurityTest < ActiveSupport::TestCase
  include PortfolioReturnsTestHelper

  setup do
    @family = families(:empty) # USD
    @account = create_portfolio_account(family: @family)
    @aapl = securities(:aapl)
    @msft = securities(:msft)
    @mar = Date.new(2026, 3, 2)
    @last_day = Date.new(2026, 4, 2)
  end

  # The three places a security can be recorded, and the one where it cannot.
  # A Trade carries it as a column; a Transaction only when the provider put it
  # in `extra`, flat (Trading212) or nested (SimpleFIN).
  test "every shape that records a security is attributed to it" do
    income_trade account: @account, date: @mar, amount: 30, security: @aapl
    income_transaction account: @account, date: @mar + 1, amount: 12.5, extra: { "security_id" => @aapl.id }
    income_transaction account: @account, date: @mar + 2, amount: 7, extra: { "security" => { "id" => @msft.id } }
    lay_flat_balances cash_by_date: { @mar => 30, @mar + 1 => 12.5, @mar + 2 => 7 }

    by_security = income_by_security

    assert_equal BigDecimal("42.5"), by_security.amount_for(@aapl.id), "the Trade and the flat Transaction both belong to AAPL"
    assert_equal BigDecimal(7), by_security.amount_for(@msft.id), "the nested payload is read too"
    assert_equal BigDecimal(0), by_security.unattributed
  end

  # amount_for is documented to take a Security or its id. A Security's to_s
  # is not its id, so looked up as given it found nothing and read zero.
  test "amount_for takes a Security as readily as its id" do
    income_trade account: @account, date: @mar, amount: 30, security: @aapl
    lay_flat_balances cash_by_date: { @mar => 30 }

    by_security = income_by_security

    assert_equal BigDecimal(30), by_security.amount_for(@aapl.id)
    assert_equal BigDecimal(30), by_security.amount_for(@aapl), "a Security is looked up by its id"
    assert_equal BigDecimal(0), by_security.amount_for(@msft), "a security that paid nothing reads zero"
  end

  # The case the section's whole design exists for. A Transaction-shaped
  # dividend with no security counts toward the period's income, so a table that
  # left it out would sum to less than the chart above it.
  test "a dividend that records no security is unattributed, not dropped" do
    income_trade account: @account, date: @mar, amount: 30, security: @aapl
    income_transaction account: @account, date: @mar + 1, amount: 12.5
    lay_flat_balances cash_by_date: { @mar => 30, @mar + 1 => 12.5 }

    by_security = income_by_security

    assert_equal BigDecimal(30), by_security.amount_for(@aapl.id)
    assert_equal BigDecimal("12.5"), by_security.unattributed
    assert_equal by_security.total, by_security.rows.sum(BigDecimal(0), &:amount) + by_security.unattributed,
                 "attributed plus unattributed is the total, by construction"
  end

  # Entry#split! copies neither the activity label nor `extra` to the parts;
  # the classifier already reads the parent's label, so the parts count as
  # income. The security is on the parent too, so the parts belong to it,
  # not to the unattributed remainder.
  test "a split dividend is attributed to the security its parent names" do
    flat = income_transaction account: @account, date: @mar, amount: 20, extra: { "security_id" => @aapl.id }
    flat.split!([ { name: "Dividend part one", amount: -15 }, { name: "Dividend part two", amount: -5 } ])
    nested = income_transaction account: @account, date: @mar + 1, amount: 8, extra: { "security" => { "id" => @msft.id } }
    nested.split!([ { name: "Dividend part one", amount: -6 }, { name: "Dividend part two", amount: -2 } ])
    lay_flat_balances cash_by_date: { @mar => 20, @mar + 1 => 8 }

    by_security = income_by_security

    assert_equal BigDecimal(28), by_security.total, "precondition: the parts count as income"
    assert_equal BigDecimal(20), by_security.amount_for(@aapl.id), "a flat id on the parent"
    assert_equal BigDecimal(8), by_security.amount_for(@msft.id), "a nested id on the parent"
    assert_equal BigDecimal(0), by_security.unattributed
  end

  # UUIDs compare as text here, and a provider is free to send them upper-case.
  # Two spellings of one id must be one security, not a row and a remainder.
  test "an upper-case id is the same security" do
    income_trade account: @account, date: @mar, amount: 30, security: @aapl
    income_transaction account: @account, date: @mar + 1, amount: 5, extra: { "security_id" => @aapl.id.upcase }
    lay_flat_balances cash_by_date: { @mar => 30, @mar + 1 => 5 }

    by_security = income_by_security

    assert_equal BigDecimal(35), by_security.amount_for(@aapl.id)
    assert_equal BigDecimal(0), by_security.unattributed
  end

  # The uuid type reads a hyphen-less spelling as the same id, so the lookup
  # finds the security under its canonical spelling. The amounts have to be
  # keyed the same way, or the row raised KeyError, and beside a canonical
  # spelling the compact one fell into the remainder.
  test "a hyphen-less id is the same security" do
    income_trade account: @account, date: @mar, amount: 30, security: @aapl
    income_transaction account: @account, date: @mar + 1, amount: 5, extra: { "security_id" => @aapl.id.delete("-") }
    lay_flat_balances cash_by_date: { @mar => 30, @mar + 1 => 5 }

    by_security = income_by_security

    assert_equal [ @aapl ], by_security.rows.map(&:security)
    assert_equal BigDecimal(35), by_security.amount_for(@aapl.id)
    assert_equal BigDecimal(35), by_security.amount_for(@aapl.id.delete("-"))
    assert_equal BigDecimal(0), by_security.unattributed
  end

  # A provider can record an id this install has no Security for. It cannot be
  # named, so it is unattributed -- not a row with a missing security.
  test "an id that matches no security is unattributed" do
    income_transaction account: @account, date: @mar, amount: 9, extra: { "security_id" => SecureRandom.uuid }
    income_transaction account: @account, date: @mar + 1, amount: 4, extra: { "security_id" => "not-a-uuid" }
    lay_flat_balances cash_by_date: { @mar => 9, @mar + 1 => 4 }

    by_security = income_by_security

    assert_empty by_security.rows
    assert_equal BigDecimal(13), by_security.unattributed
    assert_equal BigDecimal(13), by_security.total
  end

  # Fees and contributions share the entries table with income. Only rows the
  # classifier calls income may be attributed, or a fee on AAPL would read as AAPL income.
  test "a fee on a security is not income from it" do
    income_trade account: @account, date: @mar, amount: 30, security: @aapl
    # Both shapes of a fee that NAMES the security, since a fee with none is
    # never attributed and would pass whether or not fees were filtered out.
    @account.entries.create!(
      name: "Fee", date: @mar, amount: 4, currency: "USD",
      entryable: Trade.new(security: @aapl, qty: 0, price: 0, currency: "USD", investment_activity_label: "Fee")
    )
    @account.entries.create!(
      name: "Fee", date: @mar + 1, amount: 2, currency: "USD",
      entryable: Transaction.new(kind: "standard", investment_activity_label: "Fee", extra: { "security_id" => @aapl.id })
    )
    deposit account: @account, date: @mar + 2, amount: 100
    lay_flat_balances cash_by_date: { @mar => 26, @mar + 1 => -2, @mar + 2 => 100 }

    by_security = income_by_security

    assert_equal BigDecimal(30), by_security.amount_for(@aapl.id)
    assert_equal BigDecimal(30), by_security.total
    assert_equal BigDecimal(0), by_security.unattributed
  end

  # A reversal with no security recorded makes the unattributed remainder
  # NEGATIVE. That is arithmetically what happened -- income was clawed back and
  # nothing says from which security -- and it keeps the table adding up to the
  # total, so it is shown as it is rather than clamped to zero or hidden. Pinned
  # so that it stays a decision and does not become an accident of subtraction.
  test "a reversal with no security makes the unattributed remainder negative, and the table still adds up" do
    income_trade account: @account, date: @mar, amount: 30, security: @aapl
    income_transaction account: @account, date: @mar + 1, amount: -8
    lay_flat_balances cash_by_date: { @mar => 30, @mar + 1 => -8 }

    by_security = income_by_security

    assert_equal BigDecimal(30), by_security.amount_for(@aapl.id)
    assert_equal BigDecimal(-8), by_security.unattributed
    assert_equal BigDecimal(22), by_security.total
    assert_equal by_security.total, by_security.rows.sum(BigDecimal(0), &:amount) + by_security.unattributed
    assert by_security.any?
  end

  test "rows are largest first, and ties are broken by ticker" do
    income_trade account: @account, date: @mar, amount: 5, security: @msft
    income_trade account: @account, date: @mar + 1, amount: 5, security: @aapl
    income_trade account: @account, date: @mar + 2, amount: 20, security: security_under_test
    lay_flat_balances cash_by_date: { @mar => 5, @mar + 1 => 5, @mar + 2 => 20 }

    assert_equal [ security_under_test.ticker, "AAPL", "MSFT" ], income_by_security.rows.map { |row| row.security.ticker }
  end

  # Dates are inclusive on both ends, like every other window in the daily rows.
  test "income outside the period is not attributed" do
    income_trade account: @account, date: @mar - 40, amount: 99, security: @aapl
    income_trade account: @account, date: @mar, amount: 30, security: @aapl
    lay_flat_balances cash_by_date: { @mar => 30 }

    assert_equal BigDecimal(30), income_by_security.amount_for(@aapl.id)
  end

  # A dividend scheduled after today has not reached the balance, so it is in
  # neither the total nor the table, the same window the daily rows read.
  test "income scheduled after today is not attributed" do
    travel_to @mar do
      income_trade account: @account, date: @mar, amount: 30, security: @aapl
      income_trade account: @account, date: @mar + 1, amount: 99, security: @aapl
      lay_flat_balances cash_by_date: { @mar => 30 }

      by_security = income_by_security

      assert_equal BigDecimal(30), by_security.total, "precondition: the daily rows leave the scheduled dividend out"
      assert_equal BigDecimal(30), by_security.amount_for(@aapl.id)
      assert_equal BigDecimal(0), by_security.unattributed
    end
  end

  # A disabled account stops contributing on its cut-off date, so a dividend
  # paid after it is in neither the total nor the table.
  test "income after an account's cut off date is not attributed" do
    income_trade account: @account, date: @mar, amount: 30, security: @aapl
    income_trade account: @account, date: @mar + 5, amount: 99, security: @aapl
    lay_flat_balances cash_by_date: { @mar => 30, @mar + 5 => 99 }

    returns = Portfolio::DailyReturns.new(
      account_ids: [ @account.id ], currency: @family.currency, period: period,
      active_until_dates: { @account.id => @mar + 1 }
    )

    assert_equal({ @aapl.id.to_s => BigDecimal(30) }, returns.income_by_security)
    assert_equal BigDecimal(30), Portfolio::Income.new(returns).total
  end

  # The attribution query embeds the classifier's CASE, already sanitized and
  # full of quoted labels. Passed back through sanitize_sql_array with the rest
  # of the query, a `:word` inside one of those literals is read as a bind
  # variable and the query raises. No label contains one today; this makes one
  # that does, and the attribution must come back unchanged.
  test "a colon word inside the classifier's sql is not read as a bind" do
    income_trade account: @account, date: @mar, amount: 30, security: @aapl
    lay_flat_balances cash_by_date: { @mar => 30 }

    expected = daily_returns_over_period.income_by_security
    original = daily_returns_over_period.send(:flow_classifier).sql_case
    Portfolio::FlowClassifier.any_instance.stubs(:sql_case)
      .returns("CASE WHEN false THEN ':probe' ELSE (#{original}) END")

    probed = daily_returns_over_period.income_by_security

    assert_equal({ @aapl.id.to_s => BigDecimal(30) }, probed, "the classifier still picks out the dividend")
    assert_equal expected, probed
  end

  # Income that names no security still has to be shown: a table that only
  # appeared when something was attributed would hide the period's income.
  test "a period whose income is all unattributed still has something to show" do
    income_transaction account: @account, date: @mar, amount: 12.5
    lay_flat_balances cash_by_date: { @mar => 12.5 }

    by_security = income_by_security

    assert_empty by_security.rows
    assert by_security.any?
  end

  # The same conversion the bars use: the previous day's rate. The rate on
  # the payment day and every later day is different, so converting at either
  # reads 20 rather than 15.
  test "a foreign currency dividend is converted exactly as the daily rows convert it" do
    eur = create_portfolio_account(family: @family, currency: "EUR")
    income_trade account: eur, date: @mar, amount: 10, security: @aapl
    (@mar - 1..@last_day).each do |date|
      lay_balance account: eur, date: date, opening: 1_000 + (date > @mar ? 10 : 0),
                  closing: 1_000 + (date >= @mar ? 10 : 0), cash_flow: date == @mar ? 10 : 0
      set_rate from: "EUR", to: "USD", date: date, rate: date == @mar - 1 ? 1.5 : 2.0
    end

    returns = Portfolio::DailyReturns.new(account_ids: [ eur.id ], currency: "USD", period: period)
    by_security = Portfolio::IncomeBySecurity.new(amounts: returns.income_by_security, total: Portfolio::Income.new(returns).total, events: [], reinvested: {})

    assert_equal BigDecimal(15), by_security.amount_for(@aapl.id)
    assert_equal BigDecimal(15), by_security.total
  end

  # A money amount in a currency with no rate cannot be converted and is
  # dropped by the daily rows (rate_missing? reports it). Attribution must drop
  # it the same way, or the table would hold a row the total does not.
  test "a dividend that cannot be converted is left out of both the total and the table" do
    eur = create_portfolio_account(family: @family, currency: "EUR")
    income_trade account: eur, date: @mar, amount: 10, security: @aapl
    lay_balance account: eur, date: @mar - 1, opening: 1_000, closing: 1_000
    lay_balance account: eur, date: @mar, opening: 1_000, closing: 1_010, cash_flow: 10

    returns = Portfolio::DailyReturns.new(account_ids: [ eur.id ], currency: "USD", period: period)

    assert_equal BigDecimal(0), Portfolio::Income.new(returns).total
    assert_empty returns.income_by_security
  end

  # Transfer validates each leg as unique, but only the pair is a unique index,
  # so insert_all or two racing matchers can make one transaction a leg of two
  # transfers. Attribution sums over the classifier's joins as the daily rows
  # do, so it must count the dividend once too.
  test "income attributed to a security counts once when its transaction is a leg of two transfers" do
    dividend = income_transaction(account: @account, date: @mar, amount: 30, extra: { "security_id" => @aapl.id })
    lay_flat_balances cash_by_date: { @mar => 30 }
    2.times do |i|
      source = create_portfolio_account(family: @family)
      outflow = source.entries.create!(name: "Out", date: @mar, amount: 30, currency: "USD",
                                       entryable: Transaction.new(kind: "standard"))
      Transfer.insert_all([ {
        inflow_transaction_id: dividend.entryable_id, outflow_transaction_id: outflow.entryable_id,
        amount: 30, status: "confirmed", created_at: Time.current + i.minutes, updated_at: Time.current + i.minutes
      } ])
    end

    assert_equal 2, Transfer.where(inflow_transaction_id: dividend.entryable_id).count
    assert_equal BigDecimal(30), income_by_security.amount_for(@aapl.id), "one dividend, however many transfer rows"
    assert_equal BigDecimal(30), income_by_security.total
  end

  # Attribution reads the entries the daily rows read, converted the way they
  # convert them. The rows now take an excluded entry (the balance still
  # applied it) and convert a foreign entry into the account's currency on its
  # own date at its own rate first, so attribution must too, or the table
  # stops adding up to the total above it.
  test "an excluded dividend and one carrying its own rate partition the daily rows' total" do
    excluded = income_trade(account: @account, date: @mar, amount: 30, security: @aapl)
    excluded.update!(excluded: true)
    foreign = income_trade(account: @account, date: @mar + 1, amount: 10, security: @msft, currency: "EUR")
    foreign.entryable.update!(exchange_rate: 1.25)
    lay_flat_balances cash_by_date: { @mar => 30, @mar + 1 => 12.5 }

    returns = daily_returns_over_period
    rows_total = returns.rows.sum(BigDecimal(0), &:income)

    assert_equal BigDecimal("42.5"), rows_total, "the fixture's own arithmetic"
    assert_equal({ @aapl.id.to_s => BigDecimal(30), @msft.id.to_s => BigDecimal("12.5") }, returns.income_by_security)
  end

  # Adding `by_security` changed the shape of the cached income hash. An entry
  # written under the version before it has no `by_security` key, and served
  # under the same key it would read as a period with nothing attributed. The
  # version moves so those entries are never read; the stale entry here sits
  # under the previous version's key, as a warm cache from before would.
  test "an income entry cached before by_security existed is not served" do
    income_trade account: @account, date: @mar, amount: 30, security: @aapl
    lay_flat_balances cash_by_date: { @mar => 30 }
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)

    performance = Portfolio::Performance.new(family: @family, account_ids: [ @account.id ], period: period)
    previous_key = performance.cache_key.sub("_#{Portfolio::Performance::CACHE_VERSION}_", "_v10_")
    Rails.cache.write("#{previous_key}_income", { buckets: [], total: BigDecimal(30), fees: 0, average_value: 0, fee_ratio: nil })

    assert_equal({ @aapl.id.to_s => BigDecimal(30) }, performance.income[:by_security],
                 "a v10 entry, written without by_security, must not be read")
  end

  test "the amounts a Hash carries survive the cache round trip" do
    income_trade account: @account, date: @mar, amount: 30, security: @aapl
    lay_flat_balances cash_by_date: { @mar => 30 }

    amounts = Marshal.load(Marshal.dump(Portfolio::Performance.new(
      family: @family, account_ids: [ @account.id ], period: period
    ).income[:by_security]))

    assert_equal({ @aapl.id.to_s => BigDecimal(30) }, amounts)
  end

  # The lock on the "adds up by construction" claim. `unattributed` is defined
  # as total minus attributed, so a test reading it back proves nothing about
  # the two queries agreeing. This one derives each side on its own: the total
  # from the daily rows' income, the attributed part from income_by_security,
  # and the unattributed part from the fixture -- the one dividend that names
  # no security. Change the income expression, its rate or its windowing in
  # one query and not the other, and the partition stops adding up.
  #
  # Every shape at once, in two currencies: 30 + 12.5 + 7 attributed in USD,
  # 10 EUR attributed at the previous day's 1.5 (15), 5 unattributed, and a fee
  # on a security that is neither.
  test "attributed and unattributed income partition the daily rows' total" do
    income_trade account: @account, date: @mar, amount: 30, security: @aapl
    income_transaction account: @account, date: @mar + 1, amount: 12.5, extra: { "security_id" => @aapl.id }
    income_transaction account: @account, date: @mar + 2, amount: 7, extra: { "security" => { "id" => @msft.id } }
    income_transaction account: @account, date: @mar + 3, amount: 5
    fee_entry account: @account, date: @mar + 4, amount: 4
    lay_flat_balances cash_by_date: { @mar => 30, @mar + 1 => 12.5, @mar + 2 => 7, @mar + 3 => 5, @mar + 4 => -4 }

    eur = create_portfolio_account(family: @family, currency: "EUR")
    income_trade account: eur, date: @mar, amount: 10, security: @msft
    (@mar - 1..@last_day).each do |date|
      lay_balance account: eur, date: date, opening: 1_000 + (date > @mar ? 10 : 0),
                  closing: 1_000 + (date >= @mar ? 10 : 0), cash_flow: date == @mar ? 10 : 0
      set_rate from: "EUR", to: "USD", date: date, rate: date == @mar - 1 ? 1.5 : 2.0
    end

    returns = Portfolio::DailyReturns.new(account_ids: [ @account.id, eur.id ], currency: "USD", period: period)
    rows_total = returns.rows.sum(BigDecimal(0), &:income)
    attributed = returns.income_by_security.values.sum(BigDecimal(0))
    unattributed = BigDecimal(5)

    assert_equal BigDecimal("69.5"), rows_total, "the fixture's own arithmetic"
    assert_equal rows_total, attributed + unattributed,
                 "the two reads of the same entries must partition the same total"

    by_security = Portfolio::IncomeBySecurity.new(amounts: returns.income_by_security, total: Portfolio::Income.new(returns).total, events: [], reinvested: {})
    assert_equal unattributed, by_security.unattributed
    assert_equal attributed, by_security.attributed
  end

  private
    def period
      Period.custom(start_date: @mar - 1, end_date: @last_day)
    end

    def daily_returns_over_period
      Portfolio::DailyReturns.new(account_ids: [ @account.id ], currency: @family.currency, period: period)
    end

    def income_by_security
      returns = Portfolio::DailyReturns.new(account_ids: [ @account.id ], currency: @family.currency, period: period)

      Portfolio::IncomeBySecurity.new(amounts: returns.income_by_security, total: Portfolio::Income.new(returns).total, events: [], reinvested: {})
    end

    def lay_flat_balances(cash_by_date:, balance: 1_000)
      running = BigDecimal(balance)

      (@mar - 1..@last_day).each do |date|
        flow = BigDecimal(cash_by_date.fetch(date, 0).to_s)
        lay_balance account: @account, date: date, opening: running, closing: running + flow, cash_flow: flow
        running += flow
      end
    end
end
