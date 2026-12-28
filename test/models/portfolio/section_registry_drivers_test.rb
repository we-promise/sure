require "test_helper"

class Portfolio::SectionRegistryDriversTest < ActiveSupport::TestCase
  setup do
    @family = families(:dylan_family)
    @period = Period.last_30_days
    @statement = InvestmentStatement.new(@family, user: users(:family_admin))
  end

  # Portfolio::Drivers reports fees as a positive amount that reduces the
  # change, so a table printing it as given would not add up to its last row.
  test "fees are signed against the change, so the rows add up" do
    contributions = section(change: 150, external_net: 100, income: 30, fees: 20, market: 40)[:locals][:contributions]

    assert_equal [ [ :external_net, 100 ], [ :income, 30 ], [ :fees, -20 ], [ :market, 40 ] ], contributions
    assert_equal 150, contributions.sum(&:last)
  end

  test "every driver that moved the value is listed, in the order of the identity" do
    amounts = { external_net: 1, composition: 2, income: 3, fees: 4, market: 5, revaluations: 6, fx_effect: 7, unexplained: 8 }

    assert_equal amounts.keys, section(**amounts)[:locals][:contributions].map(&:first)
  end

  test "the section shows once one driver moved the value, and hides when none did" do
    assert_not section[:visible]
    assert section(market: 5)[:visible]
    assert_equal [ [ :market, 5 ] ], section(market: 5)[:locals][:contributions]
  end

  # Converting day by day leaves fractions of a cent, and a "$0.00" row in
  # green or red says nothing. Half a unit prints as one.
  test "a driver that would print as zero in the family currency has no row" do
    { "USD" => [ "0.004", "0.005" ], "JPY" => [ "0.4", "0.5" ] }.each do |currency, (dust, shown)|
      @family.update!(currency: currency)

      assert_equal [ :market ], section(market: 90, fx_effect: dust, fees: dust)[:locals][:contributions].map(&:first), currency
      assert_equal [ :market, :fx_effect ], section(market: 90, fx_effect: "-#{shown}")[:locals][:contributions].map(&:first), currency
      assert_not section(fx_effect: dust)[:visible], currency
    end
  end

  # A residue below one unit of the currency's smallest denomination is
  # rounding. Read at Portfolio::Drivers.tolerance_for, on both sides of it.
  test "an unexplained gap is listed only above the family currency's tolerance" do
    { "USD" => { "0.004" => true, "0.01" => true, "-0.01" => true, "0.011" => false, "-0.011" => false },
      "JPY" => { "0.3" => true, "1" => true, "1.1" => false } }.each do |currency, cases|
      @family.update!(currency: currency)
      cases.each do |gap, reconciles|
        drivers = section(market: 90, unexplained: gap)

        assert_equal reconciles, drivers[:locals][:reconciles], "#{gap} #{currency}"
        assert_equal reconciles, drivers[:locals][:contributions].map(&:first).exclude?(:unexplained), "#{gap} #{currency}"
      end
    end
  end

  test "the drivers come from the page's one computation" do
    performance = Portfolio::Performance.new(family: @family, account_ids: [], period: @period)
    @statement.expects(:performance).with(period: @period).returns(performance).once
    # The income section also reads the twelve months to as_of.
    @statement.stubs(:performance).with { |period:| period != @period }.returns(performance)

    assert_same performance.drivers, registry_section[:locals][:drivers]
  end

  private
    def section(**amounts)
      zero = { value_open: 0, value_close: 0, change: 0, external_net: 0, composition: 0, income: 0, fees: 0,
               market: 0, revaluations: 0, fx_effect: 0, unexplained: 0 }
      drivers = zero.merge(amounts).transform_values { |amount| BigDecimal(amount.to_s) }.merge(unvalued_journal_days: 0)
      performance = Portfolio::Performance.new(family: @family, account_ids: [], period: @period)
      performance.stubs(:drivers).returns(drivers)
      @statement.stubs(:performance).returns(performance)
      registry_section
    end

    def registry_section
      Portfolio::SectionRegistry.new(statement: @statement, period: @period, as_of: Date.current, user: users(:family_admin))
        .sections.find { |section| section[:key] == "drivers" }
    end
end
