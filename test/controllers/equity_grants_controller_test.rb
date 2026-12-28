require "test_helper"

class EquityGrantsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
    @account = accounts(:investment)
    @account.investment.update!(subtype: "stock_plan")
  end

  test "adds a grant and a repeating vest schedule" do
    post account_equity_grants_url(@account), params: { equity_grant: { ticker: "ACME", grant_identifier: "RS1", grant_date: "2025-03-01", total_units: "240", grant_type: "rsu" } }
    grant = @account.equity_grants.find_by!(grant_identifier: "RS1")

    post account_equity_vests_url(@account), params: { equity_vest: { equity_grant_id: grant.id, vest_date: "2026-03-15", units: "20", every_months: "3", count: "4" } }

    assert_equal [ Date.new(2026, 3, 15), Date.new(2026, 6, 15), Date.new(2026, 9, 15), Date.new(2026, 12, 15) ], grant.vests.reload.map(&:vest_date)
    assert_redirected_to account_url(@account, tab: "grants")
  end

  test "adding a vest on a date that has one keeps the existing details" do
    grant = @account.equity_grants.create!(ticker: "ACME")
    grant.vests.create!(vest_date: Date.new(2026, 3, 15), units: 60, units_withheld: 25, net_proceeds: 5000)

    post account_equity_vests_url(@account), params: { equity_vest: { equity_grant_id: grant.id, vest_date: "2026-03-15", units: "10" } }

    vest = grant.vests.reload.sole
    assert_equal [ 60, 25, 5000 ], [ vest.units, vest.units_withheld, vest.net_proceeds ]
  end

  test "forfeits a grant's remaining units" do
    grant = @account.equity_grants.create!(ticker: "ACME")

    post forfeit_equity_grant_url(grant)

    assert_equal Date.current, grant.reload.forfeited_on
  end

  test "only stock plan accounts have a grants tab" do
    get account_url(@account, tab: "grants")
    assert_select "[data-testid='grants-tab']"

    @account.investment.update!(subtype: "brokerage")
    get account_url(@account)
    assert_select "[data-testid='grants-tab']", count: 0
  end

  test "the grants tab lists upcoming and past vests" do
    grant = @account.equity_grants.create!(ticker: "ACME", grant_identifier: "RS1")
    grant.vests.create!(vest_date: Date.current + 30, units: 10)
    grant.vests.create!(vest_date: Date.current - 30, units: 12, net_proceeds: 1500)

    get account_url(@account, tab: "grants")

    assert_response :success
    assert_select "[data-testid='grants-tab']", text: /RS1/
  end

  test "deletes a grant with its vests" do
    grant = @account.equity_grants.create!(ticker: "ACME")
    grant.vests.create!(vest_date: Date.current, units: 1)

    assert_difference [ "EquityGrant.count", "EquityVest.count" ], -1 do
      delete equity_grant_url(grant)
    end
  end
end
