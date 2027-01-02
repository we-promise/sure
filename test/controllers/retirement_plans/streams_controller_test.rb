require "test_helper"

class RetirementPlans::StreamsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    @other = users(:family_member)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    RetirementPlan.where(user: [ @user, @other ]).delete_all
    sign_in @user
    ensure_tailwind_build
  end

  test "a user without preview access is turned away from the streams" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    get new_retirement_plan_stream_url
    assert_redirected_to root_path

    assert_no_difference "RetirementPlan::Stream.count" do
      post retirement_plan_streams_url, params: { retirement_plan_stream: { kind: "expense", name: "x", annual_amount: 1 } }
    end
    assert_redirected_to root_path
  end

  test "a stream is added to the signed-in user's own plan, and listed on the planner" do
    assert_difference "RetirementPlan::Stream.count", 1 do
      post retirement_plan_streams_url, params: { retirement_plan_stream: {
        kind: "income", name: "State pension", annual_amount: "11000", start_year: "2047", indexed: "1"
      } }
    end
    assert_redirected_to retirement_plan_path

    stream = RetirementPlan.find_by!(user: @user).streams.sole
    assert_equal [ "income", BigDecimal("11000"), 2047, "manual" ], [ stream.kind, stream.annual_amount, stream.start_year, stream.source ]

    get retirement_plan_url
    assert_select "#retirement-plan-streams tr[data-stream-id='#{stream.id}']", text: /State pension/
  end

  test "a first stream that loses the race for the plan is added to the winner's" do
    winner = RetirementPlan.create!(user: @user)
    RetirementPlan.stubs(:for).returns(RetirementPlan.new(user: @user))

    assert_no_difference "RetirementPlan.count" do
      post retirement_plan_streams_url, params: { retirement_plan_stream: { kind: "expense", name: "Rent", annual_amount: "1000" } }
    end

    assert_redirected_to retirement_plan_path
    assert_equal [ "Rent" ], winner.streams.pluck(:name)
  end

  # A one-off is paid once, in its start year, so it shows that year alone.
  test "a one-off shows the year it is paid, and a recurring stream its span" do
    plan = RetirementPlan.create!(user: @user)
    one_off = plan.streams.create!(kind: "one_off", name: "New roof", annual_amount: 20_000, start_year: 2030, source: "manual")
    recurring = plan.streams.create!(kind: "expense", name: "Rent", annual_amount: 12_000, start_year: 2030, source: "manual")

    get retirement_plan_url

    assert_select "tr[data-stream-id='#{one_off.id}']", text: /#{Regexp.escape(I18n.t("retirement_plans.show.stream_once", year: 2030))}/
    assert_select "tr[data-stream-id='#{one_off.id}']", text: /#{Regexp.escape(I18n.t("retirement_plans.show.end_age"))}/, count: 0
    assert_select "tr[data-stream-id='#{recurring.id}']", text: /2030 to #{Regexp.escape(I18n.t("retirement_plans.show.end_age"))}/
  end

  # A one-off is paid once, so neither the form nor the planner calls its
  # amount yearly; a recurring stream says each year beside its span.
  test "an amount is not called yearly for a one-off" do
    get new_retirement_plan_stream_url
    assert_select "label", text: /a year/i, count: 0
    assert_select "p", text: I18n.t("retirement_plans.streams.form.annual_amount_hint")

    plan = RetirementPlan.create!(user: @user)
    one_off = plan.streams.create!(kind: "one_off", name: "New roof", annual_amount: 20_000, start_year: 2030, source: "manual")
    recurring = plan.streams.create!(kind: "expense", name: "Rent", annual_amount: 12_000, start_year: 2030, source: "manual")

    get retirement_plan_url

    assert_select "#retirement-plan-streams th", text: /a year/i, count: 0
    assert_select "tr[data-stream-id='#{one_off.id}']", text: /a year|each year/i, count: 0
    assert_select "tr[data-stream-id='#{recurring.id}']", text: /each year/i
  end

  # Each amount in its own currency, whole units, and the fixed tag only on
  # a stream that does not rise with inflation.
  test "the planner lists each stream's amount in its own currency, and tags fixed ones" do
    ExchangeRate.stubs(:provider).returns(nil)
    plan = RetirementPlan.create!(user: @user)
    rent = plan.streams.create!(kind: "expense", name: "Rent", annual_amount: 12_000, source: "manual")
    abroad = plan.streams.create!(kind: "expense", name: "Flat abroad", annual_amount: 10_000, currency: "EUR", source: "manual")
    loan = plan.streams.create!(kind: "expense", name: "Loan", annual_amount: 6_000, indexed: false, source: "manual")

    get retirement_plan_url

    { rent => "$12,000", abroad => "€10,000", loan => "$6,000" }.each do |stream, amount|
      assert_select "tr[data-stream-id='#{stream.id}'] td.privacy-sensitive", text: amount
    end
    fixed = I18n.t("retirement_plans.show.fixed")
    assert_select "tr[data-stream-id='#{loan.id}'] span", text: fixed
    [ rent, abroad ].each { |stream| assert_select "tr[data-stream-id='#{stream.id}'] span", text: fixed, count: 0 }
  end

  test "the To year says to leave it blank for a one-off" do
    get new_retirement_plan_stream_url

    assert_select "#retirement_plan_stream_end_year_help_text", text: "Leave blank for a one-off."
  end

  # A one-off is paid once, so a To year typed in for one is not kept, and
  # cannot refuse the save.
  test "a one-off saves without the To year typed in for it" do
    assert_difference("RetirementPlan::Stream.count", 1) do
      post retirement_plan_streams_url, params: { retirement_plan_stream: {
        kind: "one_off", name: "New roof", annual_amount: "20000", start_year: "2045", end_year: "2041"
      } }
    end

    assert_equal [ 2045, nil ], RetirementPlan.find_by!(user: @user).streams.sole.then { [ _1.start_year, _1.end_year ] }
  end

  test "an invalid stream is refused and nothing is written, not even the plan" do
    assert_no_difference [ "RetirementPlan::Stream.count", "RetirementPlan.count" ] do
      post retirement_plan_streams_url, params: { retirement_plan_stream: { kind: "expense", name: "", annual_amount: "0" } }
    end

    assert_response :unprocessable_entity
  end

  test "another user's stream cannot be opened, changed or deleted" do
    others = RetirementPlan.create!(user: @other).streams.create!(kind: "expense", name: "Theirs", annual_amount: 5, source: "manual")

    get edit_retirement_plan_stream_url(others)
    assert_response :not_found
    patch retirement_plan_stream_url(others), params: { retirement_plan_stream: { annual_amount: "1" } }
    assert_response :not_found
    delete retirement_plan_stream_url(others)
    assert_response :not_found

    assert_equal BigDecimal("5"), others.reload.annual_amount
  end

  # The simulation leaves seeded spending out before retirement, since the
  # contribution already nets today's spending. A seeded stream turned into
  # something else is the user's own line, so it must count from its start.
  test "a seeded stream whose type is changed counts before retirement" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1980, retirement_date: Date.new(2045, 1, 1))
    stream = plan.streams.create!(kind: "expense", source: "seeded_living_costs", name: "Living costs", annual_amount: 30_000)
    # Spending from retirement, so the plan still has some to fund once the
    # seeded stream becomes income, without touching the years before.
    plan.streams.create!(kind: "expense", name: "Retired", annual_amount: 1_000, start_year: 2045)
    RetirementPlan.any_instance.stubs(:projection).returns(stub(annual_contribution: 0))
    next_year = Date.current.year + 1

    patch retirement_plan_stream_url(stream), params: { retirement_plan_stream: { kind: "income", annual_amount: "12000", start_year: next_year.to_s } }

    assert_redirected_to retirement_plan_path
    assert_equal [ "income", "seeded_living_costs" ], [ stream.reload.kind, stream.source ]
    paid_in = ->(sim) { sim.rows.find { |row| row.year == next_year }.contribution }
    with_pension = paid_in.call(RetirementPlan.find(plan.id).simulation(as_of: Date.current))
    stream.destroy!
    assert_operator with_pension - paid_in.call(RetirementPlan.find(plan.id).simulation(as_of: Date.current)), :>=, 12_000
  end

  test "a seeded stream whose type is changed and changed back is seeded again" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1980, retirement_date: Date.new(2045, 1, 1))
    stream = plan.streams.create!(kind: "expense", source: "seeded_living_costs", name: "Living costs", annual_amount: 30_000)
    RetirementPlan.any_instance.stubs(:projection).returns(stub(annual_contribution: 0))
    next_year = Date.current.year + 1
    paid_in = -> { RetirementPlan.find(plan.id).simulation(as_of: Date.current).rows.find { |row| row.year == next_year }.contribution }
    never_changed = paid_in.call

    patch retirement_plan_stream_url(stream), params: { retirement_plan_stream: { kind: "income" } }
    patch retirement_plan_stream_url(stream), params: { retirement_plan_stream: { kind: "expense" } }

    assert_equal [ "expense", "seeded_living_costs" ], [ stream.reload.kind, stream.source ]
    assert_equal never_changed, paid_in.call
  end

  test "an edit that keeps the type leaves a seeded stream seeded" do
    stream = RetirementPlan.create!(user: @user).streams.create!(kind: "expense", source: "seeded_loan", name: "Car loan", annual_amount: 6_000, indexed: false)

    patch retirement_plan_stream_url(stream), params: { retirement_plan_stream: { kind: "expense", annual_amount: "7000" } }

    assert_equal [ BigDecimal("7000"), "seeded_loan" ], [ stream.reload.annual_amount, stream.source ]
  end

  # The streams drive the year-by-year path. The FI number reads the last 12
  # months' spending until the user sets the Living costs line's amount, and
  # from then on that line while it covers the year the plan checks, so editing
  # the Living costs line moves the FI number and other lines do not. The
  # planner says so, and which year that is, wherever streams are listed.
  test "the planner explains which year the Living costs line has to cover" do
    travel_to Date.new(2026, 3, 15)
    explainer = ->(key, **options) do
      [ I18n.t("retirement_plans.show.streams_explainer"), I18n.t("retirement_plans.show.living_costs_source.line", name: "Living costs"),
        I18n.t("retirement_plans.show.living_costs_year.#{key}", **options) ].join(" ")
    end

    get retirement_plan_url
    assert_select "[data-streams-explainer]", count: 0

    plan = RetirementPlan.create!(user: @user, birth_year: 1980)
    plan.streams.create!(kind: "expense", name: "Living costs", annual_amount: 12_000, source: "seeded_living_costs")
    {
      { mode: "fire", retirement_date: nil } => explainer.call("fire_without_date", year: 2026),
      { mode: "fire", retirement_date: Date.new(2040, 6, 1) } => explainer.call("with_date", year: 2040),
      { mode: "traditional", retirement_date: Date.new(2040, 6, 1) } => explainer.call("with_date", year: 2040),
      { mode: "traditional", retirement_date: Date.new(2024, 6, 1) } => explainer.call("date_passed", year: 2026),
      { mode: "traditional", retirement_date: nil } => explainer.call("without_date")
    }.each do |settings, text|
      plan.update!(settings)
      get retirement_plan_url
      assert_select "[data-streams-explainer]", text: text
    end
  end

  # Without a rate the FI number stays on the last 12 months' spending, but only
  # a line it would otherwise use is worth the notice.
  test "the explainer says when the line that sets the FI number has no exchange rate" do
    travel_to Date.new(2026, 3, 15)
    plan = RetirementPlan.create!(user: @user, birth_year: 1980, retirement_date: Date.new(2040, 6, 1))
    line = plan.streams.create!(kind: "expense", name: "Household", annual_amount: 12_000, currency: "EUR", source: "seeded_living_costs")
    ExchangeRate.stubs(:find_or_fetch_rate).returns(nil)
    no_rate = I18n.t("retirement_plans.show.living_costs_source.no_rate", name: "Household")
    usual = [ I18n.t("retirement_plans.show.living_costs_source.line", name: "Household"),
      I18n.t("retirement_plans.show.living_costs_year.with_date", year: 2040) ].join(" ")
    explains = ->(text) do
      get retirement_plan_url
      assert_select "[data-streams-explainer]", text: [ I18n.t("retirement_plans.show.streams_explainer"), text ].join(" ")
    end

    explains.call usual
    line.update!(annual_amount: 30_000)
    explains.call no_rate
    { { start_year: 2041 } => usual, { start_year: 2040, end_year: 2040 } => no_rate, { start_year: nil, end_year: 2039 } => usual }.each do |years, text|
      line.update!(start_year: nil, end_year: nil, **years)
      explains.call text
    end
    line.update!(end_year: nil)
    plan.update!(retirement_date: nil, mode: "traditional")
    explains.call [ I18n.t("retirement_plans.show.living_costs_source.line", name: "Household"), I18n.t("retirement_plans.show.living_costs_year.without_date") ].join(" ")

    plan.update!(retirement_date: Date.new(2040, 6, 1))
    ExchangeRate.stubs(:find_or_fetch_rate).returns(ExchangeRate.new(rate: BigDecimal("1.2")))
    explains.call usual
  end

  # Only the line the plan added can move the FI number, whatever it is called
  # now. A line of the user's own never does, even under the same name.
  test "the explainer names the line that moves the FI number, or none" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1980, retirement_date: Date.new(2040, 6, 1))
    seeded = plan.streams.create!(kind: "expense", name: "Living costs", annual_amount: 30_000, source: "seeded_living_costs")
    explains = ->(text) do
      get retirement_plan_url
      assert_select "[data-streams-explainer]", text: [ I18n.t("retirement_plans.show.streams_explainer"), text ].join(" ")
    end
    year = I18n.t("retirement_plans.show.living_costs_year.with_date", year: 2040)
    spending = I18n.t("retirement_plans.show.living_costs_source.spending")

    seeded.update!(name: "Household & home")
    explains.call "#{I18n.t("retirement_plans.show.living_costs_source.line", name: "Household & home")} #{year}"

    plan.streams.create!(kind: "expense", name: "Rent", annual_amount: 12_000, source: "manual")
    seeded.update!(kind: "income")
    explains.call spending

    seeded.destroy!
    explains.call spending

    plan.streams.create!(kind: "expense", name: "Living costs", annual_amount: 30_000, source: "manual")
    explains.call spending
  end

  test "a user's own stream can be changed and deleted" do
    stream = RetirementPlan.create!(user: @user).streams.create!(kind: "expense", name: "Mine", annual_amount: 5, source: "manual")

    get edit_retirement_plan_stream_url(stream)
    assert_response :success

    patch retirement_plan_stream_url(stream), params: { retirement_plan_stream: { annual_amount: "7" } }
    assert_equal BigDecimal("7"), stream.reload.annual_amount

    patch retirement_plan_stream_url(stream), params: { retirement_plan_stream: { annual_amount: "0" } }
    assert_response :unprocessable_entity
    assert_equal BigDecimal("7"), stream.reload.annual_amount

    assert_difference "RetirementPlan::Stream.count", -1 do
      delete retirement_plan_stream_url(stream)
    end
  end
end
