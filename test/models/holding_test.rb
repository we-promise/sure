require "test_helper"
require "ostruct"
require "bigdecimal"

class HoldingTest < ActiveSupport::TestCase
  include EntriesTestHelper, SecuritiesTestHelper

  setup do
    @account = families(:empty).accounts.create!(name: "Test Brokerage", balance: 20000, cash_balance: 0, currency: "USD", accountable: Investment.new)

    # Current day holding instances
    @amzn, @nvda = load_holdings
  end

  test "calculates portfolio weight" do
    expected_amzn_weight = 3240.0 / @account.balance * 100
    expected_nvda_weight = 3720.0 / @account.balance * 100

    assert_in_delta expected_amzn_weight, @amzn.weight, 0.001
    assert_in_delta expected_nvda_weight, @nvda.weight, 0.001
  end

  test "calculates portfolio weight after converting foreign-currency holdings" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.5)

    foreign_security = Security.create!(ticker: "ASML", name: "ASML")
    foreign_holding = @account.holdings.create!(
      security: foreign_security,
      date: Date.current,
      qty: 1,
      price: 100,
      amount: 100,
      currency: "EUR"
    )

    assert_in_delta 0.75, foreign_holding.weight, 0.001
  end

  # A missing deposit leaves the account's cash negative, so its
  # balance is below the holdings value. Weights must still stay at or below 100%.
  test "weight does not exceed 100 percent when account cash is negative" do
    @account.update!(balance: 3000, cash_balance: 3000 - (3240 + 3720))

    assert_in_delta 3240.0 / (3240 + 3720) * 100, @amzn.weight, 0.001
    assert_in_delta 3720.0 / (3240 + 3720) * 100, @nvda.weight, 0.001
  end

  test "weight sums the account holdings once per account instance" do
    holdings = @account.current_holdings.to_a

    Holding.uncached { assert_queries_count(2) { holdings.each { |holding| 3.times { holding.weight } } } }
  end

  test "weight sees holdings added before an account reload" do
    @account.update!(balance: 0)
    assert_in_delta 3240.0 / (3240 + 3720) * 100, @amzn.weight, 0.001

    @account.holdings.create!(security: Security.create!(ticker: "W1", name: "W1"), date: Date.current, qty: 1, price: 3040, amount: 3040, currency: "USD")
    @amzn.account.reload

    assert_in_delta 3240.0 / 10_000 * 100, @amzn.weight, 0.001
  end

  test "weight of a holding outside the current holdings does not exceed 100 percent" do
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 1.5)
    eur = @account.holdings.create!(security: Security.create!(ticker: "ASML", name: "ASML"), date: Date.current, qty: 1, price: 10_000, amount: 10_000, currency: "EUR")
    @account.update!(balance: 50, cash_balance: 50 - 6960)

    assert_in_delta 100, eur.weight, 0.001
  end

  test "a holding with no exchange rate does not shrink the other holdings' weights" do
    # Only a provider snapshot lists holdings in other currencies.
    provider = AccountProvider.create!(account: @account, provider: plaid_accounts(:one))
    @account.holdings.update_all(account_provider_id: provider.id)
    @account.holdings.create!(security: Security.create!(ticker: "7203", name: "Toyota"), date: Date.current, qty: 1, price: 1_000_000, amount: 1_000_000,
                              currency: "JPY", account_provider_id: provider.id)
    @account.update!(balance: 7000, cash_balance: 40)

    assert_in_delta 3240.0 / 7000 * 100, @amzn.weight, 0.001
  end

  test "calculates average cost basis" do
    create_trade(@amzn.security, account: @account, qty: 10, price: 212.00, date: 1.day.ago.to_date)
    create_trade(@amzn.security, account: @account, qty: 15, price: 216.00, date: Date.current)

    create_trade(@nvda.security, account: @account, qty: 5, price: 128.00, date: 1.day.ago.to_date)
    create_trade(@nvda.security, account: @account, qty: 30, price: 124.00, date: Date.current)

    # expected weighted averages (quantity-weighted)
    amzn_total = BigDecimal("10") * BigDecimal("212.00") + BigDecimal("15") * BigDecimal("216.00")
    amzn_qty   = BigDecimal("10") + BigDecimal("15")
    expected_amzn = amzn_total / amzn_qty

    nvda_total = BigDecimal("5") * BigDecimal("128.00") + BigDecimal("30") * BigDecimal("124.00")
    nvda_qty   = BigDecimal("5") + BigDecimal("30")
    expected_nvda = nvda_total / nvda_qty

    # At the four places `cost_basis` is stored at, as the calculators store it
    assert_equal Money.new(expected_amzn.round(4)), @amzn.avg_cost
    assert_equal Money.new(expected_nvda.round(4)), @nvda.avg_cost
  end

  test "calculates average cost basis from another currency" do
    [ 1.day.ago.to_date, Date.current ].each do |date|
      ExchangeRate.create!(from_currency: "CAD", to_currency: "USD", date: date, rate: 1)
    end

    create_trade(@amzn.security, account: @account, qty: 10, price: 212.00, date: 1.day.ago.to_date, currency: "CAD")
    create_trade(@amzn.security, account: @account, qty: 15, price: 216.00, date: Date.current, currency: "CAD")

    create_trade(@nvda.security, account: @account, qty: 5, price: 128.00, date: 1.day.ago.to_date, currency: "CAD")
    create_trade(@nvda.security, account: @account, qty: 30, price: 124.00, date: Date.current, currency: "CAD")

    # compute expected: sum(price * qty * rate) / sum(qty)
    amzn_total_usd = BigDecimal("10") * BigDecimal("212.00") * BigDecimal("1") +
                     BigDecimal("15") * BigDecimal("216.00") * BigDecimal("1")
    amzn_qty = BigDecimal("10") + BigDecimal("15")
    expected_amzn_usd = amzn_total_usd / amzn_qty

    nvda_total_usd = BigDecimal("5") * BigDecimal("128.00") * BigDecimal("1") +
                     BigDecimal("30") * BigDecimal("124.00") * BigDecimal("1")
    nvda_qty = BigDecimal("5") + BigDecimal("30")
    expected_nvda_usd = nvda_total_usd / nvda_qty

    ExchangeRate.stubs(:find_or_fetch_rate).returns(OpenStruct.new(rate: 1))
    assert_equal Money.new(expected_amzn_usd.round(4), "CAD").exchange_to("USD"), @amzn.avg_cost
    assert_equal Money.new(expected_nvda_usd.round(4), "CAD").exchange_to("USD"), @nvda.avg_cost
  end

  test "the average cost includes what the purchases cost in fees" do
    create_trade(@amzn.security, account: @account, qty: 10, price: 212.00, fee: 10, date: 1.day.ago.to_date)
    create_trade(@amzn.security, account: @account, qty: 15, price: 216.00, fee: 5, date: Date.current)

    # (10 * 212 + 10 + 15 * 216 + 5) / 25 = 5,375 / 25
    assert_equal Money.new(BigDecimal("215")), @amzn.avg_cost
  end

  # The fallback's COALESCE(rate, 1) counted a foreign purchase at 1:1 when its
  # day had no rate, stating a cost that looks measured and is not.
  test "a foreign purchase with no rate for its day makes the average cost unknown" do
    create_trade(@amzn.security, account: @account, qty: 10, price: 212.00, date: 1.day.ago.to_date, currency: "CAD")

    assert_nil @amzn.avg_cost
  end

  # `exchange_rates` no longer stores a 0, but a rate written to the trade's
  # `extra` directly still can, and the cost must not trust it either.
  test "a foreign purchase whose stored rate cannot convert makes the average cost unknown" do
    entry = create_trade(@amzn.security, account: @account, qty: 10, price: 212.00, date: 1.day.ago.to_date, currency: "CAD")
    entry.entryable.update_column(:extra, (entry.entryable.extra || {}).merge("exchange_rate" => 0))

    assert_nil @amzn.avg_cost
  end

  test "the fallback converts a purchase at the rate it carries when the table has none" do
    entry = create_trade(@amzn.security, account: @account, qty: 10, price: 212.00, date: 1.day.ago.to_date, currency: "CAD")
    entry.entryable.update!(exchange_rate: 1.25)

    # 10 * 212 CAD at the trade's own 1.25 = 2,650 USD for 10 units
    assert_equal Money.new(BigDecimal("265")), @amzn.avg_cost
  end

  # Trade#exchange_rate= stores a number, but a rate written to `extra` directly
  # stays a string, and Trade and Money#exchange_to both accept it.
  test "the fallback converts a purchase at a rate it carries as a string" do
    entry = create_trade(@amzn.security, account: @account, qty: 10, price: 212.00, date: 1.day.ago.to_date, currency: "CAD")
    entry.entryable.update_column(:extra, { "exchange_rate" => "1.25" })

    assert entry.entryable.reload.valid?
    assert_equal Money.new(BigDecimal("265")), @amzn.avg_cost
  end

  # Holding#avg_cost is Money in the holding's own currency, which a provider
  # can set to something other than the account's, so the replay converts the
  # trades into that currency rather than the account's.
  test "the fallback carries a foreign-currency holding's cost in its own currency" do
    security = create_security("ASML", prices: [ { date: Date.current, price: 120 } ])
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: 1.day.ago.to_date, rate: 1.5)
    create_trade(security, account: @account, qty: 10, price: 100, date: 1.day.ago.to_date, currency: "EUR")
    holding = @account.holdings.create!(security: security, date: Date.current, qty: 10, price: 120,
                                        amount: 1200, currency: "EUR", cost_basis: nil)

    assert_equal Money.new(BigDecimal("100"), "EUR"), holding.avg_cost
  end

  test "the fallback converts a trade in the account's currency into the holding's" do
    security = create_security("ASML", prices: [ { date: Date.current, price: 120 } ])
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: 1.day.ago.to_date, rate: 0.5)
    create_trade(security, account: @account, qty: 10, price: 150, date: 1.day.ago.to_date, currency: "USD")
    holding = @account.holdings.create!(security: security, date: Date.current, qty: 10, price: 120,
                                        amount: 1200, currency: "EUR", cost_basis: nil)

    assert_equal Money.new(BigDecimal("75"), "EUR"), holding.avg_cost
  end

  # A rate a trade carries converts into the account's currency (IBKR's
  # fx_rate_to_base), so it says nothing about a holding in another one.
  test "the fallback does not apply a trade's own rate to a holding in another currency" do
    security = create_security("ASML", prices: [ { date: Date.current, price: 120 } ])
    entry = create_trade(security, account: @account, qty: 10, price: 100, date: 1.day.ago.to_date, currency: "GBP")
    entry.entryable.update!(exchange_rate: 1.25)
    holding = @account.holdings.create!(security: security, date: Date.current, qty: 10, price: 120,
                                        amount: 1200, currency: "EUR", cost_basis: nil)

    assert_nil holding.avg_cost
  end

  test "the fallback ignores a rate string that is not a plain decimal" do
    entry = create_trade(@amzn.security, account: @account, qty: 10, price: 212.00, date: 1.day.ago.to_date, currency: "CAD")

    [ "n/a", "1e999999" ].each do |rate|
      entry.entryable.update_column(:extra, { "exchange_rate" => rate })

      # A fresh instance each time: the holding remembers its replayed cost.
      assert_nil @amzn.reload.avg_cost, rate
    end
  end

  # Trade#exchange_rate= only stores a finite Float, but a number written to
  # `extra` directly can be as long as numeric allows, and multiplying it by the
  # price would overflow numeric and fail the query. Past the 20 integer digits
  # a rate string may have, it is not used either.
  test "the fallback ignores a numeric rate too large to convert" do
    entry = create_trade(@amzn.security, account: @account, qty: 10, price: 212.00, date: 1.day.ago.to_date, currency: "CAD")

    [ 10**131071, 10**20 ].each do |rate|
      entry.entryable.update_column(:extra, { "exchange_rate" => rate })

      assert_nil @amzn.reload.avg_cost, rate.to_s.length
    end
  end

  # The bound is on size, not on the string format: a small Float rate is stored
  # with more than the 20 decimal places a rate string may have, and still counts.
  test "the fallback converts at a small numeric rate with many decimal places" do
    entry = create_trade(@amzn.security, account: @account, qty: 10, price: 212.00, date: 1.day.ago.to_date, currency: "CAD")
    entry.entryable.update!(exchange_rate: 1.2345678901234567e-05)

    # 212 CAD at 0.000012345678901234567 is 0.00261728..., 0.0026 at cost_basis's scale
    assert_equal Money.new(BigDecimal("0.0026")), @amzn.avg_cost
  end

  # The missing-rate check rides on the totals query instead of adding a round
  # trip to a path that exists to avoid N+1 queries.
  test "the fallback reads the trades and the splits in one query each" do
    create_trade(@amzn.security, account: @account, qty: 10, price: 212.00, date: 1.day.ago.to_date)
    @amzn.account

    queries = ActiveRecord::Base.uncached { capture_sql_queries { @amzn.avg_cost } }

    assert_equal 1, queries.count { |sql| sql.include?('FROM "trades"') }
    assert_equal 1, queries.count { |sql| sql.include?('FROM "security_splits"') }
  end

  # A page asks a holding for its average cost several times (the cell, the
  # trend, the statement's totals); each answer would replay the history.
  test "the fallback replays the trades once per holding instance" do
    create_trade(@amzn.security, account: @account, qty: 10, price: 212.00, date: 1.day.ago.to_date)
    @amzn.account

    queries = ActiveRecord::Base.uncached do
      capture_sql_queries { 4.times { @amzn.avg_cost } }
    end

    assert_equal 1, queries.count { |sql| sql.include?('FROM "trades"') }
    assert_equal 1, queries.count { |sql| sql.include?('FROM "security_splits"') }
  end

  test "the fallback remembers an unknown cost too" do
    transfer_in = create_trade(@amzn.security, account: @account, qty: 15, price: 212.00, date: 1.day.ago.to_date)
    transfer_in.entryable.update!(investment_activity_label: Trade::TRANSFER_LABEL)
    @amzn.account

    queries = ActiveRecord::Base.uncached do
      capture_sql_queries { 3.times { assert_nil @amzn.avg_cost } }
    end

    assert_equal 1, queries.count { |sql| sql.include?('FROM "trades"') }
  end

  test "reload forgets the remembered fallback, so a later trade counts" do
    create_trade(@amzn.security, account: @account, qty: 10, price: 100, date: 3.days.ago.to_date)
    assert_equal Money.new(BigDecimal("100")), @amzn.avg_cost

    create_trade(@amzn.security, account: @account, qty: 5, price: 250, date: 2.days.ago.to_date)

    # 10 at 100 plus 5 at 250: 2,250 for 15 units
    assert_equal Money.new(BigDecimal("150")), @amzn.reload.avg_cost
  end

  test "the remembered fallback never answers for a sale's earlier cut-off" do
    create_trade(@amzn.security, account: @account, qty: 10, price: 100, date: 3.days.ago.to_date)
    second_buy = create_trade(@amzn.security, account: @account, qty: 5, price: 250, date: 2.days.ago.to_date)

    assert_equal Money.new(BigDecimal("150")), @amzn.avg_cost
    assert_equal Money.new(BigDecimal("100")), @amzn.avg_cost_before(second_buy)

    fresh = Holding.find(@amzn.id)
    assert_equal Money.new(BigDecimal("100")), fresh.avg_cost_before(second_buy)
    assert_equal Money.new(BigDecimal("150")), fresh.avg_cost
  end

  # The fallback answers for a holding with no stored basis, so it has to give
  # the figure the holding calculators would store (#3566): the same tracker,
  # relieving sells, splitting, and releasing a transfer once the position closes.
  test "the fallback relieves a full sell, so a rebuy starts a clean basis" do
    create_trade(@amzn.security, account: @account, qty: 10, price: 100, date: 10.days.ago.to_date)
    create_trade(@amzn.security, account: @account, qty: -10, price: 150, date: 5.days.ago.to_date)
    create_trade(@amzn.security, account: @account, qty: 10, price: 200, date: 1.day.ago.to_date)

    assert_equal Money.new(BigDecimal("200")), @amzn.avg_cost
  end

  test "the fallback relieves a partial sell at the running average" do
    create_trade(@amzn.security, account: @account, qty: 10, price: 100, date: 10.days.ago.to_date)
    create_trade(@amzn.security, account: @account, qty: -5, price: 150, date: 5.days.ago.to_date)
    create_trade(@amzn.security, account: @account, qty: 5, price: 200, date: 1.day.ago.to_date)

    # 5 left at 100, plus 5 at 200: 1,500 for 10 units
    assert_equal Money.new(BigDecimal("150")), @amzn.avg_cost
  end

  test "a transfer in stops making the fallback unknown once the position is closed" do
    transfer_in = create_trade(@amzn.security, account: @account, qty: 10, price: 100, date: 10.days.ago.to_date)
    transfer_in.entryable.update!(investment_activity_label: "Transfer")
    create_trade(@amzn.security, account: @account, qty: -10, price: 150, date: 5.days.ago.to_date)

    create_trade(@amzn.security, account: @account, qty: 10, price: 200, date: 1.day.ago.to_date)
    # The 10 these trades hold, so no opening shares keep the transferred
    # units in the position (see the opening-shares tests below)
    @amzn.update!(qty: 10, amount: 2160)

    assert_equal Money.new(BigDecimal("200")), @amzn.avg_cost
  end

  test "the fallback stays unknown while transferred-in units are held" do
    transfer_in = create_trade(@amzn.security, account: @account, qty: 10, price: 100, date: 10.days.ago.to_date)
    transfer_in.entryable.update!(investment_activity_label: "Transfer")
    create_trade(@amzn.security, account: @account, qty: -5, price: 150, date: 5.days.ago.to_date)
    create_trade(@amzn.security, account: @account, qty: 10, price: 200, date: 1.day.ago.to_date)

    assert_nil @amzn.avg_cost
  end

  # A reverse-synced account can hold shares from before its first imported
  # trade. Holding 10 where the trades net to 8 leaves two opening shares, so
  # the -15 sale never empties the position and the transferred units may
  # still be among those held: Holding::ReverseCalculator stores no basis for
  # this history, and the fallback must not invent the rebuy's 150.
  test "avg_cost stays unknown while opening shares keep transferred units in the position" do
    holding = opening_shares_holding(qty: 10)

    assert_nil holding.avg_cost
  end

  # The same trades with a holding of 8: the history explains the whole
  # position, so the sale does empty it, the transfer is released and the
  # rebuy is the cost.
  test "avg_cost is known again after a real close when the history explains the whole position" do
    holding = opening_shares_holding(qty: 8)

    assert_equal Money.new(BigDecimal("150")), holding.avg_cost
  end

  # Holding 10 where the trades net to 0 leaves ten opening shares. Selling
  # five of them relieves units the book holds, as the calculators book the
  # opening position as a lot, so the rebuy joins the average rather than
  # covering a shortfall and leaving nothing priced: 200, not unknown.
  test "a sale from opening shares leaves no shortfall for the next buy" do
    security = create_security("OPNS", prices: [ { date: Date.current, price: 210 } ])
    create_trade(security, account: @account, qty: -5, price: 150, date: 5.days.ago.to_date)
    create_trade(security, account: @account, qty: 5, price: 200, date: 2.days.ago.to_date)
    holding = @account.holdings.create!(security: security, date: Date.current, qty: 10, price: 210,
                                        amount: 2100, currency: "USD", cost_basis: nil)

    batch = [ Holding.find(holding.id) ]
    Holding.preload_avg_costs(batch)

    assert_equal Money.new(BigDecimal("200")), holding.avg_cost
    assert_equal Money.new(BigDecimal("200")), batch.first.avg_cost
  end

  # The walk back to the opening position has to undo the split as well as the
  # trades: 10 bought and 5 moved in become 30 on a 2-for-1 split, and selling
  # all 30 closes the position. Subtracting the trades from the 8 held without
  # halving the 30 would leave 15 phantom opening shares that never sell, and
  # the transfer would keep the rebuy's cost unknown.
  test "avg_cost walks the opening position back through a split" do
    security = create_security("SPLT", prices: [ { date: Date.current, price: 160 } ])
    create_trade(security, account: @account, qty: 10, price: 100, date: 12.days.ago.to_date)
    transfer_in = create_trade(security, account: @account, qty: 5, price: 120, date: 9.days.ago.to_date)
    transfer_in.entryable.update!(investment_activity_label: Trade::TRANSFER_LABEL)
    security.splits.create!(ex_date: 7.days.ago.to_date, numerator: 2, denominator: 1, source: "manual")
    create_trade(security, account: @account, qty: -30, price: 65, date: 6.days.ago.to_date)
    create_trade(security, account: @account, qty: 8, price: 150, date: 3.days.ago.to_date)
    holding = @account.holdings.create!(security: security, date: Date.current, qty: 8, price: 160,
                                        amount: 1280, currency: "USD", cost_basis: nil)

    assert_equal Money.new(BigDecimal("150")), holding.avg_cost
  end

  test "an outbound transfer is relieved like a sell in the fallback" do
    create_trade(@amzn.security, account: @account, qty: 10, price: 100, date: 10.days.ago.to_date)
    transfer_out = create_trade(@amzn.security, account: @account, qty: -10, price: 100, date: 5.days.ago.to_date)
    transfer_out.entryable.update!(investment_activity_label: "Transfer")
    create_trade(@amzn.security, account: @account, qty: 10, price: 200, date: 1.day.ago.to_date)

    assert_equal Money.new(BigDecimal("200")), @amzn.avg_cost
  end

  test "the fallback applies a stock split at the open of its ex-date" do
    create_trade(@amzn.security, account: @account, qty: 10, price: 100, date: 10.days.ago.to_date)
    @amzn.security.splits.create!(ex_date: 5.days.ago.to_date, numerator: 2, denominator: 1, source: "manual")
    create_trade(@amzn.security, account: @account, qty: 10, price: 60, date: 5.days.ago.to_date)

    # 1,000 for 20 post-split units, plus 600 for 10: 1,600 for 30, at the
    # four places `cost_basis` is stored at
    assert_equal Money.new(BigDecimal("53.3333")), @amzn.avg_cost
  end

  test "a buy with no rate stops making the fallback unknown once the position is closed" do
    create_trade(@amzn.security, account: @account, qty: 10, price: 100, date: 10.days.ago.to_date, currency: "CAD")
    create_trade(@amzn.security, account: @account, qty: -10, price: 150, date: 5.days.ago.to_date)
    create_trade(@amzn.security, account: @account, qty: 10, price: 200, date: 1.day.ago.to_date)

    assert_equal Money.new(BigDecimal("200")), @amzn.avg_cost
  end

  test "the fallback agrees with the forward calculator" do
    account = families(:empty).accounts.create!(name: "Parity Brokerage", balance: 0, cash_balance: 0, currency: "USD", accountable: Investment.new)
    security = create_security("PRTY", prices: (0..12).map { |days| { date: days.days.ago.to_date, price: 120 } })

    create_trade(security, account: account, qty: 10, price: 100, fee: 10, date: 12.days.ago.to_date)
    create_trade(security, account: account, qty: -4, price: 130, date: 10.days.ago.to_date)
    transfer_in = create_trade(security, account: account, qty: 3, price: 90, date: 9.days.ago.to_date)
    transfer_in.entryable.update!(investment_activity_label: "Transfer")
    create_trade(security, account: account, qty: -9, price: 140, date: 8.days.ago.to_date)
    create_trade(security, account: account, qty: 8, price: 110, fee: 4, date: 7.days.ago.to_date)
    security.splits.create!(ex_date: 6.days.ago.to_date, numerator: 3, denominator: 2, source: "manual")
    transfer_out = create_trade(security, account: account, qty: -3, price: 75, date: 5.days.ago.to_date)
    transfer_out.entryable.update!(investment_activity_label: "Transfer")
    create_trade(security, account: account, qty: 6, price: 80, date: 3.days.ago.to_date)

    Holding::Materializer.new(account, strategy: :forward).materialize_holdings
    holdings = account.holdings.where(security: security).where("date >= ?", 7.days.ago.to_date).order(:date).to_a

    assert holdings.all? { |holding| holding.cost_basis.present? }, "every compared day needs a calculated basis"
    holdings.each do |holding|
      assert_equal holding.cost_basis, holding.send(:calculate_avg_cost)&.amount, holding.date.to_s
    end
  end

  # The two paths convert differently: the fallback joins the rate stored for
  # the trade's exact date, the calculators go through Money#exchange_to. With
  # a rate on every trade date those must give the same figure.
  test "the fallback agrees with the forward calculator for trades in another currency" do
    account = families(:empty).accounts.create!(name: "FX Parity Brokerage", balance: 0, cash_balance: 0, currency: "USD", accountable: Investment.new)
    security = create_security("FXPT", prices: (0..12).map { |days| { date: days.days.ago.to_date, price: 120 } })

    { 12 => 0.70, 10 => 0.72, 8 => 0.75, 5 => 0.74, 3 => 0.73, 2 => 0.71 }.each do |days, rate|
      ExchangeRate.create!(from_currency: "CAD", to_currency: "USD", date: days.days.ago.to_date, rate: rate)
    end

    create_trade(security, account: account, qty: 10, price: 100, fee: 10, currency: "CAD", date: 12.days.ago.to_date)
    create_trade(security, account: account, qty: -4, price: 130, currency: "CAD", date: 10.days.ago.to_date)
    create_trade(security, account: account, qty: 6, price: 110, fee: 4, currency: "CAD", date: 8.days.ago.to_date)
    security.splits.create!(ex_date: 6.days.ago.to_date, numerator: 3, denominator: 2, source: "manual")
    # A rate the trade carries itself comes before the table's 0.74
    own_rate = create_trade(security, account: account, qty: 4, price: 90, currency: "CAD", date: 5.days.ago.to_date)
    own_rate.entryable.update!(exchange_rate: 0.8)
    create_trade(security, account: account, qty: 3, price: 85, date: 4.days.ago.to_date)
    create_trade(security, account: account, qty: -10, price: 140, currency: "CAD", date: 3.days.ago.to_date)
    create_trade(security, account: account, qty: 5, price: 100, fee: 5, currency: "CAD", date: 2.days.ago.to_date)

    Holding::Materializer.new(account, strategy: :forward).materialize_holdings
    holdings = account.holdings.where(security: security).order(:date).to_a

    assert_equal 13, holdings.size
    # (100 + 10 / 10) CAD at 0.70: the first day's basis is converted in USD
    assert_equal BigDecimal("70.7"), holdings.first.cost_basis
    assert holdings.all? { |holding| holding.cost_basis.present? }, "every compared day needs a calculated basis"
    holdings.each do |holding|
      assert_equal holding.cost_basis, holding.send(:calculate_avg_cost)&.amount, holding.date.to_s
    end
  end

  # Known divergence, out of scope here (we-promise/sure#2012): with no rate
  # stored for a foreign trade's own date, Money#exchange_to falls back to the
  # nearest earlier rate, so the calculator stores a basis, while the fallback's
  # exact-date join finds no rate and reports the cost as unknown. This pins
  # both answers so a change to either path shows up here.
  test "the fallback reports unknown where the calculator uses an earlier rate (#2012)" do
    account = families(:empty).accounts.create!(name: "FX Gap Brokerage", balance: 0, cash_balance: 0, currency: "USD", accountable: Investment.new)
    security = create_security("FXGP", prices: (0..5).map { |days| { date: days.days.ago.to_date, price: 120 } })

    ExchangeRate.create!(from_currency: "CAD", to_currency: "USD", date: 5.days.ago.to_date, rate: 0.70)
    create_trade(security, account: account, qty: 10, price: 100, currency: "CAD", date: 3.days.ago.to_date)

    Holding::Materializer.new(account, strategy: :forward).materialize_holdings
    holding = account.holdings.find_by!(security: security, date: 3.days.ago.to_date)

    assert_equal BigDecimal("70"), holding.cost_basis
    assert_nil holding.send(:calculate_avg_cost)
  end

  # Each case pins the figure #avg_cost gives on its own, then checks the batch
  # hands the holding that same figure and that reading it afterwards runs no
  # query, so the answer is the preload's and not the per-holding fallback's.
  test "the batched average cost matches the per-holding one" do
    sweep = create_security("SWP", prices: [ { date: Date.current, price: 10 } ])
    plain = create_security("PLN", prices: [ { date: Date.current, price: 10 } ])
    unrated = create_security("CADX", prices: [ { date: Date.current, price: 10 } ])
    sweep_holding = create_holding(sweep, Date.current, 5)
    plain_holding = create_holding(plain, Date.current, 5)
    unrated_holding = create_holding(unrated, Date.current, 5)

    # fee: (10 * 212 + 10 + 15 * 216 + 5) / 25
    create_trade(@amzn.security, account: @account, qty: 10, price: 212.00, fee: 10, date: 1.day.ago.to_date)
    create_trade(@amzn.security, account: @account, qty: 15, price: 216.00, fee: 5, date: Date.current)
    # a foreign purchase converted at the rate it carries: 10 * 128 CAD at 1.25
    create_trade(@nvda.security, account: @account, qty: 10, price: 128.00, date: 1.day.ago.to_date, currency: "CAD")
      .entryable.update!(exchange_rate: 1.25)
    # a foreign purchase with no rate anywhere
    create_trade(unrated, account: @account, qty: 5, price: 10, date: Date.current, currency: "CAD")
    # a sweep is an internal movement, so the position has no knowable cost
    create_trade(sweep, account: @account, qty: 5, price: 10, date: Date.current)
      .entryable.update!(investment_activity_label: "Sweep In")
    create_trade(plain, account: @account, qty: 5, price: 8, date: Date.current)
    # neither a sale nor a trade dated after the holding enters the average
    create_trade(@amzn.security, account: @account, qty: -5, price: 300.00, date: Date.current)
    create_trade(plain, account: @account, qty: 5, price: 999, date: 1.day.from_now.to_date)

    # a second account in another currency: its USD purchase converts into EUR
    # at the exchange-rate table's rate, 4 * 10 USD at 0.9
    euro_account = families(:empty).accounts.create!(name: "Euro Brokerage", balance: 0, cash_balance: 0, currency: "EUR", accountable: Investment.new)
    euro_security = create_security("EURB", prices: [ { date: Date.current, price: 10 } ])
    euro_holding = euro_account.holdings.create!(date: Date.current, security: euro_security, qty: 4, price: 9, amount: 36, currency: "EUR")
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: Date.current, rate: 0.9)
    create_trade(euro_security, account: euro_account, qty: 4, price: 10, date: Date.current, currency: "USD")

    expected = {
      @amzn => Money.new(BigDecimal("215")),
      @nvda => Money.new(BigDecimal("160")),
      unrated_holding => nil,
      sweep_holding => nil,
      plain_holding => Money.new(BigDecimal("8")),
      euro_holding => Money.new(BigDecimal("9"), "EUR")
    }
    expected.each { |holding, value| assert_cost value, Holding.find(holding.id).avg_cost, holding.ticker }

    batch = Holding.where(id: expected.keys.map(&:id)).includes(:security).to_a
    Holding.preload_avg_costs(batch)

    batch.each do |holding|
      original = expected.keys.find { |h| h.id == holding.id }
      # uncached: the per-holding reads above put the fallback's SQL in the
      # query cache, which capture_sql_queries does not count.
      queries = Holding.uncached { capture_sql_queries { assert_cost expected[original], holding.avg_cost, holding.ticker } }
      assert_empty queries, "#{holding.ticker} read its cost after the preload"
    end
  end

  # The batch replays the trades as #avg_cost does, so a position that was
  # closed and reopened starts its basis again, a split rescales it, and a
  # tiny unit cost survives rounding. The expected column pins #avg_cost
  # itself, so a rule dropped from both paths still fails.
  test "the batch replays each holding's trades as its own fallback does" do
    reopened = create_security("REOP", prices: [ { date: Date.current, price: 250 } ])
    create_trade(reopened, account: @account, qty: 10, price: 100, date: 6.days.ago.to_date)
    create_trade(reopened, account: @account, qty: -10, price: 150, date: 4.days.ago.to_date)
    create_trade(reopened, account: @account, qty: 10, price: 200, date: 2.days.ago.to_date)

    split = create_security("SPLT", prices: [ { date: Date.current, price: 60 } ])
    create_trade(split, account: @account, qty: 10, price: 100, date: 6.days.ago.to_date)
    split.splits.create!(ex_date: 3.days.ago.to_date, numerator: 2, denominator: 1, source: "manual")

    tiny = create_security("TINY", prices: [ { date: Date.current, price: 0.00002 } ])
    create_trade(tiny, account: @account, qty: 10_000_000, price: 0.00001, date: 2.days.ago.to_date)

    cases = {
      reopened: [ create_holding(reopened, Date.current, 10), BigDecimal("200") ],
      split: [ create_holding(split, Date.current, 20), BigDecimal("50") ],
      tiny: [ create_holding(tiny, Date.current, 10_000_000), BigDecimal("0.00001") ]
    }

    own = cases.transform_values { |(holding, _)| Holding.find(holding.id).avg_cost&.amount }
    batch = Holding.where(id: cases.values.map { |(holding, _)| holding.id }).to_a
    Holding.preload_avg_costs(batch)
    batched = cases.transform_values { |(holding, _)| batch.find { |h| h.id == holding.id }.avg_cost&.amount }

    assert_equal cases.transform_values(&:last), own, "#avg_cost moved"
    assert_equal own, batched, "the batch disagrees with #avg_cost"
  end

  # Like the per-holding fallback, a foreign trade's own rate is used only up
  # to 20 integer digits; past that the batch must not overflow the query.
  test "the batch ignores a numeric rate too large to convert" do
    entry = create_trade(@amzn.security, account: @account, qty: 10, price: 212.00, date: 1.day.ago.to_date, currency: "CAD")
    entry.entryable.update_column(:extra, { "exchange_rate" => 10**131071 })

    batch = [ Holding.find(@amzn.id) ]
    Holding.preload_avg_costs(batch)

    assert_nil batch.first.avg_cost
  end

  # The trades and the splits each come back in one query, however many
  # holdings the batch answers for.
  test "the batched average cost reads every holding's trades in one query" do
    batch_sizes = [ 2, 4 ].map do |count|
      holdings = Array.new(count) do |i|
        security = create_security("B#{count}#{i}", prices: [ { date: Date.current, price: 10 } ])
        create_trade(security, account: @account, qty: 1, price: 10, date: Date.current)
        create_holding(security, Date.current, 1)
      end

      queries = capture_sql_queries { Holding.preload_avg_costs(holdings) }
      [ queries.count { |sql| sql.include?('FROM "trades"') || sql.include?("JOIN trades") }, queries.count { |sql| sql.include?('"security_splits"') }, queries.size ]
    end

    assert_equal batch_sizes.first, batch_sizes.last
    assert_equal [ 1, 1, 2 ], batch_sizes.first
  end

  # A save replaces the attributes the replayed cost was worked out from.
  test "a saved holding replays its cost again" do
    create_trade(@amzn.security, account: @account, qty: 10, price: 100, date: 3.days.ago.to_date)
    create_trade(@amzn.security, account: @account, qty: 10, price: 300, date: 1.day.ago.to_date)
    holding = Holding.find(@amzn.id)
    assert_equal Money.new(200), holding.avg_cost

    holding.update!(date: 2.days.ago.to_date)

    assert_equal Holding.find(holding.id).avg_cost, holding.avg_cost
    assert_equal Money.new(100), holding.avg_cost
  end

  # The lot rules #calculate_avg_cost applies, which the batch must apply too:
  # a lot the user has costed counts at that cost (an internal movement
  # included), and a clamped position has no cost at all. The expected
  # column pins #avg_cost itself, so a rule dropped from both paths at once
  # still fails.
  test "the batch follows the holding's own lot rules" do
    day = 1.day.ago.to_date
    costed = create_security("LOTC", prices: [ { date: Date.current, price: 100 } ])
    create_trade(costed, account: @account, qty: 5, price: 100, date: day)
    moved_in = create_trade(costed, account: @account, qty: 5, price: 100, date: day)
    moved_in.entryable.update!(investment_activity_label: "Sweep In")
    HoldingLot.create!(account: @account, security: costed, source_entry: moved_in, qty: 5,
                       currency: "USD", acquired_on: day, manual_total_cost: 400)

    clamped = create_security("LOTK", prices: [ { date: Date.current, price: 100 } ])
    create_trade(clamped, account: @account, qty: 10, price: 100, date: day)
    HoldingLot.create!(account: @account, security: clamped, origin_security: clamped, qty: 0, currency: "USD", clamped: true)

    cases = { costed: create_holding(costed, Date.current, 10), clamped: create_holding(clamped, Date.current, 10) }
    expected = {
      costed: BigDecimal("90"), # (5 * 100 + the lot's 400) / 10
      clamped: nil
    }

    batch = Holding.where(id: cases.values.map(&:id)).to_a
    Holding.preload_avg_costs(batch)
    batched = cases.transform_values { |holding| batch.find { |h| h.id == holding.id }.avg_cost&.amount }
    own = cases.transform_values { |holding| holding.reload.avg_cost&.amount }

    assert_equal expected, own, "#avg_cost moved"
    assert_equal own, batched, "the batch disagrees with #avg_cost"
  end

  # A lot's cost holds through a later split, as in the calculators: 800 for
  # 10 units is 80 a unit, 40 once a 2-for-1 split doubles them. Ignoring the
  # cost would price them at the buy's 100, 50 after the split, and the
  # costed transfer in would leave the position unknown.
  test "a costed lot keeps its cost through a later split" do
    day = 5.days.ago.to_date
    security = create_security("LOTS", prices: [ { date: Date.current, price: 60 } ])
    buy = create_trade(security, account: @account, qty: 10, price: 100, date: day)
    HoldingLot.create!(account: @account, security: security, source_entry: buy, qty: 20,
                       currency: "USD", acquired_on: day, manual_total_cost: 800)
    moved_in = create_trade(security, account: @account, qty: 10, price: 100, date: day)
    moved_in.entryable.update!(investment_activity_label: "Sweep In")
    HoldingLot.create!(account: @account, security: security, source_entry: moved_in, qty: 20,
                       currency: "USD", acquired_on: day, manual_total_cost: 800)
    security.splits.create!(ex_date: 2.days.ago.to_date, numerator: 2, denominator: 1, source: "manual")
    holding = create_holding(security, Date.current, 40)

    batch = [ Holding.find(holding.id) ]
    Holding.preload_avg_costs(batch)

    assert_equal Money.new(BigDecimal("40")), holding.avg_cost
    assert_equal Money.new(BigDecimal("40")), batch.first.avg_cost
  end

  # A lot's cost is in the account's currency; a holding in another currency
  # carries its cost in its own, converted at the rate on the day the lot was
  # acquired, not today's: a basis is what was paid then. 400 USD for 5 units
  # at 0.9 is 72 EUR a unit; today's 0.5 would say 40, and no conversion 80.
  test "a costed lot in a holding of another currency converts at its acquisition-date rate" do
    day = 2.days.ago.to_date
    security = create_security("LOTF", prices: [ { date: Date.current, price: 100 } ])
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: day, rate: 0.9)
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: Date.current, rate: 0.5)
    buy = create_trade(security, account: @account, qty: 5, price: 100, date: day)
    HoldingLot.create!(account: @account, security: security, source_entry: buy, qty: 5,
                       currency: "USD", acquired_on: day, manual_total_cost: 400)
    holding = @account.holdings.create!(security: security, date: Date.current, qty: 5, price: 100,
                                        amount: 500, currency: "EUR", cost_basis: nil)

    batch = [ Holding.find(holding.id) ]
    Holding.preload_avg_costs(batch)

    assert_equal Money.new(BigDecimal("72"), "EUR"), Holding.find(holding.id).avg_cost
    assert_equal Money.new(BigDecimal("72"), "EUR"), batch.first.avg_cost
  end

  # With no rate for the lot's day, its cost in the holding's currency is
  # unknown, so the position's is too, as for a foreign buy with no rate.
  test "a costed lot in a holding of another currency with no rate for its day is unknown" do
    day = 2.days.ago.to_date
    security = create_security("LOTN", prices: [ { date: Date.current, price: 100 } ])
    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: Date.current, rate: 0.5)
    moved_in = create_trade(security, account: @account, qty: 5, price: 100, date: day)
    moved_in.entryable.update!(investment_activity_label: "Sweep In")
    HoldingLot.create!(account: @account, security: security, source_entry: moved_in, qty: 5,
                       currency: "USD", acquired_on: day, manual_total_cost: 400)
    holding = @account.holdings.create!(security: security, date: Date.current, qty: 5, price: 100,
                                        amount: 500, currency: "EUR", cost_basis: nil)

    batch = [ Holding.find(holding.id) ]
    Holding.preload_avg_costs(batch)

    assert_nil Holding.find(holding.id).avg_cost
    assert_nil batch.first.avg_cost
  end

  # A fifo position holds its open lots, so with no stored cost its fallback
  # is their mean, as #calculate_avg_cost gives it: 20 here, where the
  # average method would say 15. The batch reads every fifo holding's lots together, so a page of them
  # costs the same few queries however many there are.
  test "the batch answers a fifo holding from its open lots, in a fixed number of queries" do
    @account.update!(cost_basis_method: "fifo")
    queries_for = ->(count) do
      holdings = Array.new(count) do |i|
        security = create_security("FIFO#{count}#{i}", prices: (0..3).map { |d| { date: d.days.ago.to_date, price: 30 } })
        create_trade(security, account: @account, qty: 10, price: 10, date: 3.days.ago.to_date)
        create_trade(security, account: @account, qty: 10, price: 20, date: 2.days.ago.to_date)
        create_trade(security, account: @account, qty: -10, price: 30, date: 1.day.ago.to_date)
        security
      end
      Holding::Materializer.new(@account.reload, strategy: :forward).materialize_holdings
      # The fallback is for a position with no stored cost, as a provider's
      # often is; the materializer stores one, so take it away.
      batch = holdings.map { |security| @account.holdings.where(security: security).order(:date).last }
      Holding.where(id: batch.map(&:id)).update_all(cost_basis: nil)
      batch.each(&:reload)

      queries = capture_sql_queries { Holding.preload_avg_costs(batch) }
      batch.each do |holding|
        assert_equal BigDecimal("20"), holding.avg_cost&.amount, "the batch's figure for #{holding.ticker}"
        assert_equal BigDecimal("20"), Holding.find(holding.id).avg_cost&.amount, "#avg_cost for #{holding.ticker}"
      end
      queries.size
    end

    assert_equal queries_for.(1), queries_for.(3)
  end

  # The account decides fifo, not the trades joined up to the holding's date:
  # a provider's row can predate the trade behind lots it already holds.
  test "the batch answers a fifo holding whose row predates its trades" do
    @account.update!(cost_basis_method: "fifo")
    security = create_security("FIFOE", prices: [ { date: Date.current, price: 30 } ])
    buy = create_trade(security, account: @account, qty: 10, price: 20, date: Date.current)
    HoldingLot.create!(account: @account, security: security, source_entry: buy, qty: 10, unit_cost: 20,
                       currency: "USD", acquired_on: Date.current)
    holding = @account.holdings.create!(security: security, date: 1.day.ago.to_date, qty: 10, price: 30, amount: 300, currency: "USD")

    batch = [ Holding.find(holding.id) ]
    Holding.preload_avg_costs(batch)

    assert_equal BigDecimal("20"), Holding.find(holding.id).avg_cost&.amount, "#avg_cost"
    assert_equal BigDecimal("20"), batch.first.avg_cost&.amount, "the batch's figure"
  end

  # The expected column pins #avg_cost_before itself, so a rule dropped from
  # both paths still fails.
  test "the batch prices each sale as its own replay does" do
    day = ->(ago) { ago.days.ago.to_date }
    trade = ->(security, qty, price, ago, **options) { create_trade(security, account: @account, qty: qty, price: price, date: day.(ago), **options) }
    security = ->(ticker) { create_security(ticker, prices: (0..9).map { |ago| { date: day.(ago), price: 100 } }) }
    cases = {}

    # The buy after the snapshot counts, and the one after the sale does not.
    between = security.("BTWN")
    trade.(between, 10, 100, 9)
    snapshot = create_holding(between, day.(8), 10)
    trade.(between, 10, 200, 7)
    first = trade.(between, -5, 300, 6)
    trade.(between, 5, 400, 5)
    cases[:between] = [ snapshot, first, BigDecimal("150") ]
    # A second sale of the same position stops at its own place: 15 at 150 and 5 at 400.
    cases[:second_sale] = [ snapshot, trade.(between, -5, 300, 4), BigDecimal("212.5") ]

    # A buy entered earlier on the sale's day counts, and one entered later does not.
    same_day = security.("SAME")
    trade.(same_day, 10, 100, 9)
    trade.(same_day, 10, 300, 3)
    sale = trade.(same_day, -5, 300, 3)
    trade.(same_day, 10, 900, 3).update_column(:created_at, sale.created_at + 1.minute)
    cases[:same_day] = [ create_holding(same_day, day.(3), 25), sale, BigDecimal("200") ]

    # A split applies at the open of its ex-date, the sale's own day included,
    # though the snapshot is from before it.
    split = security.("SPLT")
    trade.(split, 10, 100, 9)
    split.splits.create!(ex_date: day.(3), numerator: 2, denominator: 1, source: "manual")
    cases[:split] = [ create_holding(split, day.(8), 10), trade.(split, -5, 60, 3), BigDecimal("50") ]

    # Ten held at 100 and ten covered by the later buy at 200.
    beyond = security.("BYND")
    trade.(beyond, 10, 100, 9)
    sale = trade.(beyond, -20, 150, 6)
    trade.(beyond, 10, 200, 3)
    cases[:beyond] = [ create_holding(beyond, day.(8), 10), sale, BigDecimal("150") ]

    moved_in = security.("MOVE")
    trade.(moved_in, 10, 100, 9).entryable.update!(investment_activity_label: "Sweep In")
    cases[:moved_in] = [ create_holding(moved_in, day.(6), 5), trade.(moved_in, -5, 150, 6), nil ]

    clamped = security.("CLMP")
    trade.(clamped, 10, 100, 9)
    HoldingLot.create!(account: @account, security: clamped, origin_security: clamped, qty: 0, currency: "USD", clamped: true)
    cases[:clamped] = [ create_holding(clamped, day.(6), 5), trade.(clamped, -5, 150, 6), nil ]

    ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: day.(9), rate: 0.9)
    foreign = security.("FRGN")
    trade.(foreign, 10, 100, 9)
    euros = @account.holdings.create!(security: foreign, date: day.(6), qty: 5, price: 100, amount: 500, currency: "EUR", cost_basis: nil)
    cases[:foreign] = [ euros, trade.(foreign, -5, 150, 6), BigDecimal("90") ]
    # The same position in the account's currency is read on its own.
    cases[:same_in_dollars] = [ create_holding(foreign, day.(5), 5), trade.(foreign, -2, 150, 5), BigDecimal("100") ]

    batched = Holding.avg_costs_before(cases.values.map { |holding, entry, _| [ holding, entry ] })

    own = cases.transform_values { |holding, entry, _| holding.avg_cost_before(entry) }
    assert_equal cases.transform_values(&:last), own.transform_values { |cost| cost&.amount }, "#avg_cost_before moved"
    assert_equal own, cases.transform_values { |_, entry, _| batched.fetch(entry.id) }, "the batch disagrees with #avg_cost_before"
    assert_equal "EUR", batched[cases[:foreign].second.id].currency.iso_code
  end

  test "the batch has no answer for a sale that is not among the trades" do
    create_trade(@amzn.security, account: @account, qty: 10, price: 100, date: 3.days.ago.to_date)
    unsaved = @account.entries.new(date: Date.current, name: "Sale", amount: -100, currency: "USD",
                                   entryable: Trade.new(security: @amzn.security, qty: -1, price: 100, currency: "USD"))

    assert_empty Holding.avg_costs_before([ [ @amzn, unsaved ] ])
    assert_empty Holding.avg_costs_before([ [ @amzn, unsaved ], [ @amzn, unsaved.dup ] ])
    assert_empty Holding.avg_costs_before([])
  end

  test "the batch refuses one sale with two holdings" do
    security = create_security("TWOH", prices: [ 9, 8 ].map { |days| { date: days.days.ago.to_date, price: 100 } })
    create_trade(security, account: @account, qty: 10, price: 100, date: 10.days.ago.to_date)
    holdings = [ 9, 8 ].map { |days| create_holding(security, days.days.ago.to_date, 10) }
    sale = create_trade(security, account: @account, qty: -5, price: 150, date: 7.days.ago.to_date)

    error = assert_raises(ArgumentError) { Holding.avg_costs_before(holdings.map { |holding| [ holding, sale ] }) }
    assert_includes error.message, sale.id
  end

  test "a trade with no quantity is priced as a buy is, alone and in the batch" do
    security = create_security("NOQT", prices: [ { date: 9.days.ago.to_date, price: 100 } ])
    create_trade(security, account: @account, qty: 10, price: 100, date: 10.days.ago.to_date)
    holding = create_holding(security, 9.days.ago.to_date, 10)
    entry = create_trade(security, account: @account, qty: 5, price: 150, date: 7.days.ago.to_date)
    entry.entryable.qty = nil

    assert_equal Money.new(100, "USD"), holding.avg_cost_before(entry)
    assert_equal({ entry.id => Money.new(100, "USD") }, Holding.avg_costs_before([ [ holding, entry ] ]))
  end

  # The report still shows the date it loaded, so the cost has to be that day's.
  test "the batch has no answer for a sale moved to another day since it was loaded" do
    security = create_security("MOVD", prices: [ { date: 19.days.ago.to_date, price: 100 } ])
    create_trade(security, account: @account, qty: 10, price: 100, date: 20.days.ago.to_date)
    snapshot = create_holding(security, 19.days.ago.to_date, 10)
    sale = create_trade(security, account: @account, qty: -5, price: 150, date: 10.days.ago.to_date)
    create_trade(security, account: @account, qty: 10, price: 200, date: 5.days.ago.to_date)
    Entry.where(id: sale.id).update_all(date: 1.day.ago.to_date)

    assert_empty Holding.avg_costs_before([ [ snapshot, sale ] ])
    trade = sale.entryable
    Trade.preload_realized_gains([ trade ])
    assert_equal BigDecimal("250"), trade.realized_gain_loss.value.amount
  end

  test "a sale given other holdings is priced again" do
    security = create_security("SWAP", prices: [ { date: 19.days.ago.to_date, price: 100 } ])
    create_trade(security, account: @account, qty: 10, price: 100, date: 20.days.ago.to_date)
    snapshot = create_holding(security, 19.days.ago.to_date, 10)
    trade = create_trade(security, account: @account, qty: -5, price: 150, date: 10.days.ago.to_date).entryable
    Trade.preload_realized_gains([ trade ])
    assert_equal Money.new(500, "USD"), trade.realized_gain_loss.previous

    [ 20, 10 ].each { |days| ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", date: days.days.ago.to_date, rate: 0.9) }
    snapshot.update_columns(currency: "EUR")
    trade.preloaded_holdings = [ Holding.find(snapshot.id) ]
    assert_equal Money.new(450, "EUR"), trade.realized_gain_loss.previous
  end

  # The open lots are the position as it stands, so under fifo they say
  # nothing about the cost just before an earlier sale, and the trades'
  # pooled average (15 here) is the average method's figure.
  test "a fifo holding gives no cost just before a sale" do
    @account.update!(cost_basis_method: "fifo")
    security = create_security("FIFOB", prices: [ { date: Date.current, price: 30 } ])
    create_trade(security, account: @account, qty: 10, price: 10, date: 3.days.ago.to_date)
    create_trade(security, account: @account, qty: 10, price: 20, date: 2.days.ago.to_date)
    sale = create_trade(security, account: @account, qty: -10, price: 30, date: 1.day.ago.to_date)
    Holding::Materializer.new(@account.reload, strategy: :forward).materialize_holdings
    holding = @account.holdings.where(security: security).order(:date).last
    holding.update!(cost_basis: nil)

    assert_equal BigDecimal("20"), holding.avg_cost&.amount, "the open lots answer for the position as it stands"
    assert_nil holding.avg_cost_before(sale)
    assert_equal({ sale.id => nil }, Holding.avg_costs_before([ [ holding, sale ] ]))
  end

  # A provider can report a fifo holding in another currency than its lots.
  # A lot's cost is what was paid then, so each converts at the stored rate
  # for the day it was acquired (0.9 here), as the average method converts a
  # costed lot; today's (0.5) would give 10.
  test "a fifo holding in another currency than its lots converts each at its acquisition-date rate" do
    holding = fifo_franc_holding([ [ "USD", 10, 20 ] ])

    assert_equal [ nil, nil ], fifo_costs(holding), "no USD to CHF rate"

    ExchangeRate.create!(from_currency: "USD", to_currency: "CHF", date: 3.days.ago.to_date, rate: 0.9)
    ExchangeRate.create!(from_currency: "USD", to_currency: "CHF", date: Date.current, rate: 0.5)

    assert_equal [ [ 18, "CHF" ] ] * 2, fifo_costs(holding)
  end

  # As the average method's costed-lot join, the rate is the one stored for
  # the acquisition day itself, not the nearest.
  test "a fifo lot with no rate stored for its acquisition day is unknown, whatever the neighbouring days hold" do
    holding = fifo_franc_holding([ [ "USD", 10, 20 ] ])
    ExchangeRate.create!(from_currency: "USD", to_currency: "CHF", date: 4.days.ago.to_date, rate: 0.9)
    ExchangeRate.create!(from_currency: "USD", to_currency: "CHF", date: 2.days.ago.to_date, rate: 0.8)

    assert_equal [ nil, nil ], fifo_costs(holding)
  end

  test "fifo lots in two currencies each convert at their own rate, and are unknown while one has none" do
    holding = fifo_franc_holding([ [ "USD", 10, 20 ], [ "EUR", 10, 30 ] ])
    ExchangeRate.create!(from_currency: "USD", to_currency: "CHF", date: 3.days.ago.to_date, rate: 0.9)

    assert_equal [ nil, nil ], fifo_costs(holding), "no EUR to CHF rate"

    ExchangeRate.create!(from_currency: "EUR", to_currency: "CHF", date: 3.days.ago.to_date, rate: 1.2)

    # (10 x 20 x 0.9 + 10 x 30 x 1.2) / 20
    assert_equal [ [ 27, "CHF" ] ] * 2, fifo_costs(holding)
  end

  test "a fifo batch reads its lots' rates in one query, however many days they were acquired on" do
    queries_for = ->(days) do
      holding = fifo_franc_holding(days.map { |days_ago| [ "USD", 10, 20, days_ago ] }, ticker: "FIFD#{days.size}")
      days.each { |days_ago| ExchangeRate.find_or_create_by!(from_currency: "USD", to_currency: "CHF", date: days_ago.days.ago.to_date) { |rate| rate.rate = 0.9 } }
      batch = [ Holding.find(holding.id) ]
      queries = capture_sql_queries { Holding.preload_avg_costs(batch) }.grep(/FROM "exchange_rates"/)
      assert_equal [ 18, "CHF" ], amount_and_currency(batch.first.avg_cost)
      queries.size
    end

    assert_equal queries_for.([ 3 ]), queries_for.([ 3, 4, 5 ])

    own_currency = [ Holding.find(fifo_franc_holding([ [ "CHF", 10, 20 ] ], ticker: "FIFDC").id) ]
    assert_empty capture_sql_queries { Holding.preload_avg_costs(own_currency) }.grep(/FROM "exchange_rates"/), "lots in the holding's currency need no rate"
  end

  test "a fifo batch looks each rate up once per currency pair and acquisition date" do
    holdings = Array.new(3) { |i| fifo_franc_holding([ [ "USD", 10, 20 ] ], ticker: "FIFC#{i}") }
    ExchangeRate.create!(from_currency: "USD", to_currency: "CHF", date: 3.days.ago.to_date, rate: 0.9)

    batch = Holding.where(id: holdings.map(&:id)).to_a
    rate_queries = capture_sql_queries { Holding.preload_avg_costs(batch) }.grep(/FROM "exchange_rates"/)

    assert_equal 1, rate_queries.size, rate_queries.join("\n")
    assert_equal [ [ 18, "CHF" ] ] * 3, batch.map { |holding| amount_and_currency(holding.avg_cost) }
  end

  test "the batch leaves a stored cost basis alone and does not query for it" do
    @amzn.update!(cost_basis: 100)
    create_trade(@amzn.security, account: @account, qty: 10, price: 212.00, date: Date.current)

    queries = capture_sql_queries { Holding.preload_avg_costs([ @amzn ]) }

    assert_empty queries
    assert_equal Money.new(100), @amzn.avg_cost
  end

  test "a reload drops the preloaded average cost and the trend built on it" do
    create_trade(@amzn.security, account: @account, qty: 15, price: 200.00, date: Date.current)
    Holding.preload_avg_costs([ @amzn ])
    assert_equal Money.new(200), @amzn.avg_cost
    trend_before = @amzn.trend
    assert_not_nil trend_before, "the trend must be built before the reload, or keeping it would go unseen"

    create_trade(@amzn.security, account: @account, qty: 15, price: 100.00, date: Date.current)
    @amzn.reload

    assert_equal Money.new(150), @amzn.avg_cost
    assert_not_equal trend_before.value, @amzn.trend.value
  end

  test "a preload drops the trend built on the cost it replaces" do
    create_trade(@amzn.security, account: @account, qty: 15, price: 200.00, date: Date.current)
    assert_equal Money.new(15 * 200), @amzn.trend.previous, "the trend must be built from the fallback before the preload"

    create_trade(@amzn.security, account: @account, qty: 15, price: 100.00, date: Date.current)
    Holding.preload_avg_costs([ @amzn ])

    assert_equal Money.new(150), @amzn.avg_cost
    assert_equal Money.new(15 * 150), @amzn.trend.previous
  end

  test "a reload drops the memoized day change" do
    assert_equal Money.new(15 * 216), @amzn.day_change.current
    Holding.where(id: @amzn.id).update_all(amount: 4000)

    @amzn.reload

    assert_equal Money.new(4000), @amzn.day_change.current
  end

  # The batch reads the stored rows, so for a holding that is unsaved or has
  # unsaved changes it would answer for another holding -- or for none.
  test "the batch leaves unsaved and changed holdings to their own attributes" do
    create_trade(@amzn.security, account: @account, qty: 10, price: 200.00, date: 1.day.ago.to_date)
    create_trade(@amzn.security, account: @account, qty: 10, price: 100.00, date: Date.current)
    @amzn.date = 1.day.ago.to_date # stored as today, where the average is 150
    create_trade(@nvda.security, account: @account, qty: 10, price: 120.00, date: Date.current)
    unsaved = @account.holdings.new(date: Date.current, security: @nvda.security, qty: 1, price: 124, amount: 124, currency: "USD")

    Holding.preload_avg_costs([ @amzn, unsaved ])

    assert_equal Money.new(200), @amzn.avg_cost
    assert_equal BigDecimal("120"), unsaved.avg_cost&.amount
  end

  # A preloaded cost answers for the attributes it was computed from. Once the
  # holding changes, the holding's own attributes decide again.
  test "a holding changed after the preload reads its own cost, not the preloaded one" do
    create_trade(@amzn.security, account: @account, qty: 10, price: 200.00, date: 1.day.ago.to_date)
    create_trade(@amzn.security, account: @account, qty: 10, price: 100.00, date: Date.current)
    Holding.preload_avg_costs([ @amzn ])
    assert_equal Money.new(150), @amzn.avg_cost, "the preload answers for today's date"

    @amzn.date = 1.day.ago.to_date

    assert_equal Money.new(200), @amzn.avg_cost
  end

  test "a holding saved after the preload reads its own cost, not the preloaded one" do
    earlier = 400.days.ago.to_date
    create_trade(@amzn.security, account: @account, qty: 10, price: 200.00, date: earlier)
    create_trade(@amzn.security, account: @account, qty: 10, price: 100.00, date: Date.current)
    Holding.preload_avg_costs([ @amzn ])
    assert_equal Money.new(150), @amzn.avg_cost, "the preload answers for today's date"
    assert_equal Money.new(150 * @amzn.qty), @amzn.trend.previous, "the trend is built on the preloaded cost"

    @amzn.update!(date: earlier)

    assert_equal Money.new(200), @amzn.avg_cost
    assert_equal Money.new(200 * @amzn.qty), @amzn.trend.previous
  end

  test "calculates total return trend" do
    @amzn.stubs(:avg_cost).returns(Money.new(214.00))
    @nvda.stubs(:avg_cost).returns(Money.new(126.00))

    # Gained $30, or 0.93%
    assert_equal Money.new(30), @amzn.trend.value
    assert_in_delta 0.9, @amzn.trend.percent, 0.001

    # Lost $60, or -1.59%
    assert_equal Money.new(-60), @nvda.trend.value
    assert_in_delta -1.6, @nvda.trend.percent, 0.001
  end

  test "avg_cost returns nil when no trades exist and no stored cost_basis" do
    # Holdings created without trades should return nil for avg_cost
    # This prevents displaying fake $0 gain/loss based on current market price
    assert_nil @amzn.avg_cost
    assert_nil @nvda.avg_cost
  end

  test "avg_cost uses stored cost_basis when available" do
    # Simulate provider-supplied cost_basis (e.g., from SimpleFIN)
    @amzn.update!(cost_basis: 200.00)

    assert_equal Money.new(200.00, "USD"), @amzn.avg_cost
  end

  test "avg_cost treats zero cost_basis as unknown when not locked" do
    # Some providers return 0 when they don't have cost basis data
    # This should be treated as "unknown" (return nil), not as $0 cost
    @amzn.update!(cost_basis: 0, cost_basis_locked: false)

    assert_nil @amzn.avg_cost
  end

  test "avg_cost returns zero cost_basis when locked (e.g., airdrops)" do
    # User-set $0 cost basis is valid for airdrops and should be honored
    @amzn.update!(cost_basis: 0, cost_basis_source: "manual", cost_basis_locked: true)

    assert_equal Money.new(0, "USD"), @amzn.avg_cost
  end

  test "trend returns nil when cost basis is unknown" do
    # Without cost basis, we can't calculate unrealized gain/loss
    assert_nil @amzn.trend
    assert_nil @nvda.trend
  end

  test "trend works when avg_cost is available" do
    @amzn.update!(cost_basis: 214.00)

    # Current price is 216, cost basis is 214
    # Qty is 15, so gain = 15 * (216 - 214) = $30
    assert_not_nil @amzn.trend
    assert_equal Money.new(30), @amzn.trend.value
  end

  # Cost basis source tracking tests

  test "cost_basis_replaceable_by? returns false when locked" do
    @amzn.update!(cost_basis: 200, cost_basis_source: "manual", cost_basis_locked: true)

    assert_not @amzn.cost_basis_replaceable_by?("calculated")
    assert_not @amzn.cost_basis_replaceable_by?("provider")
    assert_not @amzn.cost_basis_replaceable_by?("manual")
  end

  test "cost_basis_replaceable_by? respects priority hierarchy and allows refreshes" do
    # Provider data can be replaced by higher-priority sources (calculated/manual)
    # and can be refreshed by provider again.
    @amzn.update!(cost_basis: 200, cost_basis_source: "provider", cost_basis_locked: false)
    assert @amzn.cost_basis_replaceable_by?("calculated")
    assert @amzn.cost_basis_replaceable_by?("manual")
    assert @amzn.cost_basis_replaceable_by?("provider")

    # Calculated data can be replaced by manual and can be refreshed by calculated again.
    @amzn.update!(cost_basis: 200, cost_basis_source: "calculated", cost_basis_locked: false)
    assert @amzn.cost_basis_replaceable_by?("manual")
    assert @amzn.cost_basis_replaceable_by?("calculated")
    assert_not @amzn.cost_basis_replaceable_by?("provider")

    # Manual data when LOCKED cannot be replaced by anything
    @amzn.update!(cost_basis: 200, cost_basis_source: "manual", cost_basis_locked: true)
    assert_not @amzn.cost_basis_replaceable_by?("manual")
    assert_not @amzn.cost_basis_replaceable_by?("calculated")
    assert_not @amzn.cost_basis_replaceable_by?("provider")

    # Manual data when UNLOCKED can be replaced by calculated (enables recalculation)
    @amzn.update!(cost_basis: 200, cost_basis_source: "manual", cost_basis_locked: false)
    assert_not @amzn.cost_basis_replaceable_by?("manual")
    assert @amzn.cost_basis_replaceable_by?("calculated")
    assert_not @amzn.cost_basis_replaceable_by?("provider")
  end

  test "set_manual_cost_basis! sets value and locks" do
    @amzn.set_manual_cost_basis!(BigDecimal("175.50"))

    assert_equal BigDecimal("175.50"), @amzn.cost_basis
    assert_equal "manual", @amzn.cost_basis_source
    assert @amzn.cost_basis_locked?
  end

  test "unlock_cost_basis! allows future updates" do
    @amzn.set_manual_cost_basis!(BigDecimal("175.50"))
    @amzn.unlock_cost_basis!

    assert_not @amzn.cost_basis_locked?
    # Source remains manual but since unlocked, calculated could now overwrite
    assert @amzn.cost_basis_replaceable_by?("calculated")
  end

  test "cost_basis_source_label returns correct translation" do
    @amzn.update!(cost_basis_source: "manual")
    assert_equal I18n.t("holdings.cost_basis_sources.manual"), @amzn.cost_basis_source_label

    @amzn.update!(cost_basis_source: "calculated")
    assert_equal I18n.t("holdings.cost_basis_sources.calculated"), @amzn.cost_basis_source_label

    @amzn.update!(cost_basis_source: "provider")
    assert_equal I18n.t("holdings.cost_basis_sources.provider"), @amzn.cost_basis_source_label

    @amzn.update!(cost_basis_source: nil)
    assert_nil @amzn.cost_basis_source_label
  end

  test "cost_basis_known? returns true only when source and positive value exist" do
    @amzn.update!(cost_basis: nil, cost_basis_source: nil)
    assert_not @amzn.cost_basis_known?

    @amzn.update!(cost_basis: 200, cost_basis_source: nil)
    assert_not @amzn.cost_basis_known?

    @amzn.update!(cost_basis: nil, cost_basis_source: "provider")
    assert_not @amzn.cost_basis_known?

    @amzn.update!(cost_basis: 0, cost_basis_source: "provider")
    assert_not @amzn.cost_basis_known?

    @amzn.update!(cost_basis: 200, cost_basis_source: "provider")
    assert @amzn.cost_basis_known?
  end

  # Precision and edge case tests

  test "cost_basis precision is maintained with fractional shares" do
    @amzn.update!(qty: BigDecimal("0.123456"))
    @amzn.set_manual_cost_basis!(BigDecimal("100.123456"))
    @amzn.reload

    assert_in_delta 100.123456, @amzn.cost_basis.to_f, 0.0001
  end

  test "set_manual_cost_basis! with zero qty does not raise but saves the value" do
    @amzn.update!(qty: 0)
    @amzn.set_manual_cost_basis!(BigDecimal("100"))

    # Value is stored but effectively meaningless with zero qty
    assert_equal BigDecimal("100"), @amzn.cost_basis
    assert @amzn.cost_basis_locked?
  end

  test "cost_basis_locked prevents all sources from overwriting" do
    @amzn.set_manual_cost_basis!(BigDecimal("100"))
    assert @amzn.cost_basis_locked?

    # Verify all sources are blocked when locked
    assert_not @amzn.cost_basis_replaceable_by?("provider")
    assert_not @amzn.cost_basis_replaceable_by?("calculated")
    assert_not @amzn.cost_basis_replaceable_by?("manual")

    # Value should remain unchanged
    assert_equal BigDecimal("100"), @amzn.cost_basis
  end

  # The materializer carries a lock within its (security, currency) position,
  # so unlocking releases only that position's locks and carried rows.
  # Releasing a lock also drops the quantity and figure it was set for, so a
  # released row carries nothing a later read could mistake for a lock.
  test "unlock_cost_basis! clears the quantity and figure the lock was set for" do
    @amzn.set_manual_cost_basis!(BigDecimal("150"))
    assert_not_nil @amzn.reload.cost_basis_locked_unit_cost, "precondition"

    @amzn.unlock_cost_basis!

    @amzn.reload
    assert_nil @amzn.cost_basis_locked_qty
    assert_nil @amzn.cost_basis_locked_unit_cost
  end

  test "unlock_cost_basis! leaves the same security's locks in another currency" do
    eur_lock = @account.holdings.create!(security: @amzn.security, date: 3.days.ago.to_date, qty: 1, price: 100, amount: 100, currency: "EUR")
    eur_lock.set_manual_cost_basis!(BigDecimal("90"))
    eur_carried = @account.holdings.create!(
      security: @amzn.security, date: 2.days.ago.to_date, qty: 1, price: 100, amount: 100, currency: "EUR",
      cost_basis: 90, cost_basis_source: "manual", cost_basis_locked: true, cost_basis_carried: true
    )
    @amzn.set_manual_cost_basis!(BigDecimal("120"))

    @amzn.unlock_cost_basis!

    assert eur_lock.reload.cost_basis_locked?, "the EUR position's own lock was released"
    assert_equal [ 90, true ], [ eur_carried.reload.cost_basis&.to_d, eur_carried.cost_basis_locked? ], "the EUR position's carried row was cleared"
  end

  test "unlocked manual allows only calculated to replace" do
    @amzn.set_manual_cost_basis!(BigDecimal("100"))
    @amzn.unlock_cost_basis!

    assert_not @amzn.cost_basis_locked?
    assert @amzn.cost_basis_replaceable_by?("calculated")
    assert_not @amzn.cost_basis_replaceable_by?("provider")
    assert_not @amzn.cost_basis_replaceable_by?("manual")
  end

  # Security remapping tests

  test "security_replaceable_by_provider? returns false when locked" do
    @amzn.update!(security_locked: true)
    assert_not @amzn.security_replaceable_by_provider?
  end

  test "security_replaceable_by_provider? returns true when not locked" do
    @amzn.update!(security_locked: false)
    assert @amzn.security_replaceable_by_provider?
  end

  test "security_remapped? returns true when provider_security differs from security" do
    other_security = create_security("GOOG", prices: [ { date: Date.current, price: 100.00 } ])
    @amzn.update!(provider_security: other_security)
    assert @amzn.security_remapped?
  end

  test "security_remapped? returns false when provider_security is nil" do
    assert_nil @amzn.provider_security_id
    assert_not @amzn.security_remapped?
  end

  test "security_remapped? returns false when provider_security equals security" do
    @amzn.update!(provider_security: @amzn.security)
    assert_not @amzn.security_remapped?
  end

  test "remap_security! changes holding security and locks it" do
    old_security = @amzn.security
    new_security = create_security("GOOG", prices: [ { date: Date.current, price: 100.00 } ])

    @amzn.remap_security!(new_security)

    assert_equal new_security, @amzn.security
    assert @amzn.security_locked?
    assert_equal old_security, @amzn.provider_security
  end

  test "remap_security! updates all holdings for the same security" do
    old_security = @amzn.security
    new_security = create_security("GOOG", prices: [ { date: Date.current, price: 100.00 } ])

    # There are 2 AMZN holdings (from load_holdings) - yesterday and today
    amzn_holdings_count = @account.holdings.where(security: old_security).count
    assert_equal 2, amzn_holdings_count

    @amzn.remap_security!(new_security)

    # All holdings should now be for the new security
    assert_equal 0, @account.holdings.where(security: old_security).count
    assert_equal 2, @account.holdings.where(security: new_security).count

    # All should be locked with provider_security set
    @account.holdings.where(security: new_security).each do |h|
      assert h.security_locked?
      assert_equal old_security, h.provider_security
    end
  end

  test "remap_security! moves trades to new security" do
    old_security = @amzn.security
    new_security = create_security("GOOG", prices: [ { date: Date.current, price: 100.00 } ])

    # Create a trade for the old security
    create_trade(old_security, account: @account, qty: 5, price: 100.00, date: Date.current)
    assert_equal 1, @account.trades.where(security: old_security).count

    @amzn.remap_security!(new_security)

    # Trade should have moved to the new security
    assert_equal 0, @account.trades.where(security: old_security).count
    assert_equal 1, @account.trades.where(security: new_security).count
  end

  test "remap_security! does nothing when security is same" do
    current_security = @amzn.security

    @amzn.remap_security!(current_security)

    assert_equal current_security, @amzn.security
    assert_not @amzn.security_locked?
    assert_nil @amzn.provider_security_id
  end

  test "remap_security! merges holdings on collision by combining qty and amount" do
    new_security = create_security("GOOG", prices: [ { date: Date.current, price: 100.00 } ])

    # Create an existing holding for the new security on the same date
    existing_goog = @account.holdings.create!(
      date: @amzn.date,
      security: new_security,
      qty: 5,
      price: 100,
      amount: 500,
      currency: "USD"
    )

    amzn_security = @amzn.security
    amzn_qty = @amzn.qty
    amzn_amount = @amzn.amount
    initial_count = @account.holdings.count

    # Remap should merge by combining qty and amount
    @amzn.remap_security!(new_security)

    # The AMZN holding on collision date should be deleted, merged into GOOG
    assert_equal initial_count - 1, @account.holdings.count

    # The existing GOOG holding should have merged values
    existing_goog.reload
    assert_equal 5 + amzn_qty, existing_goog.qty
    assert_equal 500 + amzn_amount, existing_goog.amount

    # Merged holding should be locked to prevent provider overwrites
    assert existing_goog.security_locked, "Merged holding should be locked"

    # No holdings should remain for the old AMZN security
    assert_equal 0, @account.holdings.where(security: amzn_security).count
  end

  # Provider holdings carry an external_id under a partial unique index on
  # (account_id, external_id), so the merge must free it on the source row
  # before writing it onto the target.
  test "remap_security! merges a provider holding with an external_id into a calculated row on the same date" do
    new_security = create_security("GOOGEXT", prices: [ { date: Date.current, price: 100.0 } ])
    target = @account.holdings.create!(date: @amzn.date, security: new_security, qty: 5, price: 100, amount: 500, currency: @amzn.currency)
    assert_nil target.external_id
    @amzn.update_columns(external_id: "simplefin-holding-amzn")

    @amzn.remap_security!(new_security)

    assert_equal "simplefin-holding-amzn", target.reload.external_id
    assert_equal 1, @account.holdings.where(external_id: "simplefin-holding-amzn").count
  end

  # Another request can delete or move a holding while a remap or reset runs.
  # The rows being moved are locked as they load and the merge target is
  # locked before the merge, so that request waits; the writes are still
  # checked, since update_columns returns false rather than raising.
  test "remap_security! locks both rows of a merge" do
    new_security = create_security("GOOGLOCK", prices: [ { date: Date.current, price: 100.0 } ])
    @account.holdings.create!(date: @amzn.date, security: new_security, qty: 5, price: 100, amount: 500, currency: @amzn.currency)

    # One collision date (today's AMZN row), so one lock on each side.
    assert_queries_match(/FROM "holdings".*FOR UPDATE/, count: 2) do
      @amzn.remap_security!(new_security)
    end
  end

  # The rows to move are locked as they are loaded, under the old security's
  # predicate, so a row another remap or reset moved first is not returned
  # (Postgres re-checks the WHERE after waiting for the lock) and a row this
  # remap loaded cannot be moved under it. Locking by id after loading would
  # merge or overwrite a row that already belongs to another security.
  LOCKED_LOAD = /FROM "holdings" WHERE .*"holdings"\."security_id" = .*ORDER BY "holdings"\."id" ASC LIMIT .*FOR UPDATE/

  test "remap_security! locks the rows it moves under the old security's predicate" do
    new_security = create_security("GOOGPRED", prices: [ { date: Date.current, price: 100.0 } ])

    assert_queries_match(LOCKED_LOAD, count: 1) do
      @amzn.remap_security!(new_security)
    end
    assert_equal new_security, @amzn.reload.security
  end

  test "reset_security_to_provider! locks the rows it moves back under the remapped predicate" do
    old_security = @amzn.security
    new_security = create_security("GOOGRPRED", prices: [ { date: Date.current, price: 100.0 } ])
    @amzn.remap_security!(new_security)

    assert_queries_match(LOCKED_LOAD, count: 1) do
      @amzn.reset_security_to_provider!
    end
    assert_equal old_security, @amzn.reload.security
  end

  # A remap and a reset of the same security lock the same holding and trade
  # rows. Taken in opposite orders, each can hold what the other waits for and
  # Postgres aborts one, so both take the holdings first.
  test "remap and reset both lock holdings before moving trades" do
    new_security = create_security("GOOGORDER", prices: [ { date: Date.current, price: 100.0 } ])
    create_trade(@amzn.security, account: @account, qty: 5, price: 100.00, date: Date.current)

    remap_sql = sql_statements { @amzn.remap_security!(new_security) }
    reset_sql = sql_statements { @amzn.reset_security_to_provider! }

    { "remap" => remap_sql, "reset" => reset_sql }.each do |name, statements|
      holdings_lock = statements.index { |sql| sql.match?(LOCKED_LOAD) }
      trades_move = statements.index { |sql| sql.start_with?('UPDATE "trades"') }

      assert holdings_lock, "#{name} should lock the holdings it moves"
      assert trades_move, "#{name} should move the trades"
      assert holdings_lock < trades_move, "#{name} moved trades before locking holdings"
    end
  end

  test "remap_security! raises and rolls back when a moved holding is gone at write time" do
    old_security = @amzn.security
    new_security = create_security("GOOGGONE", prices: [ { date: Date.current, price: 100.0 } ])
    create_trade(old_security, account: @account, qty: 5, price: 100.00, date: Date.current)
    assert_equal 2, @account.holdings.where(security: old_security).count

    assert_first_holding_write_rolled_back { @amzn.remap_security!(new_security) }

    assert_equal 1, @account.trades.where(security: old_security).count
    assert_equal 0, @account.trades.where(security: new_security).count
  end

  test "reset_security_to_provider! raises and rolls back when a holding is gone at write time" do
    old_security = @amzn.security
    new_security = create_security("GOOGRST", prices: [ { date: Date.current, price: 100.0 } ])
    create_trade(old_security, account: @account, qty: 5, price: 100.00, date: Date.current)
    @amzn.remap_security!(new_security)
    assert_equal 2, @account.holdings.where(security: new_security).count

    assert_first_holding_write_rolled_back { @amzn.reset_security_to_provider! }

    assert_equal 1, @account.trades.where(security: new_security).count
    assert_equal 0, @account.trades.where(security: old_security).count
  end

  # cost_basis is per share and the merged row carries both sides' units, so
  # the merge takes the quantity-weighted mean: (5 x 100 + 10 x 40) / 15 = 60.
  # Neither side's figure, and not their plain mean (70).
  test "remap_security! merge pins the weighted cost basis" do
    new_security = create_security("GOOGW", prices: [ { date: Date.current, price: 100.00 } ])
    existing = @account.holdings.create!(
      date: @amzn.date, security: new_security, qty: 5, price: 100, amount: 500,
      currency: "USD", cost_basis: 100
    )
    @amzn.update_columns(qty: 10, amount: 2160, cost_basis: 40)

    assert_equal 100, existing.reload.cost_basis

    @amzn.remap_security!(new_security)

    existing.reload
    assert_equal 15, existing.qty
    assert_equal 60, existing.cost_basis
  end

  test "reset_security_to_provider! restores original security" do
    old_security = @amzn.security
    new_security = create_security("GOOG", prices: [ { date: Date.current, price: 100.00 } ])

    @amzn.remap_security!(new_security)
    assert_equal new_security, @amzn.security
    assert @amzn.security_locked?

    @amzn.reset_security_to_provider!

    assert_equal old_security, @amzn.security
    assert_not @amzn.security_locked?
    assert_nil @amzn.provider_security_id
  end

  test "reset_security_to_provider! moves trades back" do
    old_security = @amzn.security
    new_security = create_security("GOOG", prices: [ { date: Date.current, price: 100.00 } ])

    create_trade(old_security, account: @account, qty: 5, price: 100.00, date: Date.current)

    @amzn.remap_security!(new_security)
    assert_equal 1, @account.trades.where(security: new_security).count

    @amzn.reset_security_to_provider!
    assert_equal 0, @account.trades.where(security: new_security).count
    assert_equal 1, @account.trades.where(security: old_security).count
  end

  test "reset_security_to_provider! does nothing if not remapped" do
    old_security = @amzn.security
    @amzn.reset_security_to_provider!

    assert_equal old_security, @amzn.security
    assert_nil @amzn.provider_security_id
  end

  # Holdings are derived rows the materializer writes with upsert_all, which
  # skips validations, so a full in-kind transfer out can leave a row with a
  # negative qty and amount. Remapping or resetting such a row must not be
  # vetoed by the >= 0 validations meant for user edits.

  test "remap_security! moves a negative-amount holding onto another security (no collision)" do
    record_a = create_security("AAAX", prices: [ { date: 1.day.ago.to_date, price: 50.00 } ])
    record_b = create_security("BBX", prices: [ { date: Date.current, price: 144.90 } ])

    # record_a holds a row on a different date, so the move does not collide.
    create_trade(record_a, account: @account, qty: 22, price: 50.00, date: 1.day.ago.to_date)
    @account.holdings.create!(security: record_a, date: 1.day.ago.to_date, qty: 22, price: 50.00, amount: 1100.0, currency: "USD")

    neg = @account.holdings.create!(security: record_b, date: Date.current, qty: 22, price: 144.905, amount: 3187.91, currency: "USD")
    neg.update_columns(qty: -22, amount: BigDecimal("-3187.80"))

    neg.reload.remap_security!(record_a)

    assert_equal 0, @account.holdings.where(security: record_b).count
    row = @account.holdings.find_by(security: record_a, date: Date.current)
    refute_nil row
    assert_equal BigDecimal("-22"), row.qty
    assert_equal BigDecimal("-3187.80"), row.amount
    assert row.security_locked?
    assert_equal record_b.id, row.provider_security_id
  end

  test "remap_security! merges a holding into a negative target without raising (collision)" do
    new_security = create_security("GOOGNEG", prices: [ { date: Date.current, price: 100.0 } ])

    target = @account.holdings.create!(date: Date.current, security: new_security, qty: 0, price: 100.0, amount: 0.0, currency: "USD")
    target.update_columns(qty: -22, amount: -4000.0)

    amzn_security = @amzn.security
    initial_count = @account.holdings.count

    @amzn.remap_security!(new_security)

    assert_equal initial_count - 1, @account.holdings.count
    assert_equal 0, @account.holdings.where(security: amzn_security).count
    target.reload
    # -22 + the moved row's 15, and -4000 + its 3240: both still negative.
    assert_equal BigDecimal("-7"), target.qty
    assert_equal BigDecimal("-760"), target.amount
    # The calculators write amount = qty x price with a positive price, so a
    # negative row's price is still amount / qty.
    assert_in_delta BigDecimal("108.5714"), target.price, BigDecimal("0.0001")
    assert target.security_locked?
  end

  test "remap_security! gives a merged row that nets to zero a zero price" do
    new_security = create_security("GOOGZERO", prices: [ { date: Date.current, price: 100.0 } ])
    target = @account.holdings.create!(date: Date.current, security: new_security, qty: 0, price: 100.0, amount: 0.0, currency: "USD")
    target.update_columns(qty: -@amzn.qty, amount: -@amzn.amount)

    @amzn.remap_security!(new_security)

    target.reload
    assert_equal [ BigDecimal("0"), BigDecimal("0"), BigDecimal("0") ], [ target.qty, target.amount, target.price ]
  end

  # Two rows priced differently can sum to a qty and an amount of opposite
  # signs, where amount / qty would be a negative price. The materializer
  # prices the row at the target security's own price for that date, so the
  # merge keeps the target's price.
  test "remap_security! keeps the target's price when a merge nets to opposite signs" do
    new_security = create_security("GOOGOPP", prices: [ { date: Date.current, price: 136.3636 } ])
    target = @account.holdings.create!(date: Date.current, security: new_security, qty: 0, price: 136.3636, amount: 0.0, currency: "USD")
    target.update_columns(qty: -22, amount: -3000.0)

    @amzn.remap_security!(new_security)

    target.reload
    # -22 + the moved row's 15, and -3000 + its 3240.
    assert_equal BigDecimal("-7"), target.qty
    assert_equal BigDecimal("240"), target.amount
    assert_equal BigDecimal("136.3636"), target.price
  end

  test "remap_security! keeps the target's price when a merge nets to a positive qty and negative amount" do
    new_security = create_security("GOOGOPQ", prices: [ { date: Date.current, price: 4.5 } ])
    target = @account.holdings.create!(date: Date.current, security: new_security, qty: 22, price: 4.5, amount: 99.0, currency: "USD")
    @amzn.update_columns(qty: -15, amount: -3240.0)

    @amzn.remap_security!(new_security)

    target.reload
    assert_equal BigDecimal("7"), target.qty
    assert_equal BigDecimal("-3141"), target.amount
    assert_equal BigDecimal("4.5"), target.price
  end

  # A negative row is units gone, not units bought, so it carries no cost into
  # the merge: averaging it in would give (5 x 100 - 2 x 3000) / 3 = -1833.33.
  # The units still held keep their per-share basis, as a sale leaves it.
  test "remap_security! keeps the held side's cost basis when merging a negative holding into a positive one" do
    new_security = create_security("GOOGCBN", prices: [ { date: Date.current, price: 100.0 } ])
    target = @account.holdings.create!(date: Date.current, security: new_security, qty: 5, price: 100.0, amount: 500.0, cost_basis: 100.0, currency: "USD")
    @amzn.update_columns(qty: -2, amount: -432.0, cost_basis: 3000.0)

    @amzn.remap_security!(new_security)

    target.reload
    assert_equal BigDecimal("3"), target.qty
    assert_equal BigDecimal("100"), target.cost_basis
  end

  test "remap_security! takes the moved row's cost basis when merging a positive holding into a negative one" do
    new_security = create_security("GOOGCBP", prices: [ { date: Date.current, price: 216.0 } ])
    target = @account.holdings.create!(date: Date.current, security: new_security, qty: 0, price: 216.0, amount: 0.0, currency: "USD")
    target.update_columns(qty: -2, amount: -432.0, cost_basis: 3000.0)
    @amzn.update_columns(cost_basis: 216.0)

    @amzn.remap_security!(new_security)

    target.reload
    # -2 + the moved row's 15.
    assert_equal BigDecimal("13"), target.qty
    assert_equal BigDecimal("216"), target.cost_basis
  end

  test "remap_security! keeps the target's cost basis when a merge leaves no units held" do
    new_security = create_security("GOOGCBZ", prices: [ { date: Date.current, price: 216.0 } ])
    target = @account.holdings.create!(date: Date.current, security: new_security, qty: 0, price: 216.0, amount: 0.0, currency: "USD")
    target.update_columns(qty: -22, amount: -4752.0, cost_basis: 3000.0)
    @amzn.update_columns(cost_basis: 216.0)

    @amzn.remap_security!(new_security)

    target.reload
    # -22 + the moved row's 15.
    assert_equal BigDecimal("-7"), target.qty
    assert_equal BigDecimal("3000"), target.cost_basis
  end

  # cost_basis is per share. A locked 5 @ $80 merged with an unlocked 15 @ $40
  # is 20 units: keeping $80 would misstate the 15 merged-in units, so the
  # weighted $50 is the right figure. The user's lock stays on the merged row.
  test "remap_security! merge onto a locked row blends the basis and keeps the lock" do
    new_security = create_security("GOOGLK1", prices: [ { date: Date.current, price: 100.00 } ])
    existing = @account.holdings.create!(date: @amzn.date, security: new_security, qty: 5, price: 100, amount: 500, currency: "USD")
    existing.set_manual_cost_basis!(80)
    @amzn.update_columns(cost_basis: 40, cost_basis_source: "calculated") # 15 units

    @amzn.remap_security!(new_security)
    existing.reload

    assert_equal 20, existing.qty, "precondition: the rows did not merge"
    assert_equal 50, existing.cost_basis.to_d, "merged basis is not the weighted blend (80 x 5 + 40 x 15) / 20"
    assert existing.cost_basis_locked?, "the merge dropped the existing row's lock"
    assert_equal "manual", existing.cost_basis_source
  end

  # The moved row carries the user's lock and is destroyed by the merge, so
  # the lock has to travel to the surviving row with the blend.
  test "remap_security! merge from a locked moved row blends the basis and keeps the lock" do
    new_security = create_security("GOOGLK2", prices: [ { date: Date.current, price: 100.00 } ])
    existing = @account.holdings.create!(date: @amzn.date, security: new_security, qty: 15, price: 100, amount: 1500, currency: "USD",
                                         cost_basis: 40, cost_basis_source: "calculated")
    @amzn.update_columns(qty: 5, amount: 5 * @amzn.price)
    @amzn.set_manual_cost_basis!(80)

    @amzn.remap_security!(new_security)
    existing.reload

    assert_equal 20, existing.qty, "precondition: the rows did not merge"
    assert_equal 50, existing.cost_basis.to_d, "merged basis is not the weighted blend (80 x 5 + 40 x 15) / 20"
    assert existing.cost_basis_locked?, "the moved row's lock was lost in the merge"
    assert_equal "manual", existing.cost_basis_source
    assert_equal [ 5, 80, @amzn.cost_basis_locked_at ], [ existing.cost_basis_locked_qty, existing.cost_basis_locked_unit_cost, existing.cost_basis_locked_at ],
                 "the survivor does not state the moved lock's units and figure"
  end

  # The remap controller re-materializes straight after the merge, and an
  # unlocked merged row would take the trade-derived figure instead.
  test "the blended basis from a locked moved row survives the re-materialization after a remap" do
    account = families(:empty).accounts.create!(name: "Remap", balance: 0, cash_balance: 0, currency: "USD", accountable: Investment.new)
    moved_security = create_security("MOVD", prices: [ { date: 1.day.ago.to_date, price: 100 }, { date: Date.current, price: 100 } ])
    target_security = create_security("TRGT", prices: [ { date: 1.day.ago.to_date, price: 100 }, { date: Date.current, price: 100 } ])
    create_trade(moved_security, account: account, qty: 5, price: 200, date: 1.day.ago.to_date)
    create_trade(target_security, account: account, qty: 15, price: 40, date: 1.day.ago.to_date)
    Holding::Materializer.new(account, strategy: :forward).materialize_holdings

    moved = account.holdings.find_by!(security: moved_security, date: Date.current)
    moved.set_manual_cost_basis!(80)
    moved.remap_security!(target_security)

    merged = account.holdings.find_by!(security: target_security, date: Date.current)
    assert_equal 50, merged.cost_basis.to_d, "precondition: the merge did not write the blend"

    # As HoldingsController#remap_security does.
    Balance::Materializer.new(Account.find(account.id), strategy: :forward, security_ids: [ target_security.id ]).materialize_balances
    merged.reload

    assert_equal 20, merged.qty
    assert_equal 50, merged.cost_basis.to_d, "re-materialization replaced the blend with the trade-derived (200 x 5 + 40 x 15) / 20"
    assert merged.cost_basis_locked?
  end

  # Both figures are the user's, each for its own units, so the blend is the
  # user's figure for all 20.
  test "remap_security! merge of two locked rows blends both figures and stays locked" do
    new_security = create_security("GOOGLK3", prices: [ { date: Date.current, price: 100.00 } ])
    existing = @account.holdings.create!(date: @amzn.date, security: new_security, qty: 5, price: 100, amount: 500, currency: "USD")
    existing.set_manual_cost_basis!(80)
    @amzn.set_manual_cost_basis!(40) # 15 units

    travel 1.minute
    @amzn.remap_security!(new_security)
    existing.reload

    assert_equal 50, existing.cost_basis.to_d
    assert existing.cost_basis_locked?
    assert_equal "manual", existing.cost_basis_source
    assert_equal [ 20, 50 ], [ existing.cost_basis_locked_qty, existing.cost_basis_locked_unit_cost ], "5 @ 80 and 15 @ 40 as one lock"
    assert_operator existing.cost_basis_locked_at, :>, @amzn.cost_basis_locked_at, "the new lock is not timed at the merge"
  end

  # A carried row holds a copy of an earlier lock, not one the user set here.
  test "remap_security! merge of a carried row into an unlocked target stays unlocked with the target's source" do
    new_security = create_security("GOOGLK9", prices: [ { date: Date.current, price: 100.00 } ])
    existing = @account.holdings.create!(date: @amzn.date, security: new_security, qty: 15, price: 100, amount: 1500, currency: "USD",
                                         cost_basis: 40, cost_basis_source: "calculated")
    @amzn.update_columns(qty: 5, amount: 5 * @amzn.price, cost_basis: 80, cost_basis_source: "manual", cost_basis_locked: true,
                         cost_basis_carried: true, cost_basis_locked_qty: 5, cost_basis_locked_unit_cost: 80, cost_basis_locked_at: 1.day.ago)

    @amzn.remap_security!(new_security)
    existing.reload

    assert_equal 50, existing.cost_basis.to_d
    assert_equal [ false, false, "calculated" ], [ existing.cost_basis_locked?, existing.cost_basis_carried?, existing.cost_basis_source ],
                 "a carried copy became the user's own lock"
    assert_equal [ nil, nil, nil ], [ existing.cost_basis_locked_qty, existing.cost_basis_locked_unit_cost, existing.cost_basis_locked_at ]
  end

  test "remap_security! merge into a carried target drops the carried lock" do
    new_security = create_security("GOOGLK11", prices: [ { date: Date.current, price: 100.00 } ])
    existing = @account.holdings.create!(date: @amzn.date, security: new_security, qty: 5, price: 100, amount: 500, currency: "USD",
                                         cost_basis: 80, cost_basis_source: "manual", cost_basis_locked: true, cost_basis_carried: true,
                                         cost_basis_locked_qty: 5, cost_basis_locked_unit_cost: 80, cost_basis_locked_at: 1.day.ago)
    @amzn.update_columns(cost_basis: 40, cost_basis_source: "calculated") # 15 units

    @amzn.remap_security!(new_security)
    existing.reload

    assert_equal 50, existing.cost_basis.to_d
    assert_equal [ false, false ], [ existing.cost_basis_locked?, existing.cost_basis_carried? ]
    assert_equal [ nil, nil, nil ], [ existing.cost_basis_locked_qty, existing.cost_basis_locked_unit_cost, existing.cost_basis_locked_at ],
                 "the survivor kept the carried lock's units and figure"
  end

  test "remap_security! merge of a carried row with a locked target keeps only the target's lock" do
    new_security = create_security("GOOGLK10", prices: [ { date: Date.current, price: 100.00 } ])
    existing = @account.holdings.create!(date: @amzn.date, security: new_security, qty: 5, price: 100, amount: 500, currency: "USD")
    existing.set_manual_cost_basis!(80)
    @amzn.update_columns(cost_basis: 40, cost_basis_source: "manual", cost_basis_locked: true, cost_basis_carried: true, # 15 units
                         cost_basis_locked_qty: 15, cost_basis_locked_unit_cost: 40, cost_basis_locked_at: 1.minute.from_now)

    @amzn.remap_security!(new_security)
    existing.reload

    assert_equal 50, existing.cost_basis.to_d
    assert_equal [ true, false, "manual" ], [ existing.cost_basis_locked?, existing.cost_basis_carried?, existing.cost_basis_source ]
    assert_equal [ 5, 80 ], [ existing.cost_basis_locked_qty, existing.cost_basis_locked_unit_cost ], "the carried copy was read as a lock"
    assert existing.cost_basis_locked_at < 1.second.from_now, "the lock time came from the carried copy"
  end

  test "remap_security! merge with neither side locked stays unlocked" do
    new_security = create_security("GOOGLK4", prices: [ { date: Date.current, price: 100.00 } ])
    existing = @account.holdings.create!(date: @amzn.date, security: new_security, qty: 5, price: 100, amount: 500, currency: "USD",
                                         cost_basis: 100, cost_basis_source: "calculated")
    @amzn.update_columns(qty: 10, amount: 10 * @amzn.price, cost_basis: 40, cost_basis_source: "calculated")

    @amzn.remap_security!(new_security)
    existing.reload

    assert_equal 60, existing.cost_basis.to_d, "(100 x 5 + 40 x 10) / 15"
    assert_not existing.cost_basis_locked?
    assert_equal "calculated", existing.cost_basis_source
  end

  # Never state a cost for units nobody costed: the user's $80 covers its own
  # 5 units, not the 10 merged in.
  test "remap_security! merge with an unknown moved side leaves the basis unknown and unlocked" do
    new_security = create_security("GOOGLK5", prices: [ { date: Date.current, price: 100.00 } ])
    existing = @account.holdings.create!(date: @amzn.date, security: new_security, qty: 5, price: 100, amount: 500, currency: "USD")
    existing.set_manual_cost_basis!(80)
    @amzn.update_columns(qty: 10, amount: 10 * @amzn.price, cost_basis: nil, cost_basis_source: nil)

    @amzn.remap_security!(new_security)
    existing.reload

    assert_equal 15, existing.qty, "precondition: the rows did not merge"
    assert_nil existing.cost_basis
    assert_not existing.cost_basis_locked?
    assert_nil existing.cost_basis_source
  end

  test "remap_security! merge of an unknown existing row with a locked moved row leaves the basis unknown and unlocked" do
    new_security = create_security("GOOGLK6", prices: [ { date: Date.current, price: 100.00 } ])
    existing = @account.holdings.create!(date: @amzn.date, security: new_security, qty: 5, price: 100, amount: 500, currency: "USD")
    @amzn.update_columns(qty: 10, amount: 10 * @amzn.price)
    @amzn.set_manual_cost_basis!(40)

    @amzn.remap_security!(new_security)
    existing.reload

    assert_nil existing.cost_basis
    assert_not existing.cost_basis_locked?
  end

  # A negative row is units gone, so its unknown basis leaves the held side's
  # figure standing, and that figure keeps its lock.
  test "remap_security! merge of a locked row into a negative one keeps its figure and its lock" do
    new_security = create_security("GOOGLK7", prices: [ { date: Date.current, price: 216.0 } ])
    target = @account.holdings.create!(date: @amzn.date, security: new_security, qty: 0, price: 216.0, amount: 0.0, currency: "USD")
    target.update_columns(qty: -2, amount: -432.0)
    @amzn.set_manual_cost_basis!(80) # 15 units

    @amzn.remap_security!(new_security)
    target.reload

    assert_equal BigDecimal("13"), target.qty
    assert_equal BigDecimal("80"), target.cost_basis
    assert target.cost_basis_locked?, "the moved row's lock was lost in the merge"
    assert_equal "manual", target.cost_basis_source
  end

  # Providers send 0 when they do not know a cost, so an unlocked 0 is no
  # figure (Holding#known_cost_basis), and the merged basis is unknown.
  test "remap_security! merge with an unlocked zero basis on one side leaves the basis unknown" do
    new_security = create_security("GOOGLK9", prices: [ { date: Date.current, price: 100.00 } ])
    existing = @account.holdings.create!(date: @amzn.date, security: new_security, qty: 5, price: 100, amount: 500, currency: "USD",
                                         cost_basis: 100, cost_basis_source: "calculated")
    @amzn.update_columns(qty: 10, amount: 10 * @amzn.price, cost_basis: 0, cost_basis_source: "provider")

    @amzn.remap_security!(new_security)
    existing.reload

    assert_nil existing.cost_basis, "the unknown 10 units were costed at 0"
    assert_not existing.cost_basis_locked?
  end

  # A lock covers the units of the row it is on. On a target holding none,
  # it covers units gone, so the merged row takes the moved row's figure,
  # unlocked, with its source.
  test "remap_security! merge into a locked negative row takes the moved row's figure, unlocked" do
    new_security = create_security("GOOGLKA", prices: [ { date: Date.current, price: 216.0 } ])
    target = @account.holdings.create!(date: @amzn.date, security: new_security, qty: 0, price: 216.0, amount: 0.0, currency: "USD")
    target.update_columns(qty: -2, amount: -432.0, cost_basis: 3000.0, cost_basis_source: "manual", cost_basis_locked: true)
    @amzn.update_columns(cost_basis: 216.0, cost_basis_source: "calculated") # 15 units

    @amzn.remap_security!(new_security)
    target.reload

    assert_equal BigDecimal("216"), target.cost_basis
    assert_not target.cost_basis_locked?
    assert_equal "calculated", target.cost_basis_source
  end

  test "a remap without a collision keeps the moved row's lock" do
    new_security = create_security("GOOGLK8", prices: [ { date: Date.current, price: 100.00 } ])
    @amzn.set_manual_cost_basis!(80)

    @amzn.remap_security!(new_security)
    @amzn.reload

    assert_equal new_security, @amzn.security
    assert_equal 80, @amzn.cost_basis.to_d
    assert @amzn.cost_basis_locked?
  end

  test "reset_security_to_provider! moves a negative-qty holding back without raising" do
    old_security = @amzn.security
    new_security = create_security("GOOGRST", prices: [ { date: Date.current, price: 100.0 } ])

    @amzn.remap_security!(new_security)
    assert_equal new_security.id, @amzn.security_id

    @amzn.update_columns(qty: -22, amount: BigDecimal("-3187.80"))

    @amzn.reset_security_to_provider!

    @amzn.reload
    assert_equal old_security.id, @amzn.security_id
    assert_not @amzn.security_locked?
    assert_nil @amzn.provider_security_id
  end

  # save!/update! set updated_at, and Holding::CurrentForInvestmentAccounts and
  # Security::Price::ImportWindows read it, so the remap and reset writes keep
  # setting it.
  test "remap_security! bumps updated_at on a moved holding" do
    new_security = create_security("GOOGTS", prices: [ { date: Date.current, price: 100.0 } ])
    @account.holdings.update_all(updated_at: 2.days.ago)
    before = @account.holdings.maximum(:updated_at)

    @amzn.remap_security!(new_security)

    moved = @account.holdings.where(security: new_security)
    assert_equal 2, moved.count
    moved.each { |h| assert_operator h.updated_at, :>, before }
  end

  test "remap_security! bumps updated_at on the row it merges into" do
    new_security = create_security("GOOGTM", prices: [ { date: Date.current, price: 100.0 } ])
    target = @account.holdings.create!(security: new_security, date: @amzn.date, qty: 1, price: 100.0, amount: 100.0, currency: @amzn.currency)
    @account.holdings.update_all(updated_at: 2.days.ago)
    before = target.reload.updated_at

    @amzn.remap_security!(new_security)

    assert_operator target.reload.updated_at, :>, before
  end

  test "reset_security_to_provider! bumps updated_at on the holdings it moves back" do
    old_security = @amzn.security
    new_security = create_security("GOOGTR", prices: [ { date: Date.current, price: 100.0 } ])
    @amzn.remap_security!(new_security)
    @account.holdings.update_all(updated_at: 2.days.ago)
    before = @account.holdings.maximum(:updated_at)

    @amzn.reset_security_to_provider!

    reset = @account.holdings.where(security: old_security)
    assert_equal 2, reset.count
    reset.each { |h| assert_operator h.updated_at, :>, before }
  end

  test "latest_provider_snapshots keeps each provider's own latest snapshot and the newest row per security" do
    item = CoinbaseItem.create!(family: @account.family, name: "Coinbase", api_key: "k", api_secret: "s")
    first = AccountProvider.create!(account: @account, provider: item.coinbase_accounts.create!(name: "ETH", account_id: "cb_1", currency: "ETH", current_balance: 0))
    # A different provider_type lets both providers link to the same account.
    mercury_item = MercuryItem.create!(family: @account.family, name: "Mercury", token: "tok")
    second = AccountProvider.create!(account: @account, provider: mercury_item.mercury_accounts.create!(name: "BTC", account_id: "ma_2", currency: "USD", current_balance: 0))
    only_first = Security.create!(ticker: "ONLYA", name: "Only A")
    only_second = Security.create!(ticker: "ONLYB", name: "Only B")
    shared = Security.create!(ticker: "SHARED", name: "Shared")
    stale_only = Security.create!(ticker: "STALEONLY", name: "Stale Only")

    build = lambda do |provider, security, date, updated_at: Time.current|
      @account.holdings.create!(account_provider: provider, security: security, date: date, qty: 1, price: 10, amount: 10, currency: "USD", updated_at: updated_at)
    end

    stale_first = build.call(first, only_first, Date.current - 2.days)
    stale_only_row = build.call(first, stale_only, Date.current - 2.days)
    kept_first = build.call(first, only_first, Date.current - 1.day)
    kept_second = build.call(second, only_second, Date.current)
    build.call(second, only_second, Date.current - 1.day)
    older_shared = build.call(first, shared, Date.current - 1.day, updated_at: 2.hours.ago)
    newer_shared = build.call(second, shared, Date.current)

    provider_holdings = @account.holdings.where.not(account_provider_id: nil)
    result = provider_holdings.latest_provider_snapshots

    assert_includes result, kept_first
    assert_includes result, kept_second
    assert_includes result, newer_shared
    assert_not_includes result, stale_first
    assert_not_includes result, stale_only_row
    assert_not_includes result, older_shared
    assert_equal 1, result.where(security: only_first).count
    assert_equal [ kept_first.date ], result.where(security: only_first).pluck(:date)
    assert_equal result.pluck(:id).sort, @account.latest_provider_holdings.pluck(:id).sort

    other_account = families(:empty).accounts.create!(name: "Other Brokerage", balance: 0, cash_balance: 0, currency: "USD", accountable: Investment.new)
    other_row = other_account.holdings.create!(security: shared, date: Date.current, qty: 1, price: 10, amount: 10, currency: "USD")

    assert_not_includes @account.latest_provider_holdings, other_row
    assert_empty @account.latest_provider_holdings(other_account.holdings).pluck(:id)
  end

  private
    def sql_statements(&block)
      statements = []
      callback = ->(*, payload) { statements << payload[:sql] unless payload[:name] == "SCHEMA" }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &block)
      statements
    end

    # A fifo position reported in CHF, today, of one lot per [currency, qty,
    # unit cost, days ago acquired (three by default)].
    def fifo_franc_holding(lots, ticker: "FIFOX")
      @account.update!(cost_basis_method: "fifo")
      security = create_security(ticker, prices: [ { date: Date.current, price: 30 } ])
      lots.each do |currency, qty, unit_cost, days_ago|
        day = (days_ago || 3).days.ago.to_date
        buy = create_trade(security, account: @account, qty: qty, price: unit_cost, date: day)
        HoldingLot.create!(account: @account, security: security, source_entry: buy, qty: qty, unit_cost: unit_cost, currency: currency, acquired_on: day)
      end
      qty = lots.sum { |lot| lot[1] }
      @account.holdings.create!(security: security, date: Date.current, qty: qty, price: 30, amount: qty * 30, currency: "CHF")
    end

    # The holding's fifo figure on its own and from a batch.
    def fifo_costs(holding)
      batched = Holding.find(holding.id)
      Holding.preload_avg_costs([ batched ])
      [ Holding.find(holding.id).avg_cost, batched.avg_cost ].map { |cost| amount_and_currency(cost) }
    end

    def amount_and_currency(money)
      money && [ money.amount, money.currency.iso_code ]
    end

    def assert_cost(expected, actual, message)
      expected.nil? ? assert_nil(actual, message) : assert_equal(expected, actual, message)
    end

    # Lets the first holding write land and makes the next one miss, as when
    # that row is deleted mid-write, so the raise has a real write to undo.
    def assert_first_holding_write_rolled_back(&block)
      original = Holding.method(:_update_record)
      moved_id = before = nil
      miss_second = ->(values, constraints) do
        return 0 if moved_id
        moved_id = constraints.values.first
        before = holding_columns(moved_id)
        original.call(values, constraints)
      end

      assert_raises(ActiveRecord::RecordNotSaved) { Holding.stub(:_update_record, miss_second, &block) }

      assert moved_id, "expected one holding write to land before the miss"
      assert_equal before, holding_columns(moved_id), "the holding written before the miss was not rolled back"
    end

    def holding_columns(id)
      Holding.where(id: id).pick(:security_id, :security_locked, :provider_security_id)
    end

    def load_holdings
      security1 = create_security("AMZN", prices: [
        { date: 1.day.ago.to_date, price: 212.00 },
        { date: Date.current, price: 216.00 }
      ])

      security2 = create_security("NVDA", prices: [
        { date: 1.day.ago.to_date, price: 128.00 },
        { date: Date.current, price: 124.00 }
      ])

      create_holding(security1, 1.day.ago.to_date, 10)
      amzn = create_holding(security1, Date.current, 15)

      create_holding(security2, 1.day.ago.to_date, 5)
      nvda = create_holding(security2, Date.current, 30)

      [ amzn, nvda ]
    end

    # Holding::ReverseCalculatorTest's opening-shares history: buy 10, move 5
    # in, sell 15, rebuy 8 at 150. A holding of `qty` today, with no basis.
    def opening_shares_holding(qty:)
      security = create_security("OPEN", prices: [ { date: Date.current, price: 160 } ])
      create_trade(security, account: @account, qty: 10, price: 100, date: 12.days.ago.to_date)
      transfer_in = create_trade(security, account: @account, qty: 5, price: 120, date: 9.days.ago.to_date)
      transfer_in.entryable.update!(investment_activity_label: Trade::TRANSFER_LABEL)
      create_trade(security, account: @account, qty: -15, price: 130, date: 6.days.ago.to_date)
      create_trade(security, account: @account, qty: 8, price: 150, date: 3.days.ago.to_date)

      @account.holdings.create!(security: security, date: Date.current, qty: qty, price: 160,
                                amount: qty * 160, currency: "USD", cost_basis: nil)
    end

    def create_holding(security, date, qty)
      price = Security::Price.find_by(date: date, security: security).price

      @account.holdings.create! \
        date: date,
        security: security,
        qty: qty,
        price: price,
        amount: qty * price,
        currency: "USD"
    end

    # A coin bought elsewhere at one price and moved in at another was never
    # bought here, so counting the day it arrived as its cost reports a gain of
    # zero on a position that may have doubled.
    test "an internal movement does not set the cost basis" do
      holding = holdings(:one)

      Trade::INTERNAL_MOVEMENT_LABELS.each do |label|
        holding.account.trades.each { |trade| trade.update!(investment_activity_label: label) }

        assert_nil holding.avg_cost,
          "a position moved by #{label} has no cost basis this app can know"
      end
    end

    # `!=` is NULL for an unlabelled row, so a naive exclusion drops the ordinary
    # purchases that carry no label — which is most of them.
    test "an unlabelled purchase still sets it" do
      holding = holdings(:one)
      holding.account.trades.each { |t| t.update!(investment_activity_label: nil) }

      assert_not_nil holding.avg_cost
    end

    # Averaging the purchases alone and applying that to every unit is the same
    # fabrication in a quieter form.
    test "a position mixing a purchase and a transfer has no knowable cost" do
      holding = holdings(:one)
      holding.account.trades.each { |t| t.update!(investment_activity_label: "Buy") }

      holding.account.entries.create!(
        date: holding.date - 1,
        name: "Received 1 unit",
        amount: -100,
        currency: holding.currency,
        entryable: Trade.new(
          security: holding.security,
          qty: 1,
          price: 100,
          currency: holding.currency,
          investment_activity_label: Trade::TRANSFER_LABEL
        )
      )

      assert_nil holding.avg_cost
    end

    # A figure the user typed is theirs, not ours to discard: they are saying
    # what the position cost them, which is exactly what the app cannot work
    # out on its own for a transfer.
    test "a cost basis the user set survives a transfer" do
      holding = holdings(:one)
      holding.account.trades.each { |t| t.update!(investment_activity_label: Trade::TRANSFER_LABEL) }
      holding.update_columns(cost_basis: 100, cost_basis_source: "manual")

      assert_equal 100, holding.reload.avg_cost.amount.to_d
    end

    test "a purchase still sets it" do
        holding = holdings(:one)
        holding.account.trades.each { |t| t.update!(investment_activity_label: "Buy") }

        assert_not_nil holding.avg_cost
      end

    test "weight stays finite for a short holding when the balance and holdings are not positive" do
      account = families(:empty).accounts.create!(name: "Short only", balance: 0, cash_balance: 0, currency: "USD", accountable: Investment.new)
      holding = account.holdings.create!(security: Security.create!(ticker: "SHRT", name: "Short"), date: Date.current,
                                         qty: 1, price: 1, amount: 1, currency: "USD")
      holding.update_columns(qty: -1, price: 500, amount: -500)

      assert_equal 1, holding.reload.weight
    end
end
