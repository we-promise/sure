require "test_helper"

class EquityVest::ScheduleTest < ActiveSupport::TestCase
  setup do
    @account = accounts(:investment)
    @account.investment.update!(subtype: "stock_plan")
    @grant = @account.equity_grants.create!(ticker: "ACME")
  end

  test "adds one vest when no count is given" do
    schedule = build(vest_date: "2026-03-15", units: "20.5", count: "", every_months: "")

    assert schedule.save
    assert_equal [ [ Date.new(2026, 3, 15), BigDecimal("20.5") ] ], @grant.vests.reload.pluck(:vest_date, :units)
    assert_equal [ 1, 0 ], [ schedule.added, schedule.skipped ]
  end

  test "a schedule from the 31st returns to it after a shorter month" do
    assert build(vest_date: "2026-01-31", units: 1, count: 3, every_months: 1).save

    assert_equal [ Date.new(2026, 1, 31), Date.new(2026, 2, 28), Date.new(2026, 3, 31) ], @grant.vests.reload.pluck(:vest_date)
  end

  test "keeps what a date's existing vest recorded" do
    recorded = @grant.vests.create!(vest_date: Date.new(2026, 3, 15), units: 60, units_withheld: 25, net_proceeds: 5000)

    schedule = build(vest_date: "2026-03-15", units: 10, count: 2, every_months: 3)

    assert schedule.save
    assert_equal [ 1, 1 ], [ schedule.added, schedule.skipped ]
    assert_equal [ 60, 25, 5000 ], [ recorded.reload.units, recorded.units_withheld, recorded.net_proceeds ]
  end

  test "refuses what it can't schedule, and adds nothing" do
    good = { vest_date: "2026-03-15", units: "20", count: "4", every_months: "3" }

    [ [ :vest_date, "" ], [ :units, "0" ], [ :units, "0.0000001" ], [ :count, "121" ], [ :count, "2.9" ], [ :every_months, "" ], [ :every_months, "1.5" ], [ :equity_grant_id, "" ] ].each do |field, value|
      schedule = build(**good, field => value)
      assert_not schedule.save, "#{field} #{value.inspect} should be refused"
    end
    assert_empty @grant.vests.reload
    assert build(**good, count: "120", every_months: "1").save
  end

  test "refuses vests after the grant was forfeited, and says so" do
    @grant.update!(forfeited_on: Date.new(2026, 6, 15))

    late = build(vest_date: "2026-03-15", units: "20", count: "3", every_months: "3")
    assert_not late.save
    assert_match "forfeited on June 15, 2026", late.errors.full_messages.sole
    assert_empty @grant.vests.reload

    assert build(vest_date: "2026-03-15", units: "20", count: "2", every_months: "3").save
  end

  test "refuses them too when the grant was forfeited while the schedule was being saved" do
    schedule = build(vest_date: "2026-03-15", units: "20")
    assert schedule.valid?
    EquityGrant.find(@grant.id).update!(forfeited_on: Date.new(2026, 1, 15))

    assert_not schedule.save
    assert_match "forfeited on January 15, 2026", schedule.errors.full_messages.sole
    assert_empty @grant.vests.reload
  end

  test "refuses them when the grant was moved to another account while the schedule was being saved" do
    schedule = build(vest_date: "2026-03-15", units: "20")
    assert schedule.valid?
    other = @account.family.accounts.create!(name: "Other plan", balance: 0, currency: "USD", accountable: Investment.new(subtype: "stock_plan"))
    EquityGrant.find(@grant.id).update!(account: other)

    assert_not schedule.save
    assert_equal [ :grant ], schedule.errors.attribute_names
    assert_empty @grant.vests.reload
  end

  test "refuses them when the grant was deleted while the schedule was being saved" do
    schedule = build(vest_date: "2026-03-15", units: "20")
    assert schedule.valid?
    EquityGrant.find(@grant.id).destroy!

    assert_not schedule.save
    assert_equal [ :grant ], schedule.errors.attribute_names
  end

  private
    def build(**attributes)
      EquityVest::Schedule.new(account: @account, equity_grant_id: @grant.id, **attributes)
    end
end
