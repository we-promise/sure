require "test_helper"

class Portfolio::RebalancePlanTest < ActiveSupport::TestCase
  SELLING = %w[sell_to_rebalance hybrid].freeze

  setup do
    @family = families(:empty) # USD
    @statement = InvestmentStatement.new(@family, user: nil)
  end

  test "cash-flow only buys the underweight class with the new cash and sells nothing" do
    hold equity: 70_000, fixed_income: 30_000

    assert_plan [ [ "fixed_income", :buy, 1_000 ] ], plan("cash_flow", cash: 1_000)
  end

  test "cash-flow only never sells, whatever the cash or the drift" do
    hold equity: 70_000, fixed_income: 20_000, real_estate: 10_000

    [ 0, 0.01, 4_000, 1_000_000 ].each do |cash|
      Portfolio::RebalancePlan::STOPS.each do |stop_at|
        rows = plan("cash_flow", cash: cash, stop_at: stop_at).rows
        assert_empty rows.reject { |row| row.side == :buy }, "cash #{cash}, stop at #{stop_at}"
      end
    end
  end

  test "cash-flow only with no cash to spend has nothing to do" do
    hold equity: 70_000, fixed_income: 30_000

    assert_empty plan("cash_flow", cash: 0).rows
  end

  # Shortfalls of 11,000 and 5,500 with 6,000 to spend.
  test "cash-flow only splits the cash in proportion to how far below target each class is" do
    hold equity: 70_000, fixed_income: 17_000, real_estate: 7_000

    assert_plan [ [ "fixed_income", :buy, 4_000 ], [ "real_estate", :buy, 2_000 ] ],
                plan("cash_flow", cash: 6_000, targets: { equity: 59.5, fixed_income: 28, real_estate: 12.5 })
  end

  test "sell to rebalance lands every class at target" do
    hold equity: 70_000, fixed_income: 30_000

    assert_plan [ [ "equity", :sell, 10_000 ], [ "fixed_income", :buy, 10_000 ] ], plan("sell_to_rebalance")
  end

  test "hybrid spends the new cash and sells only the rest" do
    hold equity: 70_000, fixed_income: 30_000

    assert_plan [ [ "equity", :sell, 7_600 ], [ "fixed_income", :buy, 11_600 ] ], plan("hybrid", cash: 4_000)
  end

  # 70,000 is 60% of 116,666.67, so that much cash is the least that needs no sale.
  test "hybrid sells nothing once the cash closes every gap" do
    hold equity: 70_000, fixed_income: 30_000

    assert_plan [ [ "fixed_income", :buy, 16_666.67 ] ], plan("hybrid", cash: 16_666.67)
    assert_plan [ [ "equity", :sell, 0.01 ], [ "fixed_income", :buy, 16_666.66 ] ], plan("hybrid", cash: 16_666.65)
  end

  test "a held class with no target is sold whole, and a targeted class not held is bought" do
    hold equity: 60_000, alternative_investment: 40_000

    assert_plan [ [ "alternative_investment", :sell, 40_000 ], [ "fixed_income", :buy, 40_000 ] ], plan("sell_to_rebalance")
  end

  test "untargeted account cash is deployed before anything is sold, and never as a sale" do
    hold equity: 70_000, fixed_income: 30_000, cash: 5_000

    assert_plan [ [ "liquidity", :deploy, 5_000 ], [ "equity", :sell, 7_000 ], [ "fixed_income", :buy, 12_000 ] ], plan("hybrid")
    assert_plan [ [ "liquidity", :deploy, 5_000 ], [ "fixed_income", :buy, 5_000 ] ], plan("cash_flow")
  end

  test "account cash over its own target is deployed down to it" do
    hold equity: 60_000, fixed_income: 25_000, cash: 15_000

    assert_plan [ [ "liquidity", :deploy, 5_000 ], [ "fixed_income", :buy, 5_000 ] ],
                plan("sell_to_rebalance", targets: { equity: 60, fixed_income: 30, liquidity: 10 })
  end

  # A provider can class a fund as liquidity. It is money only once sold.
  test "a money market fund is sold, not deployed, and cash-flow only leaves it alone" do
    hold equity: 60_600, fixed_income: 29_400, liquidity: 10_000

    assert_empty plan("cash_flow").rows
    assert_plan [ [ "fixed_income", :buy, 1_000 ] ], plan("cash_flow", cash: 1_000)
    assert_plan [ [ "liquidity", :sell, 10_000 ], [ "equity", :sell, 600 ], [ "fixed_income", :buy, 10_600 ] ], plan("hybrid")
  end

  test "account cash is deployed before a money market fund beside it is sold" do
    hold equity: 60_000, fixed_income: 25_000, liquidity: 12_000, cash: 3_000

    assert_plan [ [ "liquidity", :deploy, 3_000 ], [ "fixed_income", :buy, 3_000 ] ], plan("cash_flow")
    assert_plan [ [ "liquidity", :deploy, 3_000 ], [ "liquidity", :sell, 12_000 ], [ "fixed_income", :buy, 15_000 ] ], plan("hybrid")
    assert_plan [ [ "liquidity", :deploy, 3_000 ], [ "liquidity", :sell, 2_000 ], [ "fixed_income", :buy, 5_000 ] ],
                plan("hybrid", targets: { equity: 60, fixed_income: 30, liquidity: 10 })
  end

  # Fixed income needs 4,000 to reach its band. Liquidity is 1,000 over target
  # and equity and real estate 4,000 over each, all three in band.
  test "to the band edge, a money market fund is sold alongside the other classes over target" do
    hold equity: 54_000, real_estate: 24_000, fixed_income: 11_000, liquidity: 11_000
    targets = { equity: 50, real_estate: 20, fixed_income: 20, liquidity: 10 }

    assert_plan [ [ "equity", :sell, 1_777.78 ], [ "real_estate", :sell, 1_777.78 ], [ "liquidity", :sell, 444.44 ], [ "fixed_income", :buy, 4_000 ] ],
                plan("hybrid", stop_at: "band_edge", targets: targets)
    assert_empty plan("cash_flow", stop_at: "band_edge", targets: targets).rows
  end

  # Liquidity gives up 2,000 to reach its band and fixed income needs 10,000, so
  # 8,000 more is freed: any cash left first, then in proportion to what equity,
  # real estate (4,000 each) and liquidity still hold over target.
  test "to the band edge, cash already deployed is not counted twice" do
    targets = { equity: 50, real_estate: 20, fixed_income: 20, liquidity: 10 }

    hold equity: 54_000, real_estate: 24_000, fixed_income: 5_000, liquidity: 14_000, cash: 3_000
    assert_plan [ [ "liquidity", :deploy, 3_000 ], [ "liquidity", :sell, 2_333.33 ], [ "equity", :sell, 2_333.34 ], [ "real_estate", :sell, 2_333.33 ], [ "fixed_income", :buy, 10_000 ] ],
                plan("hybrid", stop_at: "band_edge", targets: targets)

    reset_portfolio
    hold equity: 54_000, real_estate: 24_000, fixed_income: 5_000, liquidity: 16_000, cash: 1_000
    assert_plan [ [ "liquidity", :deploy, 1_000 ], [ "liquidity", :sell, 4_076.92 ], [ "equity", :sell, 2_461.54 ], [ "real_estate", :sell, 2_461.54 ], [ "fixed_income", :buy, 10_000 ] ],
                plan("hybrid", stop_at: "band_edge", targets: targets)
  end

  # The first plan goes to target (a band of 0), the second to the band's edge.
  test "to the band edge, a fund is sold only for what the cash does not cover" do
    hold equity: 60_000, fixed_income: 20_000, liquidity: 18_000, cash: 2_000

    assert_plan [ [ "liquidity", :deploy, 2_000 ], [ "liquidity", :sell, 3_000 ], [ "fixed_income", :buy, 5_000 ] ],
                plan("hybrid", stop_at: "band_edge", targets: { equity: 60, fixed_income: 25, liquidity: 15 }, band: 0)
    assert_plan [ [ "liquidity", :deploy, 2_000 ], [ "liquidity", :sell, 5_000 ], [ "fixed_income", :buy, 7_000 ] ],
                plan("hybrid", stop_at: "band_edge", targets: { equity: 60, fixed_income: 32, liquidity: 8 })
  end

  # The app keeps euros in a dollar account as a cash position. Spending them
  # takes an exchange, not a sale.
  test "a cash position in another currency is cash" do
    hold equity: 60_000, fixed_income: 30_000
    account = @family.accounts.first
    account.update!(balance: 100_000)
    ExchangeRate.create!(from_currency: "EUR", to_currency: "USD", date: Date.current, rate: 2)
    Holding.create!(account: account, security: Security.cash_for(account, currency: "EUR"), date: Date.current, qty: 5_000, price: 1, amount: 5_000, currency: "EUR")
    @statement = InvestmentStatement.new(@family, user: nil)

    assert_plan [ [ "liquidity", :deploy, 10_000 ], [ "fixed_income", :buy, 10_000 ] ], plan("cash_flow")
  end

  test "account cash under its target is built up like any other class" do
    hold equity: 100_000

    assert_plan [ [ "equity", :sell, 10_000 ], [ "liquidity", :buy, 10_000 ] ],
                plan("sell_to_rebalance", targets: { equity: 90, liquidity: 10 })
  end

  test "the nearest band edge stops at the band" do
    hold equity: 70_000, fixed_income: 30_000

    assert_plan [ [ "equity", :sell, 5_000 ], [ "fixed_income", :buy, 5_000 ] ],
                plan("sell_to_rebalance", stop_at: "band_edge")
  end

  # The band edge is inside the band, so there is nothing to bring back.
  test "at the band edge nothing trades, one unit past it does" do
    hold equity: 65_000, fixed_income: 35_000
    assert_empty plan("sell_to_rebalance", stop_at: "band_edge").rows

    hold equity: 0.02
    assert_plan [ [ "equity", :sell, 0.01 ], [ "fixed_income", :buy, 0.01 ] ],
                plan("sell_to_rebalance", stop_at: "band_edge")
  end

  # Only equity is outside its band; the 5,000 it gives up still has to go
  # somewhere, and both other classes are 5,000 below target.
  test "to the band edge, what a sale frees goes to the classes below target" do
    hold equity: 70_000, fixed_income: 20_000, real_estate: 10_000

    assert_plan [ [ "equity", :sell, 5_000 ], [ "fixed_income", :buy, 2_500 ], [ "real_estate", :buy, 2_500 ] ],
                plan("sell_to_rebalance", stop_at: "band_edge", targets: { equity: 60, fixed_income: 25, real_estate: 15 })
  end

  # Fixed income needs 5,000 to reach its band. Equity and account cash are
  # both 5,000 over target but in band, and cash goes first.
  test "to the band edge, a class short of its band draws on account cash before a sale" do
    hold equity: 65_000, fixed_income: 20_000, cash: 15_000
    targets = { equity: 60, fixed_income: 30, liquidity: 10 }

    assert_plan [ [ "liquidity", :deploy, 5_000 ], [ "fixed_income", :buy, 5_000 ] ],
                plan("hybrid", stop_at: "band_edge", targets: targets)
    assert_plan [ [ "liquidity", :deploy, 5_000 ], [ "equity", :sell, 2_000 ], [ "fixed_income", :buy, 7_000 ] ],
                plan("hybrid", stop_at: "band_edge", targets: targets, band: 3)
    assert_plan [ [ "liquidity", :deploy, 5_000 ], [ "fixed_income", :buy, 5_000 ] ],
                plan("cash_flow", stop_at: "band_edge", targets: targets, band: 3)
  end

  test "to the band edge, a class short of its band takes no more account cash than it needs" do
    hold equity: 58_000, fixed_income: 24_000, cash: 18_000

    assert_plan [ [ "liquidity", :deploy, 1_000 ], [ "fixed_income", :buy, 1_000 ] ],
                plan("hybrid", stop_at: "band_edge", targets: { equity: 56, fixed_income: 30, liquidity: 14 })
  end

  # Every other class is over target but in band. Fixed income needs 4,000:
  # 1,000 of account cash, then the rest from the two classes sold, 4,000 over each.
  test "to the band edge, what account cash cannot cover is sold from classes over target" do
    hold equity: 54_000, real_estate: 24_000, fixed_income: 11_000, cash: 11_000

    assert_plan [ [ "liquidity", :deploy, 1_000 ], [ "equity", :sell, 1_500 ], [ "real_estate", :sell, 1_500 ], [ "fixed_income", :buy, 4_000 ] ],
                plan("hybrid", stop_at: "band_edge", targets: { equity: 50, real_estate: 20, fixed_income: 20, liquidity: 10 })
  end

  # Fixed income needs 4,000 to reach its band, which is all the new cash.
  test "to the band edge, new cash that is enough leaves account cash alone" do
    hold equity: 62_400, fixed_income: 22_000, cash: 15_600

    assert_plan [ [ "fixed_income", :buy, 4_000 ] ],
                plan("hybrid", cash: 4_000, stop_at: "band_edge", targets: { equity: 60, fixed_income: 30, liquidity: 10 })
  end

  # 65% of 100.01 is 65.0065 and 25% is 25.0025: a class stops at the last
  # whole cent inside its band, not the first one past it.
  test "to the band edge, a class lands inside its band when the edge is not a whole cent" do
    hold equity: 70.01, fixed_income: 20, real_estate: 10
    sold = plan("hybrid", stop_at: "band_edge", targets: { equity: 60, fixed_income: 25, real_estate: 15 }).rows.first
    assert_equal [ "equity", :sell, 5.01.to_d ], [ sold.bucket, sold.side, sold.amount.amount ]

    reset_portfolio
    hold equity: 54, fixed_income: 24, real_estate: 22.01
    bought = plan("hybrid", stop_at: "band_edge", targets: { equity: 50, fixed_income: 30, real_estate: 20 }).rows.last
    assert_equal [ "fixed_income", :buy, 1.01.to_d ], [ bought.bucket, bought.side, bought.amount.amount ]
  end

  test "left out, cash is nothing and every class goes to its target" do
    hold equity: 70_000, fixed_income: 30_000
    drift = Portfolio::Drift.new(@statement, Portfolio::AllocationTargets.new(weights: { equity: 60, fixed_income: 40 }))

    assert_plan [ [ "equity", :sell, 10_000 ], [ "fixed_income", :buy, 10_000 ] ], Portfolio::RebalancePlan.new(drift, strategy: "hybrid")
  end

  # Of 104,000, fixed income needs 2,000 to reach its band. The other 2,000 is
  # split over what is then missing to target: 3,120 and 1,040.
  test "to the band edge, new cash lifts a class into its band before topping up the rest" do
    hold equity: 64_560, fixed_income: 24_000, real_estate: 11_440

    assert_plan [ [ "fixed_income", :buy, 3_500 ], [ "real_estate", :buy, 500 ] ],
                plan("cash_flow", cash: 4_000, stop_at: "band_edge", targets: { equity: 60, fixed_income: 28, real_estate: 12 }, band: 3)
  end

  test "the cent left over by an uneven split is not lost" do
    hold alternative_investment: 100

    rows = plan("sell_to_rebalance", targets: { equity: "33.4", fixed_income: "33.3", real_estate: "33.3" }).rows
    assert_equal 100, rows.select { |row| row.side == :buy }.sum { |row| row.amount.amount }

    rows = plan("sell_to_rebalance", cash: 0.01, targets: { equity: "33.4", fixed_income: "33.3", real_estate: "33.3" }).rows
    assert_equal 100.01.to_d, rows.select { |row| row.side == :buy }.sum { |row| row.amount.amount }
  end

  test "a portfolio as close to target as whole cents allow is left alone" do
    hold equity: 50, fixed_income: 50.01

    assert_empty plan("sell_to_rebalance", targets: { equity: 50, fixed_income: 50 }).rows
  end

  test "a zero-decimal currency plans in whole units" do
    @family.update!(currency: "JPY")
    hold alternative_investment: 100

    rows = plan("sell_to_rebalance", cash: 1, targets: { equity: 50, fixed_income: 30, real_estate: 20 }).rows

    assert_equal [ [ "alternative_investment", :sell, 100 ], [ "equity", :buy, 51 ], [ "fixed_income", :buy, 30 ], [ "real_estate", :buy, 20 ] ],
                 rows.map { |row| [ row.bucket, row.side, row.amount.amount ] }.sort_by(&:first)
    assert_equal [ "JPY" ], rows.map { |row| row.amount.currency.iso_code }.uniq
  end

  test "a three-decimal currency plans in thousandths" do
    @family.update!(currency: "KWD")
    hold alternative_investment: 0.005

    assert_plan [ [ "alternative_investment", :sell, 0.005 ], [ "equity", :buy, 0.003 ], [ "fixed_income", :buy, 0.002 ] ], plan("hybrid")
  end

  # 40.01 ZAR at 0.33 is 13.2033 USD.
  test "a held amount finer than a cent is never oversold" do
    hold equity: 10
    hold_foreign "ZAR", alternative_investment: 40.01
    ExchangeRate.create!(from_currency: "ZAR", to_currency: "USD", date: Date.current, rate: 0.33)

    sold = plan("sell_to_rebalance", targets: { equity: 100 }).rows.find { |row| row.side == :sell }

    assert_equal "alternative_investment", sold.bucket
    assert_equal 13.20.to_d, sold.amount.amount
  end

  # Rounded to the nearest cent it would sell 13.21, more than is held.
  test "a held amount past half a cent is rounded down too" do
    hold equity: 10, alternative_investment: 13.2067

    sold, bought = plan("sell_to_rebalance", targets: { equity: 100 }).rows

    assert_equal [ "alternative_investment", :sell, 13.20.to_d ], [ sold.bucket, sold.side, sold.amount.amount ]
    assert_equal [ "equity", :buy, 13.20.to_d ], [ bought.bucket, bought.side, bought.amount.amount ]
  end

  # Together the two make 23.2134: less the 10.00 of cash, 13.21 of the fund.
  test "a fund beside account cash is not oversold by the fractions of both" do
    hold equity: 10, liquidity: 13.2067, cash: 10.0067

    assert_plan [ [ "liquidity", :deploy, 10 ], [ "liquidity", :sell, "13.20" ], [ "equity", :buy, "23.20" ] ],
                plan("sell_to_rebalance", targets: { equity: 100 })
  end

  # Counted apart, the fund and the cash make 9.99, and a class is sold to add a cent.
  test "a fund and cash that make a whole cent together leave an on-target portfolio alone" do
    hold equity: 60, fixed_income: 30, liquidity: 5.005, cash: 4.995

    Portfolio::RebalancePlan::STRATEGIES.each do |strategy|
      assert_plan [], plan(strategy, targets: { equity: 60, fixed_income: 30, liquidity: 10 })
    end
  end

  # Liquidity counts as 40.41 and can give up 40.40; no other class makes up the cent.
  test "to the band edge, the cent a fund and cash cannot give up is not sold from another class" do
    hold equity: 24.53, fixed_income: 17.26, real_estate: 35.11, liquidity: 0.6546, cash: 39.7564

    sold = plan("hybrid", stop_at: "band_edge", band: "0.01", targets: { equity: "74.83", fixed_income: "13.34", real_estate: "11.83" })
             .rows.select { |row| row.side == :sell }.to_h { |row| [ row.bucket, row.amount.amount ] }

    assert_equal 1.61.to_d, sold["fixed_income"]
    assert_equal 0.65.to_d, sold["liquidity"]
  end

  test "new cash finer than a cent is rounded down, never spent past" do
    hold equity: 60, fixed_income: 40

    assert_equal 10.99.to_d, plan("cash_flow", cash: "10.999").rows.sum { |row| row.amount.amount }
  end

  # Every plan reconciles to the cent, sells no more than is held, and leaves
  # each class at its target, or inside its band when that is all it aims for.
  test "buys equal the new cash plus what is deployed and sold, in every plan" do
    portfolios = [
      { equity: 33_333.33, fixed_income: 12_345.67, real_estate: 7_777.77, alternative_investment: 1_111.11, cash: 5_432.10 },
      { equity: 0.03, fixed_income: 0.02, cash: 0.02 },
      { equity: 101.01, commodity: 0.01, unclassified: 55.55, cash: 900 },
      { equity: 40.01, fixed_income: 7.77, liquidity: 333.35, cash: 12.34 }
    ]
    weights = { equity: "41.7", fixed_income: "28.65", real_estate: "17.15", liquidity: "12.5" }

    portfolios.each do |amounts|
      reset_portfolio
      hold(**amounts)
      held = amounts.except(:cash, :unclassified).stringify_keys.transform_values(&:to_d)
      held["liquidity"] = held.fetch("liquidity", 0) + amounts[:cash].to_d

      Portfolio::RebalancePlan::STRATEGIES.product(Portfolio::RebalancePlan::STOPS, [ 0, "0.01", "333.33", "250000" ]).each do |strategy, stop_at, cash|
        context = [ amounts, strategy, stop_at, cash ].inspect
        rows = plan(strategy, cash: cash, stop_at: stop_at, targets: weights).rows
        by_side = rows.group_by(&:side).transform_values { |side| side.sum { |row| row.amount.amount } }
        by_side.default = 0

        assert_equal cash.to_d + by_side[:deploy] + by_side[:sell], by_side[:buy], context
        assert_equal rows.uniq { |row| [ row.bucket, row.side ] }, rows, context
        assert rows.all? { |row| row.amount.amount.positive? && row.amount.amount == row.amount.amount.round(2) }, context
        assert_equal [], rows.select { |row| row.side == :deploy }.map(&:bucket) - [ "liquidity" ], context
        assert_operator by_side[:deploy], :<=, amounts[:cash], context
        assert_equal 0, by_side[:sell], context if strategy == "cash_flow"
        assert_equal amounts[:cash].to_d, by_side[:deploy], context if rows.any? { |row| row.side == :sell && row.bucket == "liquidity" }

        after = held.dup.tap { |result| result.default = 0 }
        rows.each { |row| after[row.bucket] += row.side == :buy ? row.amount.amount : -row.amount.amount }
        assert after.values.none?(&:negative?), context
        next if strategy == "cash_flow"

        total = held.values.sum + cash.to_d
        assert_equal total, after.values.sum, context
        after.each do |bucket, amount|
          target = weights.fetch(bucket.to_sym, 0).to_d
          slack = (stop_at == "band_edge" ? total * 5 / 100 : 0) + 0.01.to_d
          assert_operator (amount - total * target / 100).abs, :<=, slack, "#{bucket}: #{context}"
        end
      end
    end
  end

  # At a fixed total the order the money is spent in cannot change what is sold.
  test "sell to rebalance and hybrid come to the same amounts" do
    hold equity: 65_000, fixed_income: 15_000, alternative_investment: 5_000, liquidity: 10_000, cash: 5_000

    Portfolio::RebalancePlan::STOPS.product([ 0, 4_000 ]).each do |stop_at, cash|
      sell, hybrid = SELLING.map { |strategy| plan(strategy, cash: cash, stop_at: stop_at).rows }
      assert_not_empty sell
      assert_equal sell, hybrid
    end
  end

  test "unclassified holdings are never traded and do not change the plan" do
    hold equity: 70_000, fixed_income: 30_000
    hold unclassified: 50_000

    assert_plan [ [ "equity", :sell, 10_000 ], [ "fixed_income", :buy, 10_000 ] ], plan("sell_to_rebalance")
  end

  test "new cash in an empty portfolio is split by the target weights" do
    assert_plan [ [ "equity", :buy, 600.01 ], [ "fixed_income", :buy, 400 ] ], plan("cash_flow", cash: 1_000.01)
    assert_plan [ [ "equity", :buy, 90 ], [ "liquidity", :buy, 10 ] ], plan("hybrid", cash: 100, targets: { equity: 90, fixed_income: 0, liquidity: 10 })

    nothing = plan("hybrid")
    assert nothing.valid?
    assert_empty nothing.rows
  end

  test "an all-unclassified portfolio plans the new cash and leaves its holdings alone" do
    hold unclassified: 50_000

    assert_plan [ [ "equity", :buy, 600 ], [ "fixed_income", :buy, 400 ] ], plan("hybrid", cash: 1_000)
  end

  test "a missing rate gives no plan and names the currency" do
    ExchangeRate.stubs(:provider).returns(nil)
    hold equity: 70_000, fixed_income: 30_000
    hold_foreign "ZAR", equity: 10_000

    refused = plan("sell_to_rebalance", cash: 1_000)

    assert_empty refused.rows
    assert_equal [ "There is no exchange rate for ZAR, so the plan would leave holdings out" ], refused.errors.full_messages
  end

  test "unset or invalid targets are refused, rather than selling everything" do
    hold equity: 70_000, fixed_income: 30_000

    [ {}, { equity: 60, fixed_income: 39 } ].each do |targets|
      refused = plan("sell_to_rebalance", cash: 1_000, targets: targets)
      assert_empty refused.rows
      assert refused.errors.of_kind?(:base, :no_targets)
    end
    assert_not plan("hybrid", band: "wide").valid?
  end

  test "cash that is negative or not a finite number is refused" do
    hold equity: 70_000, fixed_income: 30_000

    [ -0.01, "", nil, "lots", "NaN", "Infinity", "1e15", "1e40000000" ].each do |cash|
      refused = plan("hybrid", cash: cash)

      assert_empty refused.rows, "cash #{cash.inspect}"
      assert refused.errors.include?(:cash), "cash #{cash.inspect}"
    end
    assert plan("hybrid", cash: 0).valid?
    assert_equal BigDecimal("999999999999999.99"), plan("cash_flow", cash: "999999999999999.99").rows.sum { |row| row.amount.amount }
  end

  test "an unknown strategy or stop is refused" do
    hold equity: 70_000, fixed_income: 30_000

    assert_empty plan("all_in").rows
    assert_empty plan("hybrid", stop_at: "halfway").rows
  end

  private
    def plan(strategy, cash: 0, stop_at: "target", targets: { equity: 60, fixed_income: 40 }, band: 5)
      drift = Portfolio::Drift.new(@statement, Portfolio::AllocationTargets.new(weights: targets, band: band))
      Portfolio::RebalancePlan.new(drift, strategy: strategy, cash: cash, stop_at: stop_at)
    end

    # Within a side the rows follow drift's order, which is not the subject here.
    def assert_plan(expected, plan)
      sides = %i[deploy sell buy]
      actual = plan.rows.map { |row| [ row.bucket, row.side, row.amount.amount ] }

      assert_equal actual.map { |row| sides.index(row[1]) }.sort, actual.map { |row| sides.index(row[1]) }, "deployed, then sold, then bought"
      assert_equal expected.map { |bucket, side, amount| [ bucket, side, amount.to_d ] }.sort_by(&:to_s), actual.sort_by(&:to_s)
    end

    def reset_portfolio
      @family.accounts.destroy_all
      @statement = InvestmentStatement.new(@family.reload, user: nil)
    end

    # One USD account holding one position per class given, plus `cash` as
    # the account's cash (its balance less its holdings).
    def hold(cash: 0, **amounts)
      hold_in(@family.currency, amounts, cash: cash)
    end

    def hold_foreign(currency, **amounts)
      hold_in(currency, amounts)
    end

    def hold_in(currency, amounts, cash: 0)
      account = @family.accounts.create!(name: "Investment #{SecureRandom.hex(3)}", balance: amounts.values.sum + cash, cash_balance: 0,
                                         currency: currency, accountable: Investment.new)
      amounts.each do |asset_class, amount|
        asset_class = nil if asset_class == :unclassified
        security = Security.create!(ticker: "T#{SecureRandom.hex(6)}", exchange_operating_mic: "XNAS", offline: true, asset_class: asset_class&.to_s)
        Holding.create!(account: account, security: security, date: Date.current, qty: 1, price: amount, amount: amount, currency: currency)
      end
      @statement = InvestmentStatement.new(@family, user: nil)
    end
end
