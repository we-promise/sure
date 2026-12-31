require "test_helper"

class EquityVestsControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    @account = accounts(:investment)
    @account.investment.update!(subtype: "stock_plan")
    @grant = @account.equity_grants.create!(ticker: "ACME", grant_identifier: "RS1")
  end

  test "the form starts on the grant it was opened from" do
    @account.equity_grants.create!(ticker: "WXYZ")

    get new_account_equity_vest_url(@account, equity_grant_id: @grant.id)

    assert_response :success
    assert_select "select[name='equity_vest[equity_grant_id]'] option[selected][value='#{@grant.id}']"
  end

  test "the form opened on its own takes the only grant, and asks when there are several" do
    get new_account_equity_vest_url(@account)
    assert_equal @grant.id, chosen_grant

    @account.equity_grants.create!(ticker: "WXYZ")
    get new_account_equity_vest_url(@account)
    assert_nil chosen_grant
  end

  test "vests for a grant deleted meanwhile aren't offered to another one" do
    deleted = @account.equity_grants.create!(ticker: "WXYZ")
    deleted.destroy!

    post account_equity_vests_url(@account), params: { equity_vest: { equity_grant_id: deleted.id, vest_date: "2026-03-15", units: "1" } }

    assert_response :unprocessable_entity
    assert_nil chosen_grant
    post account_equity_vests_url(@account), params: { equity_vest: { equity_grant_id: chosen_grant.to_s, vest_date: "2026-03-15", units: "2" } }
    assert_response :unprocessable_entity
    assert_empty @grant.vests.reload
  end

  test "names same-ticker grants without an ID or a date apart" do
    grants = %w[rsu option rsu].map { |type| @account.equity_grants.create!(ticker: "WXYZ", grant_type: type) }

    get new_account_equity_vest_url(@account, equity_grant_id: grants.second.id)

    names = grants.map { |grant| css_select("option[value='#{grant.id}']").sole.text }
    assert_equal [ "WXYZ · RSUs · #1", "WXYZ · Options", "WXYZ · RSUs · #2" ], names
    assert_equal grants.second.id, chosen_grant
  end

  test "adds a repeating schedule" do
    add_vests(vest_date: "2026-03-15", units: "20", every_months: "3", count: "4")

    assert_equal [ Date.new(2026, 3, 15), Date.new(2026, 6, 15), Date.new(2026, 9, 15), Date.new(2026, 12, 15) ], @grant.vests.reload.map(&:vest_date)
    assert_redirected_to account_url(@account, tab: "grants")
    assert_equal "4 vests added.", flash[:notice]
  end

  test "says how many dates were skipped" do
    @grant.vests.create!(vest_date: Date.new(2026, 3, 15), units: 60)

    add_vests(vest_date: "2026-03-15", units: "20", every_months: "3", count: "2")

    assert_equal "1 vest added. 1 date already had a vest and was skipped.", flash[:notice]
  end

  test "a schedule that can't be added keeps the form open and says why" do
    add_vests(vest_date: "2026-03-15", units: "20", every_months: "1", count: "121")

    assert_response :unprocessable_entity
    assert_select "input[name='equity_vest[units]']"
    assert_empty @grant.vests.reload
  end

  test "units that aren't a number are refused, not cut to the digits they start with" do
    [ "12oops", "1,000", "1e", "NaN" ].each do |units|
      add_vests(vest_date: "2026-03-15", units: units, every_months: "3", count: "4")

      assert_response :unprocessable_entity, units
      assert_empty @grant.vests.reload, units
    end
  end

  test "another account's grant is refused" do
    other = Family.create!(name: "Other").accounts.create!(name: "Theirs", balance: 0, currency: "USD", accountable: Investment.new(subtype: "stock_plan"))
    theirs = other.equity_grants.create!(ticker: "ACME")

    post account_equity_vests_url(@account), params: { equity_vest: { equity_grant_id: theirs.id, vest_date: "2026-03-15", units: "1" } }

    assert_response :unprocessable_entity
    assert_empty theirs.vests.reload
  end

  test "deletes a vest" do
    vest = @grant.vests.create!(vest_date: Date.new(2026, 3, 15), units: 60)

    delete equity_vest_url(vest)

    assert_not EquityVest.exists?(vest.id)
    assert_redirected_to account_url(@account, tab: "grants")
  end

  test "someone the account is shared with to view can't add or delete vests" do
    vest = @grant.vests.create!(vest_date: Date.new(2026, 3, 15), units: 60)
    @account.account_shares.find_or_initialize_by(user: users(:family_member)).update!(permission: "read_only")
    sign_in users(:family_member)

    assert_no_difference("EquityVest.count") { add_vests(vest_date: "2026-06-15", units: "20") }
    assert_no_difference("EquityVest.count") { delete equity_vest_url(vest) }
  end

  private
    # What a browser submits: the marked option, or the first one without a mark.
    def chosen_grant
      options = css_select("select[name='equity_vest[equity_grant_id]'] option")
      (options.find { |option| option["selected"] } || options.first)["value"].presence
    end

    def add_vests(**attributes)
      post account_equity_vests_url(@account), params: { equity_vest: { equity_grant_id: @grant.id, **attributes } }
    end
end
