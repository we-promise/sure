require "test_helper"

class Balance::MaterializerTest < ActiveSupport::TestCase
  include EntriesTestHelper
  include BalanceTestHelper

  setup do
    @account = families(:empty).accounts.create!(
      name: "Test",
      balance: 20000,
      cash_balance: 20000,
      currency: "USD",
      accountable: Investment.new
    )
  end

  # A sync and a lot edit's restatement both take the account row lock before
  # writing holdings, so they cannot deadlock on each other's rows.
  test "materializing takes the account row lock before writing holdings" do
    order = sequence("materialize")
    Account.any_instance.expects(:lock!).in_sequence(order).returns(true)
    Holding::Materializer.any_instance.expects(:materialize_holdings).in_sequence(order).returns([])

    Balance::Materializer.new(@account, strategy: :forward).materialize_balances
  end

  test "syncs balances" do
    Holding::Materializer.any_instance.expects(:materialize_holdings).returns([]).once

    expected_balances = [
      Balance::BalanceData.new(
        account: @account, date: 1.day.ago.to_date, balance: 1000, cash_balance: 1000, currency: "USD",
        start_cash_balance: 500, start_non_cash_balance: 0, cash_inflows: 500,
        cash_outflows: 0, non_cash_inflows: 0, non_cash_outflows: 0,
        net_market_flows: 0, cash_adjustments: 0, non_cash_adjustments: 0, flows_factor: 1
      ),
      Balance::BalanceData.new(
        account: @account, date: Date.current, balance: 1000, cash_balance: 1000, currency: "USD",
        start_cash_balance: 1000, start_non_cash_balance: 0, cash_inflows: 0,
        cash_outflows: 0, non_cash_inflows: 0, non_cash_outflows: 0,
        net_market_flows: 0, cash_adjustments: 0, non_cash_adjustments: 0, flows_factor: 1
      )
    ]

    Balance::ForwardCalculator.any_instance.expects(:calculate).returns(expected_balances)

    assert_difference "@account.balances.count", 2 do
      Balance::Materializer.new(@account, strategy: :forward).materialize_balances
    end

    assert_balance_fields_persisted(expected_balances)
  end

  # Holding::PortfolioCache keeps a EUR price unconverted when the pair has no
  # rate and stores the row in USD, so the row itself says so, on its own day
  # and on the days the calculator carries it to. A holding edit runs a
  # materialization scoped to its own security; on the day of the last sync the
  # other security's rows already reach today, so they, and the mark, stand.
  test "a holding priced at 1:1 marks its balances, and a partial sync of another security keeps them" do
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    @account.entries.create!(name: "Opening", date: 4.days.ago.to_date, amount: 10_000, currency: "USD",
                             entryable: Valuation.new(kind: "opening_anchor"))
    euro = Security.create!(ticker: "EURX", name: "Euro listed")
    dollar = Security.create!(ticker: "USDX", name: "Dollar listed")
    [ euro, dollar ].each do |security|
      @account.entries.create!(name: "Buy", date: 3.days.ago.to_date, amount: 1_000, currency: "USD",
                               entryable: Trade.new(security: security, qty: 10, price: 100, currency: "USD", investment_activity_label: "Buy"))
    end
    euro.prices.create!(date: 2.days.ago.to_date, price: 110, currency: "EUR")
    dollar.prices.create!(date: 2.days.ago.to_date, price: 105, currency: "USD")
    parity = -> { @account.balances.order(:date).pluck(:date, :holdings_valued_at_parity).to_h }
    expected = { 4.days.ago.to_date => false, 3.days.ago.to_date => false,
                 2.days.ago.to_date => true, 1.day.ago.to_date => true, Date.current => true }

    Balance::Materializer.new(@account, strategy: :forward).materialize_balances

    assert_equal expected, parity.call
    assert @account.holdings.find_by!(security: euro, date: 1.day.ago.to_date).price_at_parity, "carried over a day with no price"
    refute @account.holdings.find_by!(security: dollar, date: 1.day.ago.to_date).price_at_parity

    Balance::Materializer.new(@account, strategy: :forward, security_ids: [ dollar.id ]).materialize_balances

    assert_equal expected, parity.call, "re-materializing another security keeps the mark"
  end

  # A holding edit runs a materialization scoped to one security. The day after
  # the last full sync, the other security has no row for the new day, so the
  # day's total must still count it.
  test "a scoped run the day after a full sync still counts the other holdings in the total" do
    first, _second = two_priced_securities
    Balance::Materializer.new(@account, strategy: :forward).materialize_balances
    day_one = @account.balances.find_by!(date: Date.current)
    assert_equal 2_000, day_one.end_balance - day_one.end_cash_balance, "precondition: both holdings are worth 2000 on day 1"

    travel 1.day
    Balance::Materializer.new(@account, strategy: :forward, security_ids: [ first.id ]).materialize_balances

    day_two = @account.balances.find_by!(date: Date.current)
    assert_equal 2_000, day_two.end_balance - day_two.end_cash_balance,
      "holdings value on day 2 counts both securities"
  end

  test "a scoped run on the day of a full sync rebuilds only its own security" do
    first, second = two_priced_securities
    Balance::Materializer.new(@account, strategy: :forward).materialize_balances
    second_row = @account.holdings.find_by!(security: second, date: Date.current)
    second_row.update_columns(price: 7, amount: 70)

    Balance::Materializer.new(@account, strategy: :forward, security_ids: [ first.id ]).materialize_balances

    assert_equal 70, second_row.reload.amount, "the other security's row was left alone"
    assert_equal 1_000, @account.holdings.find_by!(security: first, date: Date.current).amount
  end

  test "a fully sold position in another security does not break the total after a scoped run" do
    first, second = two_priced_securities
    create_trade(second, account: @account, qty: -10, date: 2.days.ago.to_date, price: 100)
    Balance::Materializer.new(@account, strategy: :forward).materialize_balances

    travel 1.day
    Balance::Materializer.new(@account, strategy: :forward, security_ids: [ first.id ]).materialize_balances

    day_two = @account.balances.find_by!(date: Date.current)
    assert_equal 1_000, day_two.end_balance - day_two.end_cash_balance
  end

  test "a locked cost basis on another holding survives a scoped run the next day" do
    first, second = two_priced_securities
    Balance::Materializer.new(@account, strategy: :forward).materialize_balances
    locked = @account.holdings.find_by!(security: second, date: Date.current)
    locked.update_columns(cost_basis: 42, cost_basis_source: "manual", cost_basis_locked: true)

    travel 1.day
    Balance::Materializer.new(@account, strategy: :forward, security_ids: [ first.id ]).materialize_balances

    assert_equal 42, locked.reload.cost_basis
    assert locked.cost_basis_locked?
    assert_equal "manual", locked.cost_basis_source
  end

  # Clearing holdings that no trade explains is a full sync's job. A scoped run
  # that reaches further than its own security must still leave them alone.
  test "a scoped run the next day keeps a holding that has no trades" do
    first, _second = two_priced_securities
    Balance::Materializer.new(@account, strategy: :forward).materialize_balances
    untraded = Security.create!(ticker: "NOTRADEX", name: "No trades")
    entered = @account.holdings.create!(security: untraded, date: Date.current, qty: 1, price: 50, amount: 50, currency: "USD",
                                        cost_basis: 42, cost_basis_source: "manual", cost_basis_locked: true)

    travel 1.day
    Balance::Materializer.new(@account, strategy: :forward, security_ids: [ first.id ]).materialize_balances

    assert_equal 42, Holding.find_by(id: entered.id)&.cost_basis
    day_two = @account.balances.find_by!(date: Date.current)
    assert_equal 2_000, day_two.end_balance - day_two.end_cash_balance
  end

  # A security never priced whose only trades move no units (income alone)
  # gets no row from the calculator, so it leaves the others starting at
  # their last stored day rather than at the first.
  test "a scoped run starts the others at their last stored day despite a security that never gets a row" do
    first, second = two_priced_securities
    unpriced = Security.create!(ticker: "NOPRICEX", name: "Never priced")
    create_trade(unpriced, account: @account, qty: 0, date: 2.days.ago.to_date, price: 1)
    Balance::Materializer.new(@account, strategy: :forward).materialize_balances
    synced_on = Date.current
    assert_empty @account.holdings.where(security: unpriced), "precondition: it has no rows"
    travel 1.day
    written_before = @account.holdings.where(security: second, date: ...synced_on).order(:date).pluck(:date, :updated_at)

    Balance::Materializer.new(@account.reload, strategy: :forward, security_ids: [ first.id ]).materialize_balances
    written = @account.holdings.where(security: second, date: ...synced_on).order(:date).pluck(:date, :updated_at)
    after_scoped = sibling_snapshot([ second, unpriced ])
    Balance::Materializer.new(@account.reload, strategy: :forward).materialize_balances
    after_full = sibling_snapshot([ second, unpriced ])

    assert written_before.any?, "precondition: the other has rows before its last stored day"
    assert_equal written_before, written, "its rows before that day are not written"
    assert_equal after_full, after_scoped
  end

  # A held security with no trades gets no row from the calculator, so an old
  # row of its own leaves the traded others starting at their last stored day.
  test "a scoped run starts the others at their last stored day despite an old untraded holding" do
    first, second = two_priced_securities
    Balance::Materializer.new(@account, strategy: :forward).materialize_balances
    synced_on = Date.current
    untraded = Security.create!(ticker: "NOTRADEX", name: "No trades")
    @account.holdings.create!(security: untraded, date: 3.days.ago.to_date, qty: 1, price: 50, amount: 50, currency: "USD")
    travel 1.day
    written_before = @account.holdings.where(security: second, date: ...synced_on).order(:date).pluck(:date, :updated_at)

    Balance::Materializer.new(@account.reload, strategy: :forward, security_ids: [ first.id ]).materialize_balances
    written = @account.holdings.where(security: second, date: ...synced_on).order(:date).pluck(:date, :updated_at)
    after_scoped = sibling_snapshot(second)
    Balance::Materializer.new(@account.reload, strategy: :forward).materialize_balances
    after_full = sibling_snapshot(second)

    assert written_before.any?, "precondition: the other has rows before its last stored day"
    assert_equal written_before, written, "its rows before that day are not written"
    assert_equal after_full[:holdings], after_scoped[:holdings], "the other security's rows"
    assert_equal after_full[:lots], after_scoped[:lots], "the other security's lots"
    # A full sync purges the untraded holding, so the day it was on differs.
    untraded_day = ->(rows) { rows.reject { |row| row.first == 4.days.ago.to_date } }
    assert_equal untraded_day.call(after_full[:balances]), untraded_day.call(after_scoped[:balances]), "the balances"
  end

  # The edited holding has no trades, so the run writes no row for it today. An
  # entry dated today still gives the day a balance, which must count the others.
  test "a scoped run on a holding without trades counts the others when an entry is dated today" do
    two_priced_securities
    Balance::Materializer.new(@account, strategy: :forward).materialize_balances
    untraded = Security.create!(ticker: "NOTRADEX", name: "No trades")
    @account.holdings.create!(security: untraded, date: Date.current, qty: 1, price: 50, amount: 50, currency: "USD")

    travel 1.day
    create_transaction(account: @account, amount: 10, date: Date.current, currency: "USD")
    Balance::Materializer.new(@account, strategy: :forward, security_ids: [ untraded.id ]).materialize_balances

    day_two = @account.balances.find_by!(date: Date.current)
    assert_equal 2_000, day_two.end_balance - day_two.end_cash_balance
  end

  # After a missed sync the last balance day can be an entry's date between the
  # last holding rows and today.
  test "a scoped run on a holding without trades counts the others when an entry follows the last rows" do
    two_priced_securities
    Balance::Materializer.new(@account, strategy: :forward).materialize_balances
    untraded = Security.create!(ticker: "NOTRADEX", name: "No trades")
    @account.holdings.create!(security: untraded, date: Date.current, qty: 1, price: 50, amount: 50, currency: "USD")

    travel 1.day
    create_transaction(account: @account, amount: 10, date: Date.current, currency: "USD")
    travel 1.day
    Balance::Materializer.new(@account, strategy: :forward, security_ids: [ untraded.id ]).materialize_balances

    latest = @account.balances.order(:date).last
    assert_equal 2_000, latest.end_balance - latest.end_cash_balance
  end

  # A trade dated tomorrow gives its security no row for today, so a run
  # scoped to it must not move the balance on to today without it.
  test "a scoped run on a security whose only trade is scheduled leaves the totals as they were" do
    two_priced_securities
    Balance::Materializer.new(@account, strategy: :forward).materialize_balances
    untraded = Security.create!(ticker: "NOTRADEX", name: "No trades")
    held = @account.holdings.create!(security: untraded, date: Date.current, qty: 1, price: 50, amount: 50, currency: "USD")
    Balance::Materializer.new(@account, strategy: :forward, security_ids: [ untraded.id ]).materialize_balances
    assert_equal 10_050, @account.reload.balance, "precondition: the entered holding counts"

    travel 1.day
    scheduled = Security.create!(ticker: "LATERX", name: "Later")
    Security::Price.create!(security: scheduled, date: 1.day.from_now.to_date, price: 100)
    create_trade(scheduled, account: @account, qty: 1, date: 1.day.from_now.to_date, price: 100)
    held.update_columns(security_id: scheduled.id)
    Balance::Materializer.new(@account, strategy: :forward, security_ids: [ scheduled.id ]).materialize_balances

    assert_nil @account.balances.find_by(date: Date.current), "the run adds no balance for today"
    assert_equal 10_050, @account.reload.balance
  end

  # Priced through today, the same security gets a row for today at no
  # quantity, and that gives today a balance, which must count the others.
  test "a scoped run on a priced security whose only trade is scheduled counts the others today" do
    two_priced_securities
    Balance::Materializer.new(@account, strategy: :forward).materialize_balances

    travel 1.day
    scheduled = Security.create!(ticker: "LATERX", name: "Later")
    (1.day.ago.to_date..1.day.from_now.to_date).each { |date| Security::Price.create!(security: scheduled, date: date, price: 100) }
    create_trade(scheduled, account: @account, qty: 1, date: 1.day.from_now.to_date, price: 100)
    Balance::Materializer.new(@account, strategy: :forward, security_ids: [ scheduled.id ]).materialize_balances

    today = @account.balances.find_by!(date: Date.current)
    assert_equal 2_000, today.end_balance - today.end_cash_balance
    assert_equal 10_000, @account.reload.balance
  end

  # The other securities are rebuilt while the account row is locked, so a
  # price in another currency uses stored rates only and is otherwise kept at
  # 1:1, marked; the next full sync converts it.
  test "a scoped run rebuilds the others from stored rates without asking the provider" do
    first, _second = two_priced_securities
    euro = euro_priced_security
    full_sync_without_provider

    travel 1.day
    ExchangeRate.expects(:provider).never
    Balance::Materializer.new(@account, strategy: :forward, security_ids: [ first.id ]).materialize_balances

    row = @account.holdings.find_by!(security: euro, date: Date.current)
    assert row.price_at_parity
    assert_equal 1_000, row.amount
  end

  test "a scoped run on a priced security whose only trade is scheduled rebuilds the others without asking the provider" do
    two_priced_securities
    euro = euro_priced_security
    full_sync_without_provider

    travel 1.day
    scheduled = Security.create!(ticker: "LATERX", name: "Later")
    (1.day.ago.to_date..1.day.from_now.to_date).each { |date| Security::Price.create!(security: scheduled, date: date, price: 100) }
    create_trade(scheduled, account: @account, qty: 1, date: 1.day.from_now.to_date, price: 100)
    ExchangeRate.expects(:provider).never
    Balance::Materializer.new(@account, strategy: :forward, security_ids: [ scheduled.id ]).materialize_balances

    row = @account.holdings.find_by!(security: euro, date: Date.current)
    assert row.price_at_parity
    assert_equal 1_000, row.amount
  end

  test "a scoped run converts the others at a stored rate" do
    first, _second = two_priced_securities
    euro = euro_priced_security
    (4.days.ago.to_date..2.days.from_now.to_date).each do |date|
      ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: date, rate: 1.1)
    end
    Balance::Materializer.new(@account, strategy: :forward).materialize_balances

    travel 1.day
    ExchangeRate.expects(:provider).never
    Balance::Materializer.new(@account, strategy: :forward, security_ids: [ first.id ]).materialize_balances

    row = @account.holdings.find_by!(security: euro, date: Date.current)
    refute row.price_at_parity
    assert_equal 1_100, row.amount
  end

  test "a scoped run converts the others at an older stored rate rather than at 1:1" do
    first, _second = two_priced_securities
    euro = euro_priced_security
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: 10.days.ago.to_date, rate: 1.1)
    full_sync_without_provider

    travel 1.day
    ExchangeRate.expects(:provider).never
    Balance::Materializer.new(@account, strategy: :forward, security_ids: [ first.id ]).materialize_balances

    row = @account.holdings.find_by!(security: euro, date: Date.current)
    refute row.price_at_parity
    assert_equal 1_100, row.amount
  end

  # A purchase saved before its first sync has a trade but no holding rows yet.
  # A run scoped to another security must still give it a row for today, as
  # the day's cash already has the purchase taken out.
  test "a scoped run counts a purchase that has not been synced yet" do
    first, _second = two_priced_securities
    Balance::Materializer.new(@account, strategy: :forward).materialize_balances

    travel 1.day
    unsynced = Security.create!(ticker: "UNSYNCX", name: "Unsynced")
    (1.day.ago.to_date..1.day.from_now.to_date).each { |date| Security::Price.create!(security: unsynced, date: date, price: 100) }
    create_trade(unsynced, account: @account, qty: 10, date: Date.current, price: 100)
    Balance::Materializer.new(@account, strategy: :forward, security_ids: [ first.id ]).materialize_balances

    assert_equal 1_000, @account.holdings.find_by(security: unsynced, date: Date.current)&.amount
    assert_equal 10_000, @account.reload.balance
  end

  # The others are rebuilt from the earliest of their last stored days on.
  # Their rows before it stand as the last sync wrote them, and every row,
  # lot and balance comes out as a rebuild of every day leaves them: a price
  # gap across that day is carried from the last priced row before it,
  # through a split inside the gap, and the lots still replay every trade.
  test "a scoped run rebuilds the others from their last stored day as a full rebuild would" do
    first, gappy, steady = stale_siblings
    opening = @account.holding_lots.create!(security: steady, qty: 2, unit_cost: 30, currency: "USD")
    Balance::Materializer.new(@account, strategy: :forward).materialize_balances
    synced_on = Date.current
    travel 2.days
    before = holding_rows
    written_before = holding_rows(%i[security_id date updated_at])
    lots_before = lot_rows

    floored, written = scoped_result_and_writes(first)

    assert_equal full_sync_after_scoped(first), floored
    siblings = [ gappy.id, steady.id ]
    stored = ->(rows) { rows.select { |row| siblings.include?(row[:security_id]) && row[:date] < synced_on } }
    assert_equal stored.call(before), stored.call(floored[:holdings])
    assert_equal stored.call(written_before), stored.call(written), "their rows before that day are not written"
    rebuilt = written.select { |row| siblings.include?(row[:security_id]) && row[:date] >= synced_on }
    assert_equal 6, rebuilt.size
    assert rebuilt.all? { |row| row[:updated_at] == Time.current }, "their rows from that day on are written"

    carried = floored[:holdings].find { |row| row[:security_id] == gappy.id && row[:date] == 1.day.ago.to_date }
    assert_equal [ 16, 54 ], [ carried[:qty], carried[:price] ], "precondition: carried across the gap and through the split"

    steady_lots = ->(rows) { rows.select { |row| row[:security_id] == steady.id } }
    assert_equal steady_lots.call(lots_before), steady_lots.call(floored[:lots]), "the stale sibling's lots stand"
    assert_includes floored[:lots], lots_before.find { |row| row[:id] == opening.id }, "its opening lot stands"
    assert_equal full_sync_result.slice(:lots, :disposals), floored.slice(:lots, :disposals)
  end

  # The run checks a figure the user locked before that day against the units
  # it works out for the locked row's day, so it starts there instead.
  test "a scoped run starts the others no later than a locked row before their last stored day" do
    first, _gappy, steady = stale_siblings
    Balance::Materializer.new(@account, strategy: :forward).materialize_balances
    locked = @account.holdings.find_by!(security: steady, date: 4.days.ago.to_date)
    locked.update_columns(cost_basis: 42, cost_basis_source: "manual", cost_basis_locked: true)
    travel 2.days

    floored = scoped_result(first)

    assert_equal full_sync_after_scoped(first), floored
    assert floored[:holdings].any? { |row| row[:security_id] == steady.id && row[:cost_basis_carried] },
      "precondition: the locked figure carries onto the rebuilt rows"
  end

  # A trade on another security dated before its last stored day, entered
  # after the last sync, reaches that security's rows and the balances on a
  # scoped run of a different security, as a full sync afterwards leaves them.
  test "a backdated trade on another security reaches its rows and balances on a scoped run" do
    first, second, _bought = backdated_sibling
    create_trade(second, account: @account, qty: 5, date: 2.days.ago.to_date, price: 100)

    assert_scoped_run_matches_full_sync(first, second)
  end

  test "a backdated trade on another security edited to a new quantity reaches its rows on a scoped run" do
    first, second, bought = backdated_sibling
    bought.update!(amount: 1_500)
    bought.entryable.update!(qty: 15)

    assert_scoped_run_matches_full_sync(first, second)
  end

  test "a backdated trade on another security moved earlier reaches its rows on a scoped run" do
    first, second, bought = backdated_sibling
    bought.update!(date: 5.days.ago.to_date)

    assert_scoped_run_matches_full_sync(first, second)
  end

  # Moved past the other security's last stored day, the trade is no longer
  # dated before it, yet the rows between its old day and that one held it.
  test "a backdated trade on another security moved later reaches its rows on a scoped run" do
    first, second, bought = backdated_sibling
    bought.update!(date: Date.current)

    assert_scoped_run_matches_full_sync(first, second)
  end

  test "a backdated trade on another security deleted leaves its rows on a scoped run" do
    first, second, bought = backdated_sibling
    bought.destroy!

    assert_scoped_run_matches_full_sync(first, second)
  end

  # A new price moves no units, so only the trade having changed after the
  # rows were written says they are stale.
  test "a backdated trade on another security repriced reaches its cost basis on a scoped run" do
    first, second, bought = backdated_sibling
    bought.update!(amount: 1_200)
    bought.entryable.update!(price: 120)

    assert_scoped_run_matches_full_sync(first, second)
  end

  # With no market prices, a purchase's own price is its day's only one.
  # Deleted, that day has no price and is carried from the day before, so
  # the rows from it on hold the old units at the old price.
  test "a deleted purchase that priced its day reaches the other security's rows on a scoped run" do
    scoped, _unpriced, (_, added) = unpriced_sibling
    added.destroy!

    assert_equal full_sync_after_scoped(scoped), scoped_result(scoped)
  end

  # A day a provider's row covers has no row of the account's own, and the
  # run does not take that for a stale one.
  test "a day covered by a provider's row does not start the others' rebuild earlier on a scoped run" do
    scoped, unpriced, _bought = unpriced_sibling
    provider = @account.account_providers.create!(provider: @account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
      .coinstats_accounts.create!(name: "Provider", currency: "USD"))
    covered = @account.holdings.find_by!(security: unpriced, date: 4.days.ago.to_date)
    covered.update_columns(account_provider_id: provider.id)
    quiet_day = 3.days.ago.to_date
    before = holding_rows(%i[security_id date updated_at])

    result, written = scoped_result_and_writes(scoped)

    assert_equal full_sync_after_scoped(scoped), result
    quiet = ->(rows) { rows.find { |row| row[:security_id] == unpriced.id && row[:date] == quiet_day } }
    assert_equal quiet.call(before), quiet.call(written), "the day after the covered one is not written"
  end

  # Rows in another currency are not the account's own, whatever they hold.
  test "a stored row in another currency does not start the others' rebuild earlier on a scoped run" do
    scoped, unpriced, _bought = unpriced_sibling
    stored = @account.holdings.find_by!(security: unpriced, date: 4.days.ago.to_date)
    stored.dup.tap { |row| row.assign_attributes(currency: "EUR", qty: 999) }.save!
    quiet_day = 3.days.ago.to_date
    before = holding_rows(%i[security_id date updated_at])

    result, written = scoped_result_and_writes(scoped)

    assert_equal full_sync_after_scoped(scoped), result
    quiet = ->(rows) { rows.find { |row| row[:security_id] == unpriced.id && row[:date] == quiet_day } }
    assert_equal quiet.call(before), quiet.call(written), "the day after the EUR one is not written"
  end

  # A buy and a sell on one day net to no units, but the day's price and the
  # cost carried on from it both came from them.
  test "a deleted buy and sell that net to nothing reach the other security's rows on a scoped run" do
    scoped, unpriced, _bought = unpriced_sibling
    travel(-1.day)
    pair = [ create_trade(unpriced, account: @account, qty: 6, date: 2.days.ago.to_date, price: 140),
             create_trade(unpriced, account: @account, qty: -6, date: 2.days.ago.to_date, price: 150) ]
    Balance::Materializer.new(@account.reload, strategy: :forward).materialize_balances
    travel 1.day
    pair.each(&:destroy!)

    assert_equal full_sync_after_scoped(scoped), scoped_result(scoped)
  end

  test "an edited purchase on a day with no market price reaches the other security's rows on a scoped run" do
    scoped, _unpriced, (_, added) = unpriced_sibling
    added.update!(amount: 650)
    added.entryable.update!(qty: 5, price: 130)

    assert_equal full_sync_after_scoped(scoped), scoped_result(scoped)
  end

  # Moved a day later, the purchase leaves its old day with no price, so
  # that day is carried from the one before it.
  test "a purchase moved to another day reaches the other security's rows on a scoped run" do
    scoped, _unpriced, (_, added) = unpriced_sibling
    added.update!(date: 2.days.ago.to_date)

    assert_equal full_sync_after_scoped(scoped), scoped_result(scoped)
  end

  # A position reset rebuilds the securities it touches together, so the
  # run is scoped to two of them; a third behind today is rebuilt as well.
  test "a run scoped to two securities rebuilds a third behind today as a full sync would" do
    travel_to Time.zone.local(2026, 12, 10, 12)
    @account.entries.create!(name: "Opening", date: 6.days.ago.to_date, amount: 10_000, currency: "USD",
                             entryable: Valuation.new(kind: "opening_anchor"))
    first, second, third = %w[FIRSTX SECONDX THIRDX].map { |ticker| Security.create!(ticker: ticker, name: ticker) }
    [ first, second, third ].each_with_index do |security, index|
      (6.days.ago.to_date..3.days.from_now.to_date).each { |date| Security::Price.create!(security: security, date: date, price: 50 * (index + 1) + date.day) }
      create_trade(security, account: @account, qty: 10 + index, date: (5 - index).days.ago.to_date, price: 50 * (index + 1))
    end
    Balance::Materializer.new(@account, strategy: :forward).materialize_balances
    travel 1.day

    assert_scoped_run_matches_full_sync([ first, second ], third)
  end

  # A sold-out security stays in the calculator's portfolio at qty 0, so a
  # later EUR price with no rate is still kept at 1:1. Nothing is valued at
  # that price, so no balance is wrong and none is marked.
  test "a sold-out holding priced at 1:1 marks no balance" do
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    @account.entries.create!(name: "Opening", date: 5.days.ago.to_date, amount: 10_000, currency: "USD",
                             entryable: Valuation.new(kind: "opening_anchor"))
    euro = Security.create!(ticker: "EURX", name: "Euro listed")
    create_trade(euro, account: @account, qty: 10, date: 4.days.ago.to_date, price: 100)
    create_trade(euro, account: @account, qty: -10, date: 3.days.ago.to_date, price: 100)
    euro.prices.create!(date: 2.days.ago.to_date, price: 110, currency: "EUR")

    Balance::Materializer.new(@account, strategy: :forward).materialize_balances

    sold_out = @account.holdings.find_by!(security: euro, date: 2.days.ago.to_date)
    assert_equal [ 0, true ], [ sold_out.qty, sold_out.price_at_parity ], "the row is still priced at 1:1"
    assert_equal [], @account.balances.where(holdings_valued_at_parity: true).pluck(:date)
  end

  # The mark is the sync's: a later sync that converts the holding clears it.
  test "persists which balances valued a holding at 1:1, and a later sync rewrites it" do
    Holding::Materializer.any_instance.stubs(:materialize_holdings).returns([])
    balance = ->(parity) do
      Balance::BalanceData.new(
        account: @account, date: Date.current, balance: 1000, cash_balance: 1000, currency: "USD",
        start_cash_balance: 1000, start_non_cash_balance: 0, cash_inflows: 0,
        cash_outflows: 0, non_cash_inflows: 0, non_cash_outflows: 0,
        net_market_flows: 0, cash_adjustments: 0, non_cash_adjustments: 0, flows_factor: 1,
        holdings_valued_at_parity: parity
      )
    end

    Balance::ForwardCalculator.any_instance.stubs(:calculate).returns([ balance.call(true) ])
    Balance::Materializer.new(@account, strategy: :forward).materialize_balances
    assert @account.balances.find_by!(date: Date.current).holdings_valued_at_parity

    Balance::ForwardCalculator.any_instance.stubs(:calculate).returns([ balance.call(false) ])
    Balance::Materializer.new(@account, strategy: :forward).materialize_balances
    refute @account.balances.find_by!(date: Date.current).holdings_valued_at_parity
  end

  test "incremental sync preserves balances before window_start_date and purges only beyond calc_end_date" do
    # Add an opening anchor so opening_anchor_date is well in the past.
    @account.entries.create!(
      name: "Opening Balance",
      date: 10.days.ago.to_date,
      amount: 5000,
      currency: "USD",
      entryable: Valuation.new(kind: "opening_anchor")
    )

    preserved_old  = create_balance(account: @account, date: 5.days.ago.to_date, balance: 10000)
    preserved_mid  = create_balance(account: @account, date: 3.days.ago.to_date, balance: 12000)
    stale_future   = create_balance(account: @account, date: 5.days.from_now.to_date, balance: 99000)

    # Calculator returns only the window being recalculated (2.days.ago).
    recalculated = [
      Balance::BalanceData.new(
        account: @account, date: 2.days.ago.to_date, balance: 15000, cash_balance: 15000, currency: "USD",
        start_cash_balance: 12000, start_non_cash_balance: 0, cash_inflows: 3000,
        cash_outflows: 0, non_cash_inflows: 0, non_cash_outflows: 0,
        net_market_flows: 0, cash_adjustments: 0, non_cash_adjustments: 0, flows_factor: 1
      )
    ]

    Balance::ForwardCalculator.any_instance.expects(:calculate).returns(recalculated)
    Balance::ForwardCalculator.any_instance.stubs(:incremental?).returns(true)
    Holding::Materializer.any_instance.expects(:materialize_holdings).returns([]).once

    Balance::Materializer.new(@account, strategy: :forward, window_start_date: 2.days.ago.to_date).materialize_balances

    # Balances before window_start_date must be preserved.
    assert_not_nil @account.balances.find_by(id: preserved_old.id),
      "Balance at 5.days.ago should be preserved (before window_start_date)"
    assert_not_nil @account.balances.find_by(id: preserved_mid.id),
      "Balance at 3.days.ago should be preserved (before window_start_date)"

    # Balance after calc_end_date must be purged.
    assert_nil @account.balances.find_by(id: stale_future.id),
      "Balance at 5.days.from_now should be purged (after calc_end_date)"

    # Recalculated balance must be present.
    assert_not_nil @account.balances.find_by(date: 2.days.ago.to_date),
      "Recalculated balance for 2.days.ago should be persisted"
  end

  # Regression: account.balance must never surface a future-dated balance row,
  # even if one exists in the table (e.g. left behind by a race between
  # overlapping syncs). purge_stale_balances is the primary defense, but
  # update_account_info must not rely on it exclusively -- see Entry#scheduled?.
  test "update_account_info ignores future-dated balance rows even if one exists" do
    create_balance(account: @account, date: Date.current, balance: 20000)
    create_balance(account: @account, date: 3.days.from_now.to_date, balance: 99000)

    Balance::Materializer.new(@account, strategy: :forward).send(:update_account_info)

    assert_equal 20000, @account.reload.balance
  end

  # Regression: a prior full sync materializes balances for entries dated BEFORE
  # the opening anchor; a later incremental sync (window after the anchor) must
  # preserve them. The purge lower bound uses calculation_start_date — the same
  # bound the calculator uses — not opening_anchor_date.
  test "incremental sync preserves balances dated before the opening anchor" do
    # Opening anchor at 5.days.ago, but a reconciliation backfilled earlier.
    @account.entries.create!(
      name: "Opening Balance", date: 5.days.ago.to_date, amount: 5000,
      currency: "USD", entryable: Valuation.new(kind: "opening_anchor")
    )
    @account.entries.create!(
      name: "Backfilled reconciliation", date: 8.days.ago.to_date, amount: 3000,
      currency: "USD", entryable: Valuation.new(kind: "reconciliation")
    )

    # Pre-anchor balance materialized by a prior full sync.
    pre_anchor    = create_balance(account: @account, date: 8.days.ago.to_date, balance: 3000)
    preserved_mid = create_balance(account: @account, date: 6.days.ago.to_date, balance: 4000)

    recalculated = [
      Balance::BalanceData.new(
        account: @account,
        date: 2.days.ago.to_date, balance: 15000, cash_balance: 15000, currency: "USD",
        start_cash_balance: 12000, start_non_cash_balance: 0,
        cash_inflows: 3000, cash_outflows: 0, non_cash_inflows: 0, non_cash_outflows: 0,
        net_market_flows: 0, cash_adjustments: 0, non_cash_adjustments: 0, flows_factor: 1
      )
    ]

    Balance::ForwardCalculator.any_instance.expects(:calculate).returns(recalculated)
    Balance::ForwardCalculator.any_instance.stubs(:incremental?).returns(true)
    Holding::Materializer.any_instance.expects(:materialize_holdings).returns([]).once

    Balance::Materializer.new(@account, strategy: :forward, window_start_date: 2.days.ago.to_date).materialize_balances

    assert_not_nil @account.balances.find_by(id: pre_anchor.id),
      "Balance before the opening anchor must be preserved during incremental purge"
    assert_not_nil @account.balances.find_by(id: preserved_mid.id),
      "Balance between anchor and window must be preserved"
  end

  test "falls back to full recalculation when window_start_date is given but no prior balance exists" do
    @account.entries.create!(
      name: "Opening Balance",
      date: 5.days.ago.to_date,
      amount: 20000,
      currency: "USD",
      entryable: Valuation.new(kind: "opening_anchor")
    )
    @account.entries.create!(
      name: "Test transaction",
      date: 3.days.ago.to_date,
      amount: -1000,
      currency: "USD",
      entryable: Transaction.new
    )

    # A stale pre-window balance with a wrong value.
    # In successful incremental mode this would be preserved as-is;
    # in fallback (no prior balance) the full recalc must overwrite it.
    wrong_pre_window = create_balance(account: @account, date: 4.days.ago.to_date, balance: 99999)

    # A stale balance before opening_anchor_date — must be purged in both modes.
    stale_before_anchor = create_balance(account: @account, date: 8.days.ago.to_date, balance: 99999)

    Holding::Materializer.any_instance.stubs(:materialize_holdings).returns([])

    # No prior balance exists for window_start_date - 1 (3.days.ago) → calculator falls back to full recalc.
    Balance::Materializer.new(@account, strategy: :forward, window_start_date: 2.days.ago.to_date).materialize_balances

    # After fallback the pre-window balance must be recalculated with the correct value, not preserved.
    recalculated = @account.balances.find_by(date: wrong_pre_window.date)
    assert_not_nil recalculated, "Balance at 4.days.ago should exist after full recalculation"
    assert_equal 20000, recalculated.balance, "Balance should reflect full recalculation, not the stale value (99999)"

    # Stale balance before opening_anchor_date should be purged.
    assert_nil @account.balances.find_by(id: stale_before_anchor.id),
      "Balance before opening_anchor_date should be purged"
  end

  test "purges stale balances outside calculated range" do
    # Create existing balances that will be stale
    stale_old = create_balance(account: @account, date: 5.days.ago.to_date, balance: 5000)
    stale_future = create_balance(account: @account, date: 2.days.from_now.to_date, balance: 15000)

    # Calculator will return balances for only these dates
    expected_balances = [
      Balance::BalanceData.new(
        account: @account, date: 2.days.ago.to_date, balance: 10000, cash_balance: 10000, currency: "USD",
        start_cash_balance: 10000, start_non_cash_balance: 0, cash_inflows: 0,
        cash_outflows: 0, non_cash_inflows: 0, non_cash_outflows: 0,
        net_market_flows: 0, cash_adjustments: 0, non_cash_adjustments: 0, flows_factor: 1
      ),
      Balance::BalanceData.new(
        account: @account, date: 1.day.ago.to_date, balance: 1000, cash_balance: 1000, currency: "USD",
        start_cash_balance: 10000, start_non_cash_balance: 0, cash_inflows: 0,
        cash_outflows: 9000, non_cash_inflows: 0, non_cash_outflows: 0,
        net_market_flows: 0, cash_adjustments: 0, non_cash_adjustments: 0, flows_factor: 1
      ),
      Balance::BalanceData.new(
        account: @account, date: Date.current, balance: 1000, cash_balance: 1000, currency: "USD",
        start_cash_balance: 1000, start_non_cash_balance: 0, cash_inflows: 0,
        cash_outflows: 0, non_cash_inflows: 0, non_cash_outflows: 0,
        net_market_flows: 0, cash_adjustments: 0, non_cash_adjustments: 0, flows_factor: 1
      )
    ]

    Balance::ForwardCalculator.any_instance.expects(:calculate).returns(expected_balances)
    Holding::Materializer.any_instance.expects(:materialize_holdings).returns([]).once

    # Should end up with 3 balances (stale ones deleted, new ones created)
    assert_difference "@account.balances.count", 1 do
      Balance::Materializer.new(@account, strategy: :forward).materialize_balances
    end

    # Verify stale balances were deleted
    assert_nil @account.balances.find_by(id: stale_old.id)
    assert_nil @account.balances.find_by(id: stale_future.id)

    # Verify expected balances were persisted
    assert_balance_fields_persisted(expected_balances)
  end

  test "reverse materialization persists opening boundary adjustment" do
    account = families(:empty).accounts.create!(
      name: "Linked Depository",
      balance: 1000,
      cash_balance: 1000,
      currency: "USD",
      accountable: Depository.new
    )
    opening_date = Date.new(2024, 1, 1)
    boundary_date = opening_date + 1.day
    transaction_date = opening_date + 2.days
    current_anchor_date = opening_date + 3.days

    account.entries.create!(
      name: "Current Balance",
      date: current_anchor_date,
      amount: 1000,
      currency: "USD",
      entryable: Valuation.new(kind: "current_anchor")
    )
    account.entries.create!(
      name: "Transaction",
      date: transaction_date,
      amount: 200,
      currency: "USD",
      entryable: Transaction.new
    )
    account.entries.create!(
      name: "Opening Balance",
      date: opening_date,
      amount: 1000,
      currency: "USD",
      entryable: Valuation.new(kind: "opening_anchor")
    )

    Holding::Materializer.any_instance.expects(:materialize_holdings).returns([]).once

    Balance::Materializer.new(account, strategy: :reverse).materialize_balances

    opening_balance = account.balances.find_by!(date: opening_date)
    boundary_balance = account.balances.find_by!(date: boundary_date)
    transaction_balance = account.balances.find_by!(date: transaction_date)

    assert_equal 1000, opening_balance.end_balance
    assert_equal 1000, boundary_balance.start_balance
    assert_equal 1200, boundary_balance.end_balance
    assert_equal 200, boundary_balance.cash_adjustments
    assert_equal 0, boundary_balance.cash_inflows
    assert_equal 0, boundary_balance.cash_outflows
    assert_equal 1200, transaction_balance.start_balance
    assert_equal 1000, transaction_balance.end_balance
  end


  # A linked account whose provider sends balances but no positions (SimpleFIN,
  # LunchFlow and similar) had no holdings at all: the reverse holdings
  # calculator needs a provider snapshot, so recorded trades never became
  # positions and the whole balance showed as cash (#4302).
  test "a linked account with trades and no provider snapshot materializes positions from trades" do
    account, security = linked_account_with_trade

    Balance::Materializer.new(account, strategy: :reverse).materialize_balances

    account.reload
    holding = account.current_holdings.find_by(security: security)
    assert_not_nil holding, "the trade should produce a position"
    assert_equal 2, holding.qty
    # Cash is what the holdings leave of the provider's balance on its anchor
    # date (yesterday, price 200), the newest balance row.
    assert_equal 10_000 - 2 * 200, account.cash_balance
    assert_equal 10_000 - 2 * 200, account.balances.order(date: :desc).first.end_cash_balance
    # The provider's balance stays the total. A forward run would recompute it
    # from today's price, which moved after the anchor.
    assert_equal 10_000, account.balance
  end

  test "a linked account with a provider snapshot keeps the provider's holdings and cash" do
    account, security = linked_account_with_trade
    account.update_columns(cash_balance: 3_000)
    account.holdings.create!(
      security: security, date: Date.current, qty: 5, price: 210, amount: 1_050, currency: "USD",
      account_provider: account.account_providers.first
    )

    Balance::Materializer.new(account, strategy: :reverse).materialize_balances

    account.reload
    assert_equal 5, account.current_holdings.find_by(security: security).qty
    assert_equal 3_000, account.cash_balance
  end

  test "a linked account with no provider snapshot and no trades gets no holdings and no cash write" do
    account = linked_investment_account
    # A provider figure that differs from the balance, so a write would show.
    account.update_columns(cash_balance: 7_000)
    create_valuation(account: account, amount: 10_000, date: 1.day.ago.to_date, kind: "current_anchor")

    Balance::Materializer.new(account, strategy: :reverse).materialize_balances

    account.reload
    assert_empty account.holdings
    assert_equal 7_000, account.cash_balance
  end

  test "a provider snapshot arriving after trade-derived positions replaces them without double counting" do
    account, security = linked_account_with_trade
    Balance::Materializer.new(account, strategy: :reverse).materialize_balances
    account.reload.update_columns(cash_balance: 4_000)

    # As the provider import does: it writes onto today's row for the security.
    account.holdings.find_or_initialize_by(security: security, date: Date.current, currency: "USD").update!(
      qty: 3, price: 210, amount: 630, account_provider: account.account_providers.first
    )
    Balance::Materializer.new(account, strategy: :reverse).materialize_balances

    account.reload
    rows = account.current_holdings.where(security: security).to_a
    assert_equal [ 3 ], rows.map(&:qty)
    assert_equal 4_000, account.cash_balance
  end

  test "the trade fallback purges a leftover calculated row for a security with no trades" do
    account, _security = linked_account_with_trade
    stale = Security.create!(ticker: "STALEX", name: "Stale")
    account.holdings.create!(security: stale, date: 3.days.ago.to_date, qty: 0, price: 10, amount: 0, currency: "USD")

    Balance::Materializer.new(account, strategy: :reverse).materialize_balances

    assert_not account.holdings.exists?(security: stale)
  end

  # Removing the last trade leaves the fallback with nothing to build: its
  # purge clears the derived position, so cash goes back to the provider's
  # whole balance rather than staying at the trade-adjusted figure.
  test "removing the last trade clears the derived position and resets cash to the provider's balance" do
    account, security = linked_account_with_trade
    Balance::Materializer.new(account, strategy: :reverse).materialize_balances
    assert_equal 10_000 - 2 * 200, account.reload.cash_balance

    account.trades.each { |trade| trade.entry.destroy! }
    Balance::Materializer.new(account, strategy: :reverse).materialize_balances

    account.reload
    assert_nil account.current_holdings.find_by(security: security)
    assert_equal 10_000, account.cash_balance
    assert_equal 10_000, account.balance
  end

  # A position closed after the provider's anchor leaves a zero latest row,
  # which current_holdings does not count, while cash was still written from
  # the anchor day's open position. Removing the trades must still give the
  # provider's whole balance back as cash.
  test "removing the trades of a closed position resets cash to the provider's balance" do
    account, security = linked_account_with_trade
    create_trade(security, account: account, qty: -2, date: Date.current, price: 210)
    Balance::Materializer.new(account, strategy: :reverse).materialize_balances
    assert_nil account.reload.current_holdings.find_by(security: security), "the position is closed"
    assert_not_equal 10_000, account.cash_balance, "the fallback wrote a trade-adjusted cash figure"

    account.trades.each { |trade| trade.entry.destroy! }
    Balance::Materializer.new(account, strategy: :reverse).materialize_balances

    account.reload
    assert_empty account.holdings.where(account_provider_id: nil)
    assert_equal 10_000, account.cash_balance
  end

  # A provider's trade history can start after a position was opened (Plaid
  # sends at most two years), so a sell can arrive without its buy. Built from
  # zero that is a negative position, and cash above the provider's total. The
  # fallback stands aside and the account reads as it did without it.
  test "a sell without its buy leaves the account as it was, with no negative position" do
    account = linked_investment_account
    security = Security.create!(ticker: "SOLDX", name: "Sold")
    (5.days.ago.to_date..Date.current).each { |date| Security::Price.create!(security: security, date: date, price: 200) }
    create_trade(security, account: account, qty: -2, date: 3.days.ago.to_date, price: 200)
    create_valuation(account: account, amount: 10_000, date: 1.day.ago.to_date, kind: "current_anchor")

    Balance::Materializer.new(account, strategy: :reverse).materialize_balances

    account.reload
    assert_not account.holdings.where("qty < 0").exists?, "no negative position is stored"
    assert_equal 10_000, account.cash_balance
  end

  # A sell before a later buy goes negative in between even when the latest
  # quantity is positive. That history is incomplete too, so the fallback does
  # not show the one share left: the account reads as it did without it.
  test "a sell before a later buy leaves the account as it was" do
    account = linked_investment_account
    security = Security.create!(ticker: "DIPX", name: "Dip")
    (6.days.ago.to_date..Date.current).each { |date| Security::Price.create!(security: security, date: date, price: 200) }
    create_trade(security, account: account, qty: -2, date: 5.days.ago.to_date, price: 200)
    create_trade(security, account: account, qty: 3, date: 3.days.ago.to_date, price: 200)
    create_valuation(account: account, amount: 10_000, date: 1.day.ago.to_date, kind: "current_anchor")

    Balance::Materializer.new(account, strategy: :reverse).materialize_balances

    account.reload
    assert_nil account.current_holdings.find_by(security: security), "the fallback would show one share"
    assert_equal 10_000, account.cash_balance
  end

  # An account the fallback already built can later receive a sell from before
  # its first buy. The fallback then stands aside, so the position it built and
  # the cash it wrote go too, rather than the reverse path reading that
  # position back as the account's snapshot.
  test "trade history that becomes incomplete clears the derived position and its cash" do
    account, security = linked_account_with_trade
    Balance::Materializer.new(account, strategy: :reverse).materialize_balances
    assert_equal 2, account.reload.current_holdings.find_by!(security: security).qty
    assert_equal 10_000 - 2 * 200, account.cash_balance

    create_trade(security, account: account, qty: -5, date: 5.days.ago.to_date, price: 200)
    Balance::Materializer.new(account, strategy: :reverse).materialize_balances

    account.reload
    assert_nil account.current_holdings.find_by(security: security)
    assert_not account.holdings.where("qty < 0").exists?
    assert_equal 10_000, account.cash_balance
  end

  # Where the fallback stands aside, the reverse path writes rows of its own,
  # ending at zero today. They are not a derived position, so later syncs keep
  # the provider's cash rather than resetting it to the balance.
  test "an account the fallback stands aside for keeps the provider's cash across syncs" do
    account = linked_investment_account
    account.update_columns(cash_balance: 7_000)
    security = Security.create!(ticker: "KEEPX", name: "Keep")
    (5.days.ago.to_date..Date.current).each { |date| Security::Price.create!(security: security, date: date, price: 200) }
    create_trade(security, account: account, qty: -2, date: 3.days.ago.to_date, price: 200)
    create_valuation(account: account, amount: 10_000, date: 1.day.ago.to_date, kind: "current_anchor")

    2.times { Balance::Materializer.new(account, strategy: :reverse).materialize_balances }

    assert account.holdings.where(account_provider_id: nil).exists?, "the reverse path wrote its own rows"
    assert_equal 7_000, account.reload.cash_balance
  end

  # The guard reads the position the trades actually build. Summing trade
  # quantities would call this one negative (2 - 3), but the 2:1 split between
  # them leaves one share.
  test "a position a split carries through a larger sell still builds from trades" do
    account = linked_investment_account
    security = Security.create!(ticker: "SPLTX", name: "Split")
    (5.days.ago.to_date..Date.current).each { |date| Security::Price.create!(security: security, date: date, price: 100) }
    create_trade(security, account: account, qty: 2, date: 5.days.ago.to_date, price: 200)
    security.splits.create!(ex_date: 3.days.ago.to_date, numerator: 2, denominator: 1, source: "manual")
    create_trade(security, account: account, qty: -3, date: 2.days.ago.to_date, price: 100)
    create_valuation(account: account, amount: 10_000, date: 1.day.ago.to_date, kind: "current_anchor")

    Balance::Materializer.new(account, strategy: :reverse).materialize_balances

    assert_equal 1, account.reload.current_holdings.find_by!(security: security).qty
  end

  # A cost basis the user set on a trade-built position is theirs, not the
  # fallback's. The fallback standing aside must not lose the lock, but trades
  # entered after it still carry their own cost, even when backdated.
  test "a locked cost basis survives the trade fallback and blends later-entered trades" do
    # Keep the later entry timestamp on the same holding date, even near midnight.
    travel_to Time.zone.local(2026, 12, 7, 12)
    account, security = linked_account_with_trade
    Security::Price.create!(security: security, date: 6.days.ago.to_date, price: 200)
    Balance::Materializer.new(account, strategy: :reverse).materialize_balances
    account.reload.current_holdings.find_by!(security: security).set_manual_cost_basis!(150)
    locked_at = Time.current
    travel 1.second

    create_trade(security, account: account, qty: -5, date: 5.days.ago.to_date, price: 200)
    Balance::Materializer.new(account, strategy: :reverse).materialize_balances
    assert_nil account.reload.current_holdings.find_by(security: security), "the fallback stands aside"

    create_trade(security, account: account, qty: 5, date: 6.days.ago.to_date, price: 200)
    Balance::Materializer.new(account, strategy: :reverse).materialize_balances

    holding = account.reload.current_holdings.find_by(security: security)
    assert_equal 2, holding&.qty, "the fallback builds the position again"
    assert holding.cost_basis_locked?, "the lock survives"
    # The later-entered buy contributes 5 units at 200 alongside the 2 units
    # locked at 150. The sale relieves both proportionally, keeping the blend.
    expected_basis = ((BigDecimal("150") * 2 + BigDecimal("200") * 5) / 7).round(4)
    assert_equal expected_basis, holding.cost_basis
    assert_equal 150, holding.cost_basis_locked_unit_cost
    assert_equal 2, holding.cost_basis_locked_qty
    assert_equal locked_at, holding.cost_basis_locked_at
    assert_not holding.cost_basis_carried?
    assert_equal "manual", holding.cost_basis_source
  end

  # One security whose history starts with a sell says nothing about another
  # whose history is complete.
  test "a security with incomplete trade history does not stop another building from trades" do
    account, security = linked_account_with_trade
    sold = Security.create!(ticker: "SOLDX", name: "Sold")
    (5.days.ago.to_date..Date.current).each { |date| Security::Price.create!(security: sold, date: date, price: 50) }
    create_trade(sold, account: account, qty: -4, date: 3.days.ago.to_date, price: 50)

    Balance::Materializer.new(account, strategy: :reverse).materialize_balances

    account.reload
    assert_equal 2, account.current_holdings.find_by(security: security)&.qty, "the complete security keeps its position"
    assert_nil account.current_holdings.find_by(security: sold)
    assert_not account.holdings.where("qty < 0").exists?
    assert_equal 10_000 - 2 * 200, account.cash_balance
    assert_equal 10_000, account.balance
  end

  # A run scoped to one security clears only that security's derived rows when
  # the fallback stands aside; the others wait for their own run.
  test "a scoped run that stands the fallback aside clears only its own securities" do
    account, security = linked_account_with_trade
    other = Security.create!(ticker: "OTHS", name: "Other")
    (5.days.ago.to_date..Date.current).each { |date| Security::Price.create!(security: other, date: date, price: 50) }
    create_trade(other, account: account, qty: 4, date: 4.days.ago.to_date, price: 50)
    Balance::Materializer.new(account, strategy: :reverse).materialize_balances
    assert account.reload.holdings.where(security: other, account_provider_id: nil).exists?, "precondition: a derived row for the other"

    create_trade(security, account: account, qty: -10, date: 5.days.ago.to_date, price: 200)
    create_trade(other, account: account, qty: -10, date: 5.days.ago.to_date, price: 50)
    Balance::Materializer.new(account, strategy: :reverse, security_ids: [ security.id ]).materialize_balances

    assert account.reload.holdings.where(security: other, account_provider_id: nil).exists?, "the other security's rows were cleared by a run not scoped to it"
  end

  # A security that becomes incomplete drops its trade-built position while
  # the complete one keeps its own, and cash no longer counts the dropped one.
  test "a security that becomes incomplete clears only its own derived position" do
    account, security = linked_account_with_trade
    other = Security.create!(ticker: "OTHX", name: "Other")
    (5.days.ago.to_date..Date.current).each { |date| Security::Price.create!(security: other, date: date, price: 50) }
    create_trade(other, account: account, qty: 4, date: 4.days.ago.to_date, price: 50)
    Balance::Materializer.new(account, strategy: :reverse).materialize_balances
    assert_equal 4, account.reload.current_holdings.find_by!(security: other).qty
    assert_equal 10_000 - 2 * 200 - 4 * 50, account.cash_balance

    create_trade(other, account: account, qty: -10, date: 5.days.ago.to_date, price: 50)
    Balance::Materializer.new(account, strategy: :reverse).materialize_balances

    account.reload
    assert_nil account.current_holdings.find_by(security: other)
    assert_equal 2, account.current_holdings.find_by(security: security)&.qty
    assert_equal 10_000 - 2 * 200, account.cash_balance
  end

  test "the trade fallback runs the forward holdings calculation once" do
    account, security = linked_account_with_trade
    calculator = Holding::ForwardCalculator.new(account)
    Holding::ForwardCalculator.expects(:new).once.returns(calculator)

    Balance::Materializer.new(account, strategy: :reverse).materialize_balances

    assert_equal 2, account.reload.current_holdings.find_by!(security: security).qty
  end

  test "a single-security rematerialization on the trade fallback runs the forward calculation once" do
    account, security = linked_account_with_trade
    Balance::Materializer.new(account, strategy: :reverse).materialize_balances
    calculator = Holding::ForwardCalculator.new(account)
    Holding::ForwardCalculator.expects(:new).once.returns(calculator)

    Balance::Materializer.new(account, strategy: :reverse, security_ids: [ security.id ]).materialize_balances

    assert_equal 2, account.reload.current_holdings.find_by!(security: security).qty
  end

  # The holding lots read their quantities from the calculator that built the
  # holdings, so the fallback hands that calculator over with its holdings.
  test "the trade fallback stores the lots of the trades it builds from" do
    account, security = linked_account_with_trade
    assert_empty account.holding_lots.where(security: security), "precondition: no lots before the run"

    Balance::Materializer.new(account, strategy: :reverse).materialize_balances

    lots = account.reload.holding_lots.where(security: security)
    assert_equal [ 2 ], lots.map(&:qty)
    assert_equal account.trades.find_by!(security: security).entry.id, lots.first.source_entry_id
  end

  # A caller that persists part of a calculation persists that part's lots
  # only: lots of a security left out must not be written from it.
  test "pre-built holdings persist the lots of their own securities only" do
    account, security = linked_account_with_trade
    other = Security.create!(ticker: "LEFTX", name: "Left out")
    (5.days.ago.to_date..Date.current).each { |date| Security::Price.create!(security: other, date: date, price: 50) }
    create_trade(other, account: account, qty: 4, date: 4.days.ago.to_date, price: 50)
    calculator = Holding::ForwardCalculator.new(account)
    holdings = calculator.calculate
    assert calculator.lots_by_security.key?(other.id), "precondition: the calculation has lots for the left-out security"

    Holding::Materializer.new(
      account, strategy: :forward, calculated_holdings: holdings.reject { |h| h.security_id == other.id }, calculated_by: calculator
    ).materialize_holdings

    assert account.holding_lots.where(security: security).exists?
    assert_not account.holding_lots.where(security: other).exists?
  end

  # The reverse path keeps an opening lot for a position its trades do not
  # explain. Once the trades do, the position is built from them alone, so
  # that opening lot goes.
  test "a security the trade fallback takes back from the reverse path keeps no opening lot" do
    account = linked_investment_account
    security = Security.create!(ticker: "BACKX", name: "Taken back")
    (10.days.ago.to_date..Date.current).each { |date| Security::Price.create!(security: security, date: date, price: 100) }
    create_valuation(account: account, amount: 10_000, date: 1.day.ago.to_date, kind: "current_anchor")
    create_trade(security, account: account, qty: -2, date: 3.days.ago.to_date, price: 100)
    Balance::Materializer.new(account, strategy: :reverse).materialize_balances
    assert account.reload.holding_lots.opening.where(security: security).exists?, "precondition: the reverse path left an opening lot"

    create_trade(security, account: account, qty: 5, date: 8.days.ago.to_date, price: 100)
    Balance::Materializer.new(account, strategy: :reverse).materialize_balances

    lots = account.reload.holding_lots.where(security: security)
    assert_not lots.opening.exists?
    assert_equal [ 3 ], lots.derived.map(&:qty)
  end

  test "pre-built holdings without their calculator are refused" do
    account, _security = linked_account_with_trade

    assert_raises(ArgumentError) do
      Holding::Materializer.new(account, strategy: :forward, calculated_holdings: [])
    end
  end

  test "update_cash_balance ignores future-dated balance rows" do
    account, _security = linked_account_with_trade
    create_balance(account: account, date: Date.current, balance: 10_000, cash_balance: 9_600)
    create_balance(account: account, date: 3.days.from_now.to_date, balance: 99_000, cash_balance: 99_000)

    Balance::Materializer.new(account, strategy: :reverse).send(:update_cash_balance)

    assert_equal 9_600, account.reload.cash_balance
  end

  private

    def assert_balance_fields_persisted(expected_balances)
      expected_balances.each do |expected|
        persisted = @account.balances.find_by(date: expected.date)
        assert_not_nil persisted, "Balance for #{expected.date} should be persisted"

        # Check all balance component fields
        assert_equal expected.balance, persisted.balance
        assert_equal expected.cash_balance, persisted.cash_balance
        assert_equal expected.start_cash_balance, persisted.start_cash_balance
        assert_equal expected.start_non_cash_balance, persisted.start_non_cash_balance
        assert_equal expected.cash_inflows, persisted.cash_inflows
        assert_equal expected.cash_outflows, persisted.cash_outflows
        assert_equal expected.non_cash_inflows, persisted.non_cash_inflows
        assert_equal expected.non_cash_outflows, persisted.non_cash_outflows
        assert_equal expected.net_market_flows, persisted.net_market_flows
        assert_equal expected.cash_adjustments, persisted.cash_adjustments
        assert_equal expected.non_cash_adjustments, persisted.non_cash_adjustments
        assert_equal expected.flows_factor, persisted.flows_factor
      end
    end

    def linked_investment_account
      account = families(:empty).accounts.create!(
        name: "Linked brokerage", balance: 10_000, cash_balance: 10_000, currency: "USD", accountable: Investment.new
      )
      item = account.family.coinstats_items.create!(name: "CoinStats", api_key: "test-key")
      account.account_providers.create!(provider: item.coinstats_accounts.create!(name: "Provider", currency: "USD"))
      account
    end

    # Bought 2 at 200 five days ago; the price is 200 until yesterday's
    # balance anchor and 210 today.
    def linked_account_with_trade
      account = linked_investment_account
      security = Security.create!(ticker: "TRDX", name: "Traded")
      (5.days.ago.to_date..1.day.ago.to_date).each { |date| Security::Price.create!(security: security, date: date, price: 200) }
      Security::Price.create!(security: security, date: Date.current, price: 210)
      create_trade(security, account: account, qty: 2, date: 5.days.ago.to_date, price: 200)
      create_valuation(account: account, amount: 10_000, date: 1.day.ago.to_date, kind: "current_anchor")
      [ account, security ]
    end

    def euro_priced_security
      security = Security.create!(ticker: "EUROX", name: "Euro listed")
      (4.days.ago.to_date..2.days.from_now.to_date).each { |date| Security::Price.create!(security: security, date: date, price: 100, currency: "EUR") }
      create_trade(security, account: @account, qty: 10, date: 3.days.ago.to_date, price: 100)
      security
    end

    def full_sync_without_provider
      ExchangeRate.stubs(:provider).returns(nil)
      Balance::Materializer.new(@account, strategy: :forward).materialize_balances
      ExchangeRate.unstub(:provider)
    end

    # A full sync on the 10th, under fifo: the scoped security, one whose
    # prices stop two days before and resume two days after, with a split in
    # between, and one priced every day that was sold from.
    def stale_siblings
      travel_to Time.zone.local(2026, 12, 10, 12)
      @account.update!(cost_basis_method: "fifo")
      @account.entries.create!(name: "Opening", date: 12.days.ago.to_date, amount: 10_000, currency: "USD",
                               entryable: Valuation.new(kind: "opening_anchor"))
      first = Security.create!(ticker: "FIRSTX", name: "First")
      gappy = Security.create!(ticker: "GAPX", name: "Gappy")
      steady = Security.create!(ticker: "STEADYX", name: "Steady")
      (12.days.ago.to_date..4.days.from_now.to_date).each do |date|
        Security::Price.create!(security: first, date: date, price: 100)
        Security::Price.create!(security: steady, date: date, price: 40 + date.day)
        next if date.between?(1.day.ago.to_date, 1.day.from_now.to_date)

        Security::Price.create!(security: gappy, date: date, price: 100 + date.day)
      end
      Security::Split.create!(security: gappy, ex_date: 1.day.from_now.to_date, numerator: 2, denominator: 1, source: "manual")
      create_trade(first, account: @account, qty: 10, date: 10.days.ago.to_date, price: 100)
      create_trade(gappy, account: @account, qty: 10, date: 9.days.ago.to_date, price: 95)
      create_trade(gappy, account: @account, qty: -2, date: 6.days.ago.to_date, price: 105)
      create_trade(steady, account: @account, qty: 10, date: 10.days.ago.to_date, price: 40)
      create_trade(steady, account: @account, qty: 5, date: 7.days.ago.to_date, price: 45)
      create_trade(steady, account: @account, qty: -4, date: 5.days.ago.to_date, price: 50)
      [ first, gappy, steady ]
    end

    # A full sync on the 10th of two securities priced every day, each
    # bought on the 5th, the second bought again on the 7th, then the next
    # day: the second's rows stop on the 10th. Returns the 7th's purchase.
    def backdated_sibling
      travel_to Time.zone.local(2026, 12, 10, 12)
      @account.entries.create!(name: "Opening", date: 6.days.ago.to_date, amount: 10_000, currency: "USD",
                               entryable: Valuation.new(kind: "opening_anchor"))
      first = Security.create!(ticker: "FIRSTX", name: "First")
      second = Security.create!(ticker: "SECONDX", name: "Second")
      [ first, second ].each do |security|
        (6.days.ago.to_date..3.days.from_now.to_date).each { |date| Security::Price.create!(security: security, date: date, price: 90 + date.day) }
        create_trade(security, account: @account, qty: 10, date: 5.days.ago.to_date, price: 100)
      end
      bought = create_trade(second, account: @account, qty: 4, date: 3.days.ago.to_date, price: 110)
      Balance::Materializer.new(@account, strategy: :forward).materialize_balances
      travel 1.day
      [ first, second, bought ]
    end

    # A full sync on the 10th of a security priced every day and one with no
    # market prices, bought on the 7th and again on the 8th: its trades give
    # its only prices. Then the next day. Returns the scoped security, the
    # unpriced one and its two purchases.
    def unpriced_sibling
      travel_to Time.zone.local(2026, 12, 10, 12)
      @account.entries.create!(name: "Opening", date: 6.days.ago.to_date, amount: 10_000, currency: "USD",
                               entryable: Valuation.new(kind: "opening_anchor"))
      scoped = Security.create!(ticker: "FIRSTX", name: "First")
      unpriced = Security.create!(ticker: "BARE", name: "Bare")
      (6.days.ago.to_date..3.days.from_now.to_date).each { |date| Security::Price.create!(security: scoped, date: date, price: 90 + date.day) }
      create_trade(scoped, account: @account, qty: 10, date: 5.days.ago.to_date, price: 100)
      bought = [ create_trade(unpriced, account: @account, qty: 10, date: 3.days.ago.to_date, price: 100),
                 create_trade(unpriced, account: @account, qty: 5, date: 2.days.ago.to_date, price: 110) ]
      Balance::Materializer.new(@account, strategy: :forward).materialize_balances
      assert_equal 15, @account.holdings.find_by!(security: unpriced, date: Date.current).qty, "precondition: both purchases held"
      travel 1.day
      [ scoped, unpriced, bought ]
    end

    # A run scoped to `scoped`, one security or several, leaves `other`'s
    # rows and lots, and every balance, as a full sync afterwards does.
    def assert_scoped_run_matches_full_sync(scoped, other)
      Balance::Materializer.new(@account.reload, strategy: :forward, security_ids: Array(scoped).map(&:id)).materialize_balances
      after_scoped = sibling_snapshot(other)
      Balance::Materializer.new(@account.reload, strategy: :forward).materialize_balances
      after_full = sibling_snapshot(other)

      assert after_full[:holdings].any?, "precondition: the other security has rows"
      assert_equal after_full[:holdings], after_scoped[:holdings], "the other security's rows"
      assert_equal after_full[:balances], after_scoped[:balances], "the balances"
      assert_equal after_full[:lots], after_scoped[:lots], "the other security's lots"
    end

    def sibling_snapshot(security)
      {
        holdings: @account.holdings.where(security: security).order(:security_id, :date, :currency)
          .pluck(:security_id, :date, :currency, :qty, :price, :amount, :cost_basis),
        balances: @account.balances.order(:date, :currency)
          .pluck(:date, :currency, :balance, :cash_balance, :end_balance, :end_cash_balance),
        lots: @account.holding_lots.where(security: security).order(:security_id, :source_entry_id)
          .pluck(:security_id, :source_entry_id, :acquired_on, :qty, :unit_cost, :currency, :clamped)
      }
    end

    HOLDING_COLUMNS = %i[security_id date currency qty price amount cost_basis cost_basis_source price_at_parity
                         cost_basis_locked cost_basis_carried].freeze

    def holding_rows(columns = HOLDING_COLUMNS)
      @account.holdings.order(:security_id, :date, :currency).pluck(*columns).map { |row| columns.zip(row).to_h }
    end

    def lot_rows
      columns = %i[id security_id source_entry_id origin_security_id acquired_on qty unit_cost currency clamped]
      @account.holding_lots.order(:security_id, :source_entry_id).pluck(*columns).map { |row| columns.zip(row).to_h }
    end

    def disposal_rows
      columns = %i[sale_entry_id lot_source_entry_id qty unit_cost currency]
      @account.holding_lot_disposals.order(:sale_entry_id, :lot_source_entry_id).pluck(*columns)
    end

    def balance_rows
      @account.balances.order(:date, :currency)
        .pluck(:date, :balance, :cash_balance, :start_cash_balance, :start_non_cash_balance, :non_cash_inflows,
               :non_cash_outflows, :net_market_flows, :holdings_valued_at_parity)
    end

    # What a run scoped to `security` leaves, rolled back after.
    def scoped_result(security)
      scoped_result_and_writes(security).first
    end

    # The same, with each holding row's updated_at, to tell which rows it wrote.
    def scoped_result_and_writes(security)
      run_and_roll_back do
        Balance::Materializer.new(@account.reload, strategy: :forward, security_ids: [ security.id ]).materialize_balances
      end
    end

    def full_sync_result
      run_and_roll_back { Balance::Materializer.new(@account.reload, strategy: :forward).materialize_balances }.first
    end

    # What a full sync leaves after a run scoped to `security`, rolled back after.
    def full_sync_after_scoped(security)
      run_and_roll_back do
        Balance::Materializer.new(@account.reload, strategy: :forward, security_ids: [ security.id ]).materialize_balances
        Balance::Materializer.new(@account.reload, strategy: :forward).materialize_balances
      end.first
    end

    # The rows the block leaves, and when each holding row was written.
    def run_and_roll_back
      result = written = nil
      ActiveRecord::Base.transaction(requires_new: true) do
        yield
        result = { holdings: holding_rows, lots: lot_rows, disposals: disposal_rows, balances: balance_rows,
                   account: @account.reload.slice(:balance, :cash_balance) }
        written = holding_rows(%i[security_id date updated_at])
        raise ActiveRecord::Rollback
      end
      [ result, written ]
    end

    def two_priced_securities
      travel_to Time.zone.local(2026, 12, 10, 12)
      @account.entries.create!(name: "Opening", date: 4.days.ago.to_date, amount: 10_000, currency: "USD",
                               entryable: Valuation.new(kind: "opening_anchor"))
      securities = [ Security.create!(ticker: "FIRSTX", name: "First"), Security.create!(ticker: "SECONDX", name: "Second") ]
      securities.each do |security|
        (4.days.ago.to_date..2.days.from_now.to_date).each { |date| Security::Price.create!(security: security, date: date, price: 100) }
        create_trade(security, account: @account, qty: 10, date: 3.days.ago.to_date, price: 100)
      end
      securities
    end
end
