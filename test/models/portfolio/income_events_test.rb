require "test_helper"

# The per-event rows under each security in the income section, and the
# split of the period's income into what was reinvested and what was received
# as cash.
#
# The events are the entries the classifier counts as income, read with the
# same windows and conversion as the daily rows, so they have to partition the
# same total the bars and the drivers table report: each security's events
# sum to its amount, and attributed plus unattributed is the total.
class Portfolio::IncomeEventsTest < ActiveSupport::TestCase
  include PortfolioReturnsTestHelper

  setup do
    @family = families(:empty) # USD
    @account = create_portfolio_account(family: @family)
    @aapl = securities(:aapl)
    @msft = securities(:msft)
    @mar = Date.new(2026, 3, 2)
    @last_day = Date.new(2026, 4, 2)
  end

  test "each income entry is an event under the security it names, and the events sum to its amount" do
    # Recorded newest first, so the order below comes from the dates.
    second = income_transaction account: @account, date: @mar + 3, amount: 12.5, extra: { "security_id" => @aapl.id }
    first = income_trade account: @account, date: @mar, amount: 30, security: @aapl
    third = income_trade account: @account, date: @mar + 1, amount: 7, security: @msft
    lay_flat_balances cash_by_date: { @mar => 30, @mar + 1 => 7, @mar + 3 => 12.5 }

    by_security = income_by_security
    aapl = by_security.rows.find { |row| row.security == @aapl }
    msft = by_security.rows.find { |row| row.security == @msft }

    assert_equal [ first.id, second.id ], aapl.events.map(&:entry_id), "oldest first"
    assert_equal [ @mar, @mar + 3 ], aapl.events.map(&:date)
    assert_equal [ BigDecimal(30), BigDecimal("12.5") ], aapl.events.map(&:amount)
    assert_equal aapl.amount, aapl.events.sum(BigDecimal(0), &:amount)
    assert_equal [ third.id ], msft.events.map(&:entry_id)
    assert_empty by_security.unattributed_events
  end

  # A fee on a security, a plain purchase and a contribution share the
  # entries table with income; none of them is an event.
  test "only the entries the classifier counts as income are events" do
    dividend = income_trade account: @account, date: @mar, amount: 30, security: @aapl
    @account.entries.create!(
      name: "Fee", date: @mar, amount: 4, currency: "USD",
      entryable: Trade.new(security: @aapl, qty: 0, price: 0, currency: "USD", investment_activity_label: "Fee")
    )
    buy_trade account: @account, date: @mar + 1, qty: 1, price: 10
    deposit account: @account, date: @mar + 2, amount: 100
    lay_flat_balances cash_by_date: { @mar => 26, @mar + 2 => 100 }

    income = income_for

    assert_equal [ dividend.id ], income.to_h[:events].map { |event| event[:entry_id] }
    assert_equal "2026-03-02", income.to_h[:events].first[:date], "a string, as every cache store reads it back"
  end

  # Entry#split! leaves the parent in place, excluded, and the balance
  # applies only the parts. The parts are the rows, under the security the
  # parent names; the parent is not a row, or the security would read double.
  test "a split dividend's parts are the events and its parent is not" do
    parent = income_transaction account: @account, date: @mar, amount: 20, extra: { "security_id" => @aapl.id }
    parent.split!([ { name: "Dividend part one", amount: -15 }, { name: "Dividend part two", amount: -5 } ])
    lay_flat_balances cash_by_date: { @mar => 20 }

    by_security = income_by_security
    aapl = by_security.rows.sole
    part_ids = parent.reload.child_entries.pluck(:id)

    assert_equal part_ids.sort, aapl.events.map(&:entry_id).sort
    assert_not_includes aapl.events.map(&:entry_id), parent.id
    assert_equal [ BigDecimal(5), BigDecimal(15) ], aapl.events.map(&:amount).sort
    assert_equal by_security.total, aapl.events.sum(BigDecimal(0), &:amount)
  end

  # A dividend that names no security is listed in its own group; a reversal
  # is a negative row under the security it names. Neither makes a payer, and
  # the rows still add up to the total.
  test "an unattributed dividend and a reversal are listed, neither is a payer, and the rows add up" do
    income_trade account: @account, date: @mar, amount: 30, security: @aapl
    income_trade account: @account, date: @mar + 1, amount: 10, security: @msft
    reversal = income_trade account: @account, date: @mar + 2, amount: -10, security: @msft
    income_trade account: @account, date: @mar + 1, amount: 5
    income_trade account: @account, date: @mar + 2, amount: -7
    loose = income_transaction account: @account, date: @mar + 3, amount: 12.5
    lay_flat_balances cash_by_date: { @mar => 30, @mar + 1 => 15, @mar + 2 => -17, @mar + 3 => 12.5 }

    by_security = income_by_security
    msft = by_security.rows.find { |row| row.security == @msft }
    all_events = by_security.rows.flat_map(&:events) + by_security.unattributed_events

    assert_includes msft.events.map(&:entry_id), reversal.id
    assert_equal BigDecimal(-10), msft.events.find { |event| event.entry_id == reversal.id }.amount
    assert_equal BigDecimal(0), msft.amount, "precondition: the reversal nets MSFT to nothing"
    assert_equal [ loose.id ], by_security.unattributed_events.map(&:entry_id)
    assert_equal by_security.unattributed, by_security.unattributed_events.sum(BigDecimal(0), &:amount)
    assert_equal BigDecimal(-2), row_for(by_security, security_under_test).amount, "precondition: a net clawback"
    assert_equal 1, by_security.payers, "AAPL alone: MSFT nets to zero, the third security below it, and the unattributed group is not a payer"
    assert_equal by_security.total, all_events.sum(BigDecimal(0), &:amount)
  end

  test "an event naming a security this install does not have is unattributed, not lost" do
    income_trade account: @account, date: @mar, amount: 30, security: @aapl
    unknown = income_transaction account: @account, date: @mar + 1, amount: 7, extra: { "security_id" => SecureRandom.uuid }
    lay_flat_balances cash_by_date: { @mar => 30, @mar + 1 => 7 }

    by_security = income_by_security

    assert_equal [ unknown.id ], by_security.unattributed_events.map(&:entry_id)
    assert_equal BigDecimal(7), by_security.unattributed
  end

  # The events read the entries the daily rows read, converted the way they
  # convert them, so in two currencies they still sum to the drivers' income
  # to the cent, and an entry with no rate drops out of both.
  test "events in two currencies sum to the drivers income, and an unconvertible one is in neither" do
    income_trade account: @account, date: @mar, amount: 30, security: @aapl
    eur = create_portfolio_account(family: @family, currency: "EUR")
    income_trade account: eur, date: @mar, amount: 10, security: @msft
    (@mar - 1..@last_day).each do |date|
      lay_balance account: eur, date: date, opening: 1_000 + (date > @mar ? 10 : 0),
                  closing: 1_000 + (date >= @mar ? 10 : 0), cash_flow: date == @mar ? 10 : 0
      set_rate from: "EUR", to: "USD", date: date, rate: date == @mar - 1 ? 1.5 : 2.0
    end
    gbp = create_portfolio_account(family: @family, currency: "GBP")
    income_trade account: gbp, date: @mar, amount: 99, security: @aapl
    lay_balance account: gbp, date: @mar - 1, opening: 1_000, closing: 1_000
    lay_balance account: gbp, date: @mar, opening: 1_000, closing: 1_099, cash_flow: 99
    lay_flat_balances cash_by_date: { @mar => 30 }

    returns = Portfolio::DailyReturns.new(account_ids: [ @account.id, eur.id, gbp.id ], currency: "USD", period: period)
    events = Portfolio::Income.new(returns).to_h[:events]

    assert_equal BigDecimal(45), Portfolio::Drivers.new(returns).income, "precondition: 30 + 10 EUR at 1.5, GBP dropped"
    assert_equal Portfolio::Drivers.new(returns).income, events.sum(BigDecimal(0)) { |event| event[:amount] }
    assert_not_includes events.map { |event| event[:account_id] }, gbp.id
  end

  # Nothing on a Dividend entry marks it reinvested, so the pairing is by
  # security and account. Two payers on one day, one reinvested: a pairing by
  # date alone could hand the reinvestment to either.
  test "a reinvestment lands on the security it bought, not on another payer the same day" do
    income_trade account: @account, date: @mar, amount: 30, security: @aapl
    income_trade account: @account, date: @mar, amount: 20, security: @msft
    reinvestment_trade account: @account, date: @mar, security: @msft, qty: 2, price: 10
    lay_flat_balances cash_by_date: { @mar => 50 }

    by_security = income_by_security

    assert_equal BigDecimal(20), row_for(by_security, @msft).amount, "the reinvestment is not income itself"
    assert_equal BigDecimal(20), row_for(by_security, @msft).reinvested
    assert_equal BigDecimal(0), row_for(by_security, @aapl).reinvested
    assert_equal BigDecimal(20), by_security.reinvested
    assert_equal BigDecimal(30), by_security.cash_received
  end

  test "a reinvestment that settles two days after its dividend still pairs" do
    income_trade account: @account, date: @mar, amount: 20, security: @msft
    reinvestment_trade account: @account, date: @mar + 2, security: @msft, qty: 2, price: 10
    lay_flat_balances cash_by_date: { @mar => 20 }

    assert_equal BigDecimal(20), row_for(income_by_security, @msft).reinvested
  end

  # Capped at the income: a reinvestment larger than the dividend topped up
  # the purchase with cash already held, and that part is not income.
  test "reinvested is capped at the security's income" do
    income_trade account: @account, date: @mar, amount: 20, security: @msft
    reinvestment_trade account: @account, date: @mar, security: @msft, qty: 3, price: 10
    lay_flat_balances cash_by_date: { @mar => 20 }

    by_security = income_by_security

    assert_equal BigDecimal(20), row_for(by_security, @msft).reinvested
    assert_equal BigDecimal(0), by_security.cash_received
  end

  # The quick-edit badge offers Reinvestment on a Transaction too, so the cash
  # leg of a DRIP can carry the label beside the Trade that bought the units.
  # Only the Trade is the reinvestment, or the purchase counts twice.
  test "a transaction labelled reinvestment beside the trade is not counted again" do
    income_trade account: @account, date: @mar, amount: 100, security: @msft
    reinvestment_trade account: @account, date: @mar, security: @msft, qty: 5, price: 10
    @account.entries.create!(
      name: "Reinvestment", date: @mar, amount: 50, currency: "USD",
      entryable: Transaction.new(kind: "standard", investment_activity_label: "Reinvestment", extra: { "security_id" => @msft.id })
    )
    lay_flat_balances cash_by_date: { @mar => 50 }

    assert_equal BigDecimal(50), row_for(income_by_security, @msft).reinvested
  end

  # A feed that writes only Transactions (or a cash debit the user labelled)
  # has no Trade for the purchase; the labelled Transaction is then the only
  # record of it and is the reinvestment.
  test "a transaction labelled reinvestment with no trade beside it is the reinvestment" do
    income_trade account: @account, date: @mar, amount: 100, security: @msft
    @account.entries.create!(
      name: "Reinvestment", date: @mar, amount: 100, currency: "USD",
      entryable: Transaction.new(kind: "standard", investment_activity_label: "Reinvestment", extra: { "security_id" => @msft.id })
    )
    lay_flat_balances cash_by_date: { @mar => 0 }

    by_security = income_by_security

    assert_equal BigDecimal(100), row_for(by_security, @msft).reinvested
    assert_equal BigDecimal(0), by_security.cash_received
  end

  # Settlement lag: the cash leg can post days after the Trade. Any
  # Reinvestment Trade for the account and security in the period stands in
  # for its labelled Transactions, so the purchase counts once.
  test "a transaction labelled reinvestment days after the trade is not counted again" do
    income_trade account: @account, date: @mar, amount: 100, security: @msft
    reinvestment_trade account: @account, date: @mar, security: @msft, qty: 5, price: 10
    reinvestment_transaction account: @account, date: @mar + 3, amount: 50, security: @msft
    lay_flat_balances cash_by_date: { @mar => 50 }

    assert_equal BigDecimal(50), row_for(income_by_security, @msft).reinvested
  end

  # A Reinvestment is cash going out. A labelled Transaction that brought cash
  # in is a correction or a mislabel, and must not reduce what was reinvested.
  test "a negative transaction labelled reinvestment is ignored" do
    income_trade account: @account, date: @mar, amount: 100, security: @msft
    reinvestment_transaction account: @account, date: @mar, amount: 60, security: @msft
    reinvestment_transaction account: @account, date: @mar + 1, amount: -40, security: @msft
    lay_flat_balances cash_by_date: { @mar => 40, @mar + 1 => 40 }

    assert_equal BigDecimal(60), row_for(income_by_security, @msft).reinvested
  end

  # A Trade's amount is its entry's: positive for a purchase. A negative one
  # (a sell kept on the label, or a provider row that keeps its sign) brought
  # cash in and must not reduce what the real purchase reinvested.
  test "a negative reinvestment trade beside a real one is ignored" do
    income_trade account: @account, date: @mar, amount: 100, security: @msft
    reinvestment_trade account: @account, date: @mar, security: @msft, qty: 5, price: 10
    reinvestment_trade account: @account, date: @mar + 1, security: @msft, qty: -2, price: 10
    lay_flat_balances cash_by_date: { @mar => 50, @mar + 1 => 20 }

    assert_equal BigDecimal(50), row_for(income_by_security, @msft).reinvested
  end

  # Entry#split! copies the label to every part, so a Reinvestment debit split
  # into the purchase and a fee leaves a "Reinvestment" fee. The parts count,
  # fee included: dropping them would drop the purchase with it, and the fee
  # overstating the reinvestment is the accepted cost.
  test "the parts of a split transaction labelled reinvestment are counted" do
    income_trade account: @account, date: @mar, amount: 100, security: @msft
    debit = reinvestment_transaction account: @account, date: @mar, amount: 100, security: @msft
    debit.split!([ { name: "Units", amount: 90 }, { name: "Fee", amount: 10 } ])
    lay_flat_balances cash_by_date: { @mar => 0 }

    assert_equal BigDecimal(100), row_for(income_by_security, @msft).reinvested
  end

  # Each part is read on its own sign, so a part that brought cash in is left
  # out rather than netted against the other.
  test "a split reinvestment debit with a negative part counts its outflow part" do
    income_trade account: @account, date: @mar, amount: 200, security: @msft
    debit = reinvestment_transaction account: @account, date: @mar, amount: 100, security: @msft
    debit.split!([ { name: "Units", amount: 110 }, { name: "Rebate", amount: -10 } ])
    lay_flat_balances cash_by_date: { @mar => 100 }

    assert_equal BigDecimal(110), row_for(income_by_security, @msft).reinvested
  end

  # A plain purchase of the same security is not a reinvestment, whatever day
  # it falls on.
  test "a buy of a security that paid is not reinvested income" do
    income_trade account: @account, date: @mar, amount: 20, security: security_under_test
    buy_trade account: @account, date: @mar, qty: 1, price: 10
    lay_flat_balances cash_by_date: { @mar => 20 }

    assert_equal BigDecimal(0), income_by_security.reinvested
  end

  # The pairing reads ids as Security's uuid type casts them, as the rows do,
  # so a provider's hyphen-less spelling pairs with the trade's.
  test "a reinvestment pairs with a dividend that spells the security id without hyphens" do
    income_transaction account: @account, date: @mar, amount: 20, extra: { "security_id" => @msft.id.delete("-") }
    reinvestment_trade account: @account, date: @mar, security: @msft, qty: 1, price: 10
    lay_flat_balances cash_by_date: { @mar => 20 }

    assert_equal BigDecimal(10), row_for(income_by_security, @msft).reinvested
  end

  # Per account: a reinvestment of the same security in another account was
  # paid for by that account's money, not by this account's dividend.
  test "a reinvestment in another account does not pair with this account's dividend" do
    other = create_portfolio_account(family: @family)
    income_trade account: @account, date: @mar, amount: 20, security: @msft
    reinvestment_trade account: other, date: @mar, security: @msft, qty: 2, price: 10
    lay_flat_balances cash_by_date: { @mar => 20 }
    lay_balance account: other, date: @mar - 1, opening: 1_000, closing: 1_000

    returns = Portfolio::DailyReturns.new(account_ids: [ @account.id, other.id ], currency: "USD", period: period)
    income = Portfolio::Income.new(returns).to_h

    assert_equal({}, income[:reinvested_by_security])
  end

  # Shape change of the cached income hash: a v19 entry has neither events nor
  # the reinvested split, and served under the same key would read as a period
  # with no events. The version moves so it is never read.
  test "an income entry cached before events existed is not served" do
    dividend = income_trade account: @account, date: @mar, amount: 30, security: @aapl
    lay_flat_balances cash_by_date: { @mar => 30 }
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)

    performance = Portfolio::Performance.new(family: @family, account_ids: [ @account.id ], period: period)
    previous_key = performance.cache_key.sub("_#{Portfolio::Performance::CACHE_VERSION}_", "_v19_")
    Rails.cache.write("#{previous_key}_income", {
      buckets: [], total: BigDecimal(30), fees: 0, average_value: 0, fee_ratio: nil,
      by_security: { @aapl.id.to_s => BigDecimal(30) }
    })

    assert_equal [ dividend.id ], performance.income[:events].map { |event| event[:entry_id] },
                 "a v19 entry, written without events, must not be read"
  end

  test "events and the reinvested split survive the cache round trip" do
    dividend = income_trade account: @account, date: @mar, amount: 20, security: @msft
    reinvestment_trade account: @account, date: @mar, security: @msft, qty: 1, price: 10
    lay_flat_balances cash_by_date: { @mar => 20 }

    income = Marshal.load(Marshal.dump(Portfolio::Performance.new(
      family: @family, account_ids: [ @account.id ], period: period
    ).income))
    by_security = Portfolio::IncomeBySecurity.from_income(income)

    assert_equal [ dividend.id ], row_for(by_security, @msft).events.map(&:entry_id)
    assert_equal [ @mar ], row_for(by_security, @msft).events.map(&:date)
    assert_equal BigDecimal(10), row_for(by_security, @msft).reinvested
  end

  # SnapTrade books a stock dividend as a Dividend trade with units and no
  # cash, and the classifier reads the label.
  test "a stock dividend's entry of nothing is not listed" do
    cash = income_trade account: @account, date: @mar, amount: 30, security: @aapl
    @account.entries.create!(
      name: "Stock dividend", date: @mar + 1, amount: 0, currency: "USD",
      entryable: Trade.new(security: @aapl, qty: 2, price: 0, currency: "USD", investment_activity_label: "Dividend")
    )
    lay_flat_balances cash_by_date: { @mar => 30 }
    assert_equal 2, income_for.to_h[:events].size, "the classifier does count both entries"

    row = row_for(income_by_security, @aapl)

    assert_equal [ cash.id ], row.events.map(&:entry_id)
    assert_equal BigDecimal(30), row.amount
  end

  test "an event carries its account and whether it was a dividend or interest" do
    income_trade account: @account, date: @mar, amount: 30, security: @aapl
    income_transaction account: @account, date: @mar + 1, amount: 7, label: "Interest"
    lay_flat_balances cash_by_date: { @mar => 30, @mar + 1 => 7 }

    by_security = income_by_security
    events = by_security.rows.sole.events + by_security.unattributed_events

    assert_equal [ [ @account.id, "Dividend" ], [ @account.id, "Interest" ] ], events.map { |event| [ event.account_id, event.label ] }
  end

  # Trade::CreateForm books interest with no security against the account's
  # own cash.
  test "the account's own cash is not a payer" do
    income_trade account: @account, date: @mar, amount: 30, security: @aapl
    income_trade account: @account, date: @mar + 1, amount: 7, label: "Interest", security: Security.cash_for(@account)
    lay_flat_balances cash_by_date: { @mar => 30, @mar + 1 => 7 }

    by_security = income_by_security

    assert_equal 2, by_security.rows.size
    assert_equal 1, by_security.payers
  end

  # Up to the income is a dividend spent; a cent beyond it came from somewhere
  # else, which may be a dividend counted as cash.
  test "a reinvestment falls short when it spent more than its security's income in its account" do
    income_trade account: @account, date: @mar, amount: 20, security: @msft
    reinvestment_trade account: @account, date: @mar, security: @msft, qty: 2, price: 10
    lay_flat_balances cash_by_date: { @mar => 20 }
    assert_equal false, income_for.to_h[:reinvestment_shortfall]

    extra = reinvestment_trade account: @account, date: @mar, security: @msft, qty: 1, price: 0.01
    assert_equal true, income_for.to_h[:reinvestment_shortfall]

    extra.destroy!
    reinvestment_trade account: @account, date: @mar, security: @aapl, qty: 1, price: 10
    assert_equal true, income_for.to_h[:reinvestment_shortfall], "no AAPL dividend is on record"
  end

  test "part of a dividend reinvested is exactly that part" do
    income_trade account: @account, date: @mar, amount: 30, security: @msft
    reinvestment_trade account: @account, date: @mar, security: @msft, qty: 2, price: 10
    lay_flat_balances cash_by_date: { @mar => 10 }

    assert_equal BigDecimal(20), income_by_security.reinvested
    assert_equal BigDecimal(10), income_by_security.cash_received
  end

  # Paid and reversed, so nothing was left to reinvest, and nothing to divide by.
  test "a reinvestment pairs with nothing when its dividend was reversed" do
    [ -30, -40 ].each do |reversal|
      entries = [ income_trade(account: @account, date: @mar, amount: 30, security: @msft),
                  income_trade(account: @account, date: @mar + 1, amount: reversal, security: @msft),
                  reinvestment_trade(account: @account, date: @mar, security: @msft, qty: 2, price: 10) ]
      income = income_for.to_h

      assert_empty income[:reinvested_by_security], reversal
      assert_equal true, income[:reinvestment_shortfall], reversal
      entries.each(&:destroy!)
    end
  end

  # Units bought in fractions rarely cost the dividend to the last digit.
  test "a reinvestment over its dividend by less than a cent is not short" do
    lay_flat_balances cash_by_date: { @mar => 10 }

    # A dividend of 10 and 0.3333 units at 30.01, then the digits the other way.
    [ [ "10", "0.3333", "30.01", "10.0023" ], [ "9.9977", "1", "10", "10" ] ].each do |dividend, qty, price, cost|
      paid = income_trade account: @account, date: @mar, amount: BigDecimal(dividend), security: @msft
      spent = reinvestment_trade account: @account, date: @mar, security: @msft, qty: BigDecimal(qty), price: BigDecimal(price)
      assert_equal BigDecimal(cost), spent.reload.amount, "the premise"

      income = income_for.to_h

      assert_equal false, income[:reinvestment_shortfall], dividend
      assert_equal({ @msft.id => BigDecimal(dividend) }, income[:reinvested_by_security])
      [ paid, spent ].each(&:destroy!)
    end
  end

  # 100 paid at 1.50 and 99 of it reversed at 1.60: 1 is left, worth -8.40.
  test "the split falls short when a reversal at another rate leaves the reinvested amount negative" do
    eur = create_portfolio_account(family: @family, currency: "EUR")
    { @mar - 1 => 1.5, @mar + 3 => 1.6 }.each { |date, rate| set_rate from: "EUR", to: "USD", date: date, rate: rate }
    income_trade account: eur, date: @mar, amount: 100, security: @msft
    income_trade account: eur, date: @mar + 4, amount: -99, security: @msft
    reinvestment_trade account: eur, date: @mar + 4, security: @msft, qty: 1, price: 1

    income = income_for(account: eur).to_h

    assert_equal BigDecimal("-8.4"), income[:reinvested_by_security].fetch(@msft.id), "the premise"
    assert_equal true, income[:reinvestment_shortfall]
  end

  # 20 USD paid, reversed as 30 AUD, and 20 USD spent: 18 reinvested of nothing.
  test "the split falls short when a reversal in another currency leaves less income than was reinvested" do
    aud = create_portfolio_account(family: @family, currency: "AUD")
    set_rate from: "USD", to: "AUD", date: @mar - 1, rate: 1.5
    set_rate from: "AUD", to: "USD", date: @mar - 1, rate: 0.6
    income_trade account: aud, date: @mar, amount: 20, security: @msft, currency: "USD"
    reinvestment_trade account: aud, date: @mar, security: @msft, qty: 2, price: 10, currency: "USD"
    assert_equal false, income_for(account: aud).to_h[:reinvestment_shortfall], "the control: no reversal"

    income_trade account: aud, date: @mar, amount: -30, security: @msft, currency: "AUD"
    income_trade account: aud, date: @mar, amount: 50, security: @aapl, currency: "AUD"
    income = income_for(account: aud).to_h

    assert_equal BigDecimal(0), income[:by_security].fetch(@msft.id)
    assert_equal BigDecimal(18), income[:reinvested_by_security].fetch(@msft.id), "the premise"
    assert_equal true, income[:reinvestment_shortfall]
  end

  # 20 USD paid on an AUD account and spent four days later. The rate between
  # the two is not a cent received in cash, nor one the dividend was short of.
  test "a dividend and its reinvestment pair as recorded, whatever the rate did between" do
    aud = create_portfolio_account(family: @family, currency: "AUD")
    income_trade account: aud, date: @mar, amount: 20, security: @msft, currency: "USD"
    spent = reinvestment_trade account: aud, date: @mar + 4, security: @msft, qty: 2, price: 10, currency: "USD"

    [ 1.6, 1.5, 1.4 ].each do |later|
      { @mar - 1 => 1.5, @mar => 1.5, @mar + 4 => later }.each { |date, rate| set_rate from: "USD", to: "AUD", date: date, rate: rate }
      { @mar - 1 => 0.6, @mar + 3 => 0.7 }.each { |date, rate| set_rate from: "AUD", to: "USD", date: date, rate: rate }
      income = income_for(account: aud).to_h

      assert_equal BigDecimal(18), income[:total], "20 at 1.5 and then 0.6"
      assert_equal({ @msft.id => BigDecimal(18) }, income[:reinvested_by_security], later)
      assert_equal false, income[:reinvestment_shortfall], later
    end

    spent.update!(amount: 5)
    assert_equal({ @msft.id => BigDecimal("4.5") }, income_for(account: aud).to_h[:reinvested_by_security])
  end

  # Worth more or less than the dividend is a question of the rate, so the two
  # are not compared.
  test "a reinvestment in a currency none of its dividends were paid in falls short" do
    aud = create_portfolio_account(family: @family, currency: "AUD")
    set_rate from: "USD", to: "AUD", date: @mar - 1, rate: 1.5
    set_rate from: "AUD", to: "USD", date: @mar - 1, rate: 0.6
    income_trade account: aud, date: @mar, amount: 20, security: @msft, currency: "USD"
    reinvestment_trade account: aud, date: @mar, security: @msft, qty: 1, price: 3, currency: "AUD"

    income = income_for(account: aud).to_h
    assert_empty income[:reinvested_by_security]
    assert_equal true, income[:reinvestment_shortfall]

    income_trade account: aud, date: @mar, amount: 3, security: @msft, currency: "AUD"
    income = income_for(account: aud).to_h
    assert_equal({ @msft.id => BigDecimal("1.8") }, income[:reinvested_by_security])
    assert_equal false, income[:reinvestment_shortfall]
  end

  test "a cash leg in another currency than its trade is not counted again" do
    aud = create_portfolio_account(family: @family, currency: "AUD")
    set_rate from: "USD", to: "AUD", date: @mar - 1, rate: 1.5
    set_rate from: "AUD", to: "USD", date: @mar - 1, rate: 0.6
    income_trade account: aud, date: @mar, amount: 20, security: @msft, currency: "USD"
    reinvestment_trade account: aud, date: @mar, security: @msft, qty: 2, price: 10, currency: "USD"
    reinvestment_transaction account: aud, date: @mar, amount: 30, security: @msft

    assert_equal false, income_for(account: aud).to_h[:reinvestment_shortfall]
  end

  test "a reinvestment falls short when its dividend names no security, or it names none itself" do
    income_transaction account: @account, date: @mar, amount: 20
    lay_flat_balances cash_by_date: { @mar => 20 }
    assert_equal false, income_for.to_h[:reinvestment_shortfall], "the control: nothing was reinvested"

    entry = reinvestment_trade account: @account, date: @mar, security: @msft, qty: 2, price: 10
    assert_equal true, income_for.to_h[:reinvestment_shortfall]

    entry.destroy!
    @account.entries.create!(name: "Reinvestment", date: @mar, amount: 20, currency: "USD",
                             entryable: Transaction.new(kind: "standard", investment_activity_label: "Reinvestment"))
    assert_equal true, income_for.to_h[:reinvestment_shortfall]
    assert_empty income_for.to_h[:reinvested_by_security], "two entries naming nothing are not a pair"
  end

  test "the table's rows end with the unattributed income and the total they add up to" do
    income_trade account: @account, date: @mar, amount: 30, security: @aapl
    unnamed = income_transaction account: @account, date: @mar + 1, amount: 7
    lay_flat_balances cash_by_date: { @mar => 30, @mar + 1 => 7 }

    rows = income_by_security.table_rows

    assert_equal %i[security unattributed total], rows.map(&:kind)
    assert_equal [ unnamed.id ], rows.second.events.map(&:entry_id)
    assert_equal rows.last.amount, rows[0..-2].sum(BigDecimal(0), &:amount)
  end

  private
    def period
      Period.custom(start_date: @mar - 1, end_date: @last_day)
    end

    def income_for(account: @account)
      Portfolio::Income.new(Portfolio::DailyReturns.new(account_ids: [ account.id ], currency: @family.currency, period: period))
    end

    def income_by_security
      income = income_for.to_h

      Portfolio::IncomeBySecurity.from_income(income)
    end

    def row_for(by_security, security)
      by_security.rows.find { |row| row.security == security }
    end

    # A DRIP's purchase: the shares the dividend bought, cash out and units in.
    def reinvestment_trade(account:, date:, security:, qty:, price:, currency: account.currency)
      account.entries.create!(
        name: "Reinvestment", date: date, amount: BigDecimal((qty * price).to_s), currency: currency,
        entryable: Trade.new(security: security, qty: qty, price: price, currency: currency,
                             investment_activity_label: "Reinvestment")
      )
    end

    def reinvestment_transaction(account:, date:, amount:, security:)
      account.entries.create!(
        name: "Reinvestment", date: date, amount: BigDecimal(amount.to_s), currency: account.currency,
        entryable: Transaction.new(kind: "standard", investment_activity_label: "Reinvestment", extra: { "security_id" => security.id })
      )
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
