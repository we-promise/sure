require "test_helper"

class Api::V1::PaycheckPlansControllerTest < ActionDispatch::IntegrationTest
  setup do
    @family = families(:dylan_family)
    @user = users(:family_admin)
    @other = users(:family_member)
    @user.api_keys.active.destroy_all
    @auth = ApiKey.create!(user: @user, name: "Paycheck Plans Read", scopes: [ "read" ],
      display_key: "test_ro_#{SecureRandom.hex(8)}", source: "mobile")
    Redis.new.del("api_rate_limit:#{@auth.id}")
    # The endpoint is preview-gated (cycle-5 item 1): opt the requester in so
    # the money-map tests exercise the plan, not the gate.
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
  end

  def build_money_map
    bob_checking = accounts(:depository) # owner: @user
    jakob_checking = @family.accounts.create!(name: "Jakob Checking", owner: @other,
      currency: "USD", balance: 0, accountable: Depository.new)
    jakob_fun = @family.accounts.create!(name: "Jakob Fun", owner: @other,
      currency: "USD", balance: 0, accountable: Depository.new)
    # P1-1 per-user scoping: Bob's request sees Jakob's accounts only because
    # they are SHARED with him (account_shares). An unshared partner account
    # stays hidden — covered by the dedicated P1-1 test below.
    AccountShare.create!(account: jakob_checking, user: @user, permission: "read_write")
    AccountShare.create!(account: jakob_fun, user: @user, permission: "read_write")

    bob_payroll = create_income_series(account: bob_checking, name: "Bob Payroll", amount: 900)
    jakob_payroll = create_income_series(account: jakob_checking, name: "Jakob Payroll", amount: 100)

    IncomeAccountAllocation.create!(family: @family, income_series: bob_payroll,
      account: bob_checking, mode: "leftover")
    IncomeAccountAllocation.create!(family: @family, income_series: bob_payroll,
      account: jakob_checking, mode: "percent", value: 0.5)
    IncomeAccountAllocation.create!(family: @family, income_series: jakob_payroll,
      account: bob_checking, mode: "specific", value: 50)
    # jakob's remainder lands in his own fun account so the pooled leftover is
    # (900 + 100) across the two paychecks.
    IncomeAccountAllocation.create!(family: @family, income_series: jakob_payroll,
      account: jakob_fun, mode: "leftover")

    # netflix_subscription (15.99/month from bob_checking) is the obligation.
    settings = FamilyPlanSettings.for_family(@family)
    settings.leftover_distribution = "equal_split"
    settings.save!
    [ bob_payroll, jakob_payroll, bob_checking, jakob_checking ]
  end

  def create_income_series(account:, name:, amount:)
    series = @family.recurring_transactions.create!(
      name: name,
      account: account,
      amount: amount,
      currency: "USD",
      expected_day_of_month: 6,
      last_occurrence_date: Date.new(2026, 9, 6),
      next_expected_date: Date.new(2026, 12, 20),
      status: "active",
      bill_type: "income",
      manual: true
    )
    # House pattern (get_paycheck_plan_test): drop the auto-generated
    # occurrences, then create the exact paychecks the test needs.
    series.recurring_occurrences.destroy_all
    [ Date.new(2026, 11, 6), Date.new(2026, 11, 20) ].each do |date|
      series.recurring_occurrences.create!(family: @family, due_on: date,
        original_due_on: date, currency: "USD", expected_amount: amount,
        status: "scheduled")
    end
    series
  end

  test "requires authentication" do
    get "/api/v1/families/#{@family.id}/paycheck-plans"
    assert_response :unauthorized
  end

  test "non-members of the family are denied" do
    other_user = users(:empty)
    other_user.api_keys.active.destroy_all
    other_key = ApiKey.create!(user: other_user, name: "Other Read", scopes: [ "read" ],
      display_key: "test_ro_#{SecureRandom.hex(8)}", source: "mobile")
    Redis.new.del("api_rate_limit:#{other_key.id}")
    # Opt the outsider into preview features so the request reaches the family
    # membership check (the gate would otherwise 403 first, masking the
    # membership denial this test asserts).
    other_user.update!(preferences: (other_user.preferences || {}).merge("preview_features_enabled" => true))
    get "/api/v1/families/#{@family.id}/paycheck-plans", headers: api_headers(other_key)
    assert_response :forbidden
    assert_equal "forbidden", response.parsed_body["error"]
  end

  # Cycle-5 item 1 regression: the endpoint is preview-gated. A user who has
  # not opted into preview features gets 403 feature_disabled (the same
  # contract as Api::V1::InsightsController), never the plan payload.
  test "is gated behind preview features" do
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => false))
    get "/api/v1/families/#{@family.id}/paycheck-plans", headers: api_headers(@auth)
    assert_response :forbidden
    assert_equal "feature_disabled", response.parsed_body["error"]
  end

  test "malformed family ids are not found" do
    get "/api/v1/families/not-a-uuid/paycheck-plans", headers: api_headers(@auth)
    assert_response :not_found
  end

  test "rejects invalid months" do
    [ "2026-13", "2026-11-05", "not-a-month", "2026-1", "" ].each do |month|
      get "/api/v1/families/#{@family.id}/paycheck-plans", params: { month: month },
        headers: api_headers(@auth)
      assert_response :unprocessable_entity
      assert_equal "invalid_month", response.parsed_body["error"]
    end
  end

  test "captures a DebugLogEntry when the month is rejected" do
    assert_difference -> { DebugLogEntry.where(category: "paycheck_planner", family: @family).count }, 1 do
      get "/api/v1/families/#{@family.id}/paycheck-plans", params: { month: "not-a-month" },
        headers: api_headers(@auth)
    end
    assert_response :unprocessable_entity
    assert_equal "invalid_month", response.parsed_body["error"]

    entry = DebugLogEntry.where(category: "paycheck_planner", family: @family).recent.first
    assert_equal "warn", entry.level
    assert_equal "Api::V1::PaycheckPlansController", entry.source
    assert_equal "not-a-month", entry.metadata["requested_month"]
  end

  test "defaults to the current month" do
    travel_to Date.new(2026, 11, 15) do
      get "/api/v1/families/#{@family.id}/paycheck-plans", headers: api_headers(@auth)
      assert_response :success
      assert_equal "2026-11-01", response.parsed_body["month"]
    end
  end

  test "resolves the family money map for the month" do
    bob_payroll, jakob_payroll, bob_checking, jakob_checking = build_money_map
    assert_equal "Bob Payroll", bob_payroll.name
    get "/api/v1/families/#{@family.id}/paycheck-plans",
      params: { month: "2026-11" }, headers: api_headers(@auth)
    assert_response :success
    body = response.parsed_body

    assert_equal "2026-11-01", body["month"]
    assert_equal 4, body["total_paychecks"]
    assert_equal [ "2026-11-06", "2026-11-20" ], body["paycheck_dates"]

    depository = body["accounts"].find { |a| a["id"] == bob_checking.id }
    assert_equal "15.99", depository["required_month"] # netflix obligation
    assert_equal "4.00", depository["required_per_paycheck"] # 15.99 / 4, 2dp

    paycheck = body["paychecks"].find { |p| p["date"] == "2026-11-06" }
    assert_equal "1000.00", paycheck["total_income"]
    assert_equal "500.00", paycheck["by_account"][bob_checking.id] # 450 leftover + 50 specific
    assert_equal "450.00", paycheck["by_account"][jakob_checking.id] # 50% of 900
    leftover_row = paycheck["allocations"].find { |a| a["mode"] == "leftover" && a["account_id"] == bob_checking.id }
    assert_equal "450.00", leftover_row["amount"]
    assert_not leftover_row["shortfall"]

    attr = body["leftover_attribution"]
    assert_equal "equal_split", attr["distribution"]
    assert_equal "1000.00", attr["pooled_month"] # (900 + 100) across the two paychecks
    assert_equal "250.00", attr["pooled_per_paycheck"]
    bob = attr["by_partner"].find { |p| p["user_id"] == @user.id }
    jakob = attr["by_partner"].find { |p| p["user_id"] == @other.id }
    assert_equal "0.5000", bob["weight"]
    assert_equal "500.00", bob["fun_money_month"]
    assert_equal "900.00", bob["actual_leftover_month"]
    assert_equal "100.00", jakob["actual_leftover_month"]

    delta = body["delta"]
    assert_equal "500.00", delta["target_month"]
    assert_equal "800.00", delta["spread_month"]
    assert_equal "400.00", delta["by_partner"].find { |p| p["user_id"] == @user.id }["delta_month"]

    fix = body["suggested_fix"]
    assert_equal @user.id, fix["user_id"]
    assert_equal jakob_checking.id, fix["account_id"]
    assert_equal "0.5000", fix["current_percent"]
    assert_equal "0.7222", fix["suggested_percent"] # 0.5 + 400/1800
    # Projected from the ROUNDED 0.7222 the resolver would actually apply
    # ((0.7222 - 0.5) * 1800 = 399.96 absorbed), not the unrounded 400 shift:
    # 900 - 399.96 = 500.04.
    assert_equal "500.04", fix["new_leftover_month"]

    assert_equal [], body["shortfalls"]
  end

  # P2-6 regression: a month beyond the occurrence materialization horizon
  # (~90 days) yields an empty plan that is indistinguishable from "no
  # paychecks declared" — the payload now carries an honest flag. (Cadence
  # synthesis for beyond-horizon months is deferred per triage.)
  test "flags a month beyond the occurrence horizon" do
    travel_to Date.new(2026, 11, 15) do
      @family.recurring_transactions.create!(
        name: "Horizon Payroll", account: accounts(:depository), amount: 1000,
        currency: "USD", expected_day_of_month: 6,
        last_occurrence_date: Date.new(2026, 9, 6), next_expected_date: Date.new(2026, 12, 20),
        status: "active", bill_type: "income", manual: true
      )

      get "/api/v1/families/#{@family.id}/paycheck-plans", params: { month: "2027-06" },
        headers: api_headers(@auth)
      assert_response :success
      body = response.parsed_body
      # 2027-06-01 is beyond 2026-11-15 + 90 days (2027-02-13); the declared
      # series has no occurrences in that window.
      assert_equal true, body["beyond_occurrence_horizon"]
      assert_equal 0, body["total_paychecks"]
    end
  end

  test "does not flag a month within the occurrence horizon" do
    travel_to Date.new(2026, 11, 15) do
      @family.recurring_transactions.create!(
        name: "Horizon Payroll", account: accounts(:depository), amount: 1000,
        currency: "USD", expected_day_of_month: 6,
        last_occurrence_date: Date.new(2026, 9, 6), next_expected_date: Date.new(2026, 12, 20),
        status: "active", bill_type: "income", manual: true
      )

      get "/api/v1/families/#{@family.id}/paycheck-plans", params: { month: "2026-12" },
        headers: api_headers(@auth)
      assert_response :success
      body = response.parsed_body
      # 2026-12 ends (2026-12-31) within the horizon (2027-02-13), so the flag
      # is absent: only a month that EXTENDS past the horizon is flagged.
      assert_nil body["beyond_occurrence_horizon"]
    end
  end

  # Cycle-3 item 2 regression: the horizon flag is scoped to the REQUESTER's
  # accessible income. The family has a declared income series, but none of it
  # is accessible to Bob, so his beyond-horizon month is not flagged off
  # Jakob's series.
  test "does not flag a beyond-horizon month when the requester has no accessible income" do
    travel_to Date.new(2026, 11, 15) do
      jakob_private = @family.accounts.create!(name: "Jakob Private", owner: @other,
        currency: "USD", balance: 0, accountable: Depository.new)
      # Jakob declares income in an account NOT shared with Bob.
      @family.recurring_transactions.create!(
        name: "Jakob Payroll", account: jakob_private, amount: 1000,
        currency: "USD", expected_day_of_month: 6,
        last_occurrence_date: Date.new(2026, 9, 6), next_expected_date: Date.new(2026, 12, 20),
        status: "active", bill_type: "income", manual: true
      )

      get "/api/v1/families/#{@family.id}/paycheck-plans", params: { month: "2027-06" },
        headers: api_headers(@auth)
      assert_response :success
      # The family HAS declared income, but none of it is accessible to Bob:
      # the flag is scoped to the requester, so it stays unset.
      assert_nil response.parsed_body["beyond_occurrence_horizon"]
    end
  end

  # Cycle-3 item 3 regression: a month that STRADDLES the horizon (starts
  # within, ends beyond) lands only the paychecks inside the window — a partial
  # plan. It is flagged even though one paycheck did land, so a partial plan is
  # never passed off as complete.
  test "flags a straddling month that extends past the occurrence horizon" do
    travel_to Date.new(2026, 11, 15) do
      series = @family.recurring_transactions.create!(
        name: "Straddling Payroll", account: accounts(:depository), amount: 1000,
        currency: "USD", expected_day_of_month: 10,
        last_occurrence_date: Date.new(2026, 9, 10), next_expected_date: Date.new(2027, 2, 10),
        status: "active", bill_type: "income", manual: true
      )
      series.recurring_occurrences.destroy_all
      # One paycheck lands INSIDE the month (2027-02-10 <= horizon 2027-02-13),
      # but the month runs to 2027-02-28, past the horizon.
      series.recurring_occurrences.create!(family: @family, due_on: Date.new(2027, 2, 10),
        original_due_on: Date.new(2027, 2, 10), currency: "USD", expected_amount: 1000,
        status: "scheduled")

      get "/api/v1/families/#{@family.id}/paycheck-plans", params: { month: "2027-02" },
        headers: api_headers(@auth)
      assert_response :success
      body = response.parsed_body
      # 2027-02 straddles the horizon (start 2027-02-01 within, end 2027-02-28
      # beyond 2027-02-13): the partial plan is flagged.
      assert_equal true, body["beyond_occurrence_horizon"]
      # The flag marks the plan partial -- it must not drop the paycheck that
      # did land inside the month (2027-02-10).
      assert_includes body["paycheck_dates"], "2027-02-10"
    end
  end

  # P1-1 regression (per-user scoping): a partner's UNshared account, income
  # series, and bill are invisible to the requester — the planner scopes every
  # account / income / obligation query to Account.accessible_by(user) +
  # RecurringTransaction.accessible_by(user), mirroring the assistant paycheck
  # planner. (The money-map test above sees Jakob's accounts only because
  # build_money_map shares them with Bob.)
  test "hides a partner's unshared accounts from the requester" do
    # Bob's OWN accessible income gives the exclusion a non-zero baseline: the
    # plan must reflect Bob's payroll and nothing of Jakob's private income.
    create_income_series(account: accounts(:depository), name: "Bob Payroll", amount: 100)
    jakob_private = @family.accounts.create!(name: "Jakob Private", owner: @other,
      currency: "USD", balance: 0, accountable: Depository.new)
    # Jakob's private income lands in an account Bob cannot access. It must not
    # reach Bob's plan amounts (CWE-862 regression: IncomeSeriesBuilder scopes
    # income occurrences to RecurringTransaction.accessible_by(user)).
    jakob_secret = create_income_series(account: jakob_private, name: "Secret Payroll", amount: 500)
    @family.recurring_transactions.create!(
      name: "Private Bill", account: jakob_private, amount: 50, currency: "USD",
      bill_type: "bill", expected_day_of_month: 5,
      last_occurrence_date: 1.month.ago.to_date, next_expected_date: 5.days.from_now.to_date,
      status: "active"
    )

    get "/api/v1/families/#{@family.id}/paycheck-plans", params: { month: "2026-11" },
      headers: api_headers(@auth)
    assert_response :success
    body = response.parsed_body

    # The BITING assertion (cycle-3 item 1): the returned amounts carry Bob's
    # $100 payroll and NOT Jakob's private $500. Delete the income access
    # filter and the private occurrences join the plan, making this 600.00.
    paycheck = body["paychecks"].find { |p| p["date"] == "2026-11-06" }
    assert_equal "100.00", paycheck["total_income"]

    # Belt-and-suspenders: none of Jakob's private account / income / bill
    # leaks into the payload.
    raw = body.to_s
    refute_includes raw, "Jakob Private"
    refute_includes raw, jakob_private.id
    refute_includes raw, "Secret Payroll"
    refute_includes raw, jakob_secret.id
    refute_includes raw, "Private Bill"
  end
end
