require "test_helper"

# The retirement plan tools: a guided setup of the signed-in user's own plan.
class Assistant::Function::RetirementPlanToolsTest < ActiveSupport::TestCase
  include EntriesTestHelper

  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true))
    RetirementPlan.where(user: @user).destroy_all
  end

  test "the tools are listed only for users with preview features" do
    tools = [
      Assistant::Function::GetRetirementPlan, Assistant::Function::UpdateRetirementPlan,
      Assistant::Function::CreateRetirementPlanStream, Assistant::Function::UpdateRetirementPlanStream,
      Assistant::Function::DeleteRetirementPlanStream
    ]

    preview = Assistant.function_classes(@user)
    tools.each { |tool| assert_includes preview, tool }

    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))
    default = Assistant.function_classes(@user)
    tools.each { |tool| assert_not_includes default, tool }
  end

  test "an unsaved plan asks for the birth year first and writes nothing" do
    assert_no_difference "RetirementPlan.count" do
      result = get_plan

      assert_equal false, result[:saved]
      assert_equal "birth_year", result[:setup][:next_step]
      assert_equal false, result[:setup][:complete]
      assert_equal "missing", step(result, "birth_year")[:status]
      assert_equal({ available: false, reason: "needs a birth year" }, result[:outlook])
      assert_equal "traditional", result[:settings][:mode]
      assert_equal 5.0, result[:settings][:expected_annual_return_percent]
    end
  end

  test "the first settings save creates the plan and seeds living costs from recent spending" do
    create_transaction(account: accounts(:depository), amount: 1200, date: Date.current.prev_month.beginning_of_month + 2.days)

    result = update_plan("birth_year" => Date.current.year - 40, "mode" => "fire")

    assert result[:success], result[:message]
    assert_equal "Created the retirement plan.", result[:message]
    assert_includes result[:seeded_streams].map { |stream| stream[:source] }, "seeded_living_costs"

    plan = RetirementPlan.find_by!(user: @user)
    assert_equal [ Date.current.year - 40, "fire" ], [ plan.birth_year, plan.mode ]
    assert_equal true, result[:retirement_plan][:saved]
    assert_equal 40, result[:retirement_plan][:settings][:age_this_year]
    assert_equal "set", step(result[:retirement_plan], "birth_year")[:status]
    assert_equal "to_confirm", step(result[:retirement_plan], "retirement_date")[:status]
    assert result[:retirement_plan][:outlook][:available], result[:retirement_plan][:outlook].inspect
  end

  test "rates are taken in percent, and clearing the savings rate goes back to the derived one" do
    update_plan("birth_year" => 1980, "expected_annual_return_percent" => 6.5, "savings_rate_percent" => 30)

    plan = RetirementPlan.find_by!(user: @user)
    assert_equal [ BigDecimal("0.065"), BigDecimal("0.3") ], [ plan.expected_annual_return, plan.savings_rate ]

    result = update_plan("clear" => [ "savings_rate" ])

    assert result[:success]
    assert_nil plan.reload.savings_rate
    assert_nil result[:retirement_plan][:settings][:savings_rate_percent]
  end

  test "a refused setting saves nothing, not even the plan" do
    assert_no_difference "RetirementPlan.count" do
      result = update_plan("birth_year" => 1980, "end_age" => 30)

      assert_equal false, result[:success]
      assert_equal "validation_failed", result[:error]
      assert_match(/end age/i, result[:message])
    end
  end

  test "a birth year that is not a whole number is refused rather than cleared" do
    update_plan("birth_year" => 1980)

    [ "nineteen eighty", 1980.5 ].each do |value|
      result = update_plan("birth_year" => value)
      assert_equal "invalid_birth_year", result[:error], value.inspect
    end
    assert_equal 1980, RetirementPlan.find_by!(user: @user).birth_year
  end

  test "a percent that is not a number is refused" do
    result = update_plan("birth_year" => 1980, "inflation_rate_percent" => "lots")

    assert_equal "invalid_inflation_rate_percent", result[:error]
    assert_not RetirementPlan.exists?(user: @user)
  end

  test "a setting cannot be set and cleared in the same call" do
    result = update_plan("retirement_date" => "2045-06-30", "clear" => [ "retirement_date" ])

    assert_equal "conflicting_clear", result[:error]
  end

  test "funding accounts are picked by name, and an empty list goes back to the default set" do
    result = update_plan("birth_year" => 1980, "funding_account_names" => [ accounts(:investment).name, accounts(:crypto).name ])

    assert result[:success], result[:message]
    plan = RetirementPlan.find_by!(user: @user)
    assert_equal [ accounts(:investment).id, accounts(:crypto).id ].sort, plan.funding_links.pluck(:account_id).sort

    funding = result[:retirement_plan][:funding]
    assert_equal false, funding[:using_default_set]
    assert_equal false, funding[:accounts].find { |account| account[:name] == accounts(:depository).name }[:funds_plan]
    assert_equal "set", step(result[:retirement_plan], "funding_accounts")[:status]

    result = update_plan("funding_account_names" => [])

    assert result[:success]
    assert_empty plan.funding_links.reload
    assert result[:retirement_plan][:funding][:using_default_set]
  end

  # A property has no balance the plan can draw on, so it is neither linked
  # nor offered.
  test "an account the plan cannot draw on is refused and the choices are listed" do
    result = update_plan("birth_year" => 1980, "funding_account_names" => [ accounts(:property).name ])

    assert_equal "unknown_accounts", result[:error]
    assert_equal [ accounts(:property).name ], result[:unknown_names]
    assert_includes result[:available_accounts], accounts(:depository).name
    assert_not_includes result[:available_accounts], accounts(:property).name
    assert_not RetirementPlan.exists?(user: @user)
  end

  test "a call with nothing to change is refused" do
    assert_equal "nothing_to_change", update_plan({})[:error]
  end

  test "an income line is added in today's money and the first line saves the plan" do
    result = tool(Assistant::Function::CreateRetirementPlanStream).call(
      "kind" => "income", "name" => "State Pension", "annual_amount" => 11_500, "start_year" => 2047
    )

    assert result[:success], result[:message]
    stream = RetirementPlan.find_by!(user: @user).streams.sole
    assert_equal [ "income", "manual", true, 2047, @user.family.currency ], [ stream.kind, stream.source, stream.indexed, stream.start_year, stream.currency ]
    assert_equal Date.current, stream.valued_on
    assert_equal "set", step(result[:retirement_plan], "retirement_income")[:status]
  end

  test "a line with a missing or invalid field is refused" do
    create = tool(Assistant::Function::CreateRetirementPlanStream)

    assert_equal "missing_fields", create.call("kind" => "income", "name" => "Pension")[:error]
    assert_equal "invalid_annual_amount", create.call("kind" => "income", "name" => "Pension", "annual_amount" => -5)[:error]
    assert_equal "invalid_kind", create.call("kind" => "salary", "name" => "Pension", "annual_amount" => 5)[:error]

    result = create.call("kind" => "expense", "name" => "Travel", "annual_amount" => 5000, "start_year" => 2040, "end_year" => 2030)
    assert_equal "validation_failed", result[:error]
    assert_not RetirementPlan.exists?(user: @user), "an invalid first line leaves no empty plan behind"
  end

  test "setting the living costs amount makes the FI number use it" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1980, mode: "fire", streams_seeded_on: Date.current)
    line = plan.streams.create!(kind: "expense", source: "seeded_living_costs", indexed: true, valued_on: Date.current,
                                name: "Living costs", annual_amount: 30_000)

    result = tool(Assistant::Function::UpdateRetirementPlanStream).call("stream_id" => line.id, "annual_amount" => 40_000)

    assert result[:success], result[:message]
    assert line.reload.amount_set_by_user
    figures = result[:retirement_plan][:figures]
    assert_equal 40_000.0, figures[:annual_living_costs]
    assert_equal 1_000_000.0, figures[:fi_number]
    assert_match(/Living costs line/, figures[:annual_living_costs_source])
    assert_equal "set", step(result[:retirement_plan], "living_costs")[:status]
  end

  test "a line's years can be cleared" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1980)
    line = plan.streams.create!(kind: "expense", source: "manual", valued_on: Date.current, name: "School fees",
                                annual_amount: 9000, start_year: 2030, end_year: 2035)

    result = tool(Assistant::Function::UpdateRetirementPlanStream).call("stream_id" => line.id, "clear" => [ "end_year" ])

    assert result[:success]
    assert_equal [ 2030, nil ], [ line.reload.start_year, line.end_year ]
  end

  test "a line is removed by id" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1980)
    line = plan.streams.create!(kind: "one_off", source: "manual", valued_on: Date.current, name: "New car", annual_amount: 25_000, start_year: 2030)

    result = tool(Assistant::Function::DeleteRetirementPlanStream).call("stream_id" => line.id)

    assert result[:success]
    assert_equal "New car", result[:deleted][:name]
    assert_not RetirementPlan::Stream.exists?(line.id)
    assert_empty result[:retirement_plan][:streams]
  end

  # A plan is per user: another member's line is not found, let alone changed.
  test "another user's line is not found" do
    other = users(:family_member)
    RetirementPlan.where(user: other).destroy_all
    theirs = RetirementPlan.create!(user: other, birth_year: 1985)
    line = theirs.streams.create!(kind: "income", source: "manual", valued_on: Date.current, name: "Pension", annual_amount: 10_000)
    RetirementPlan.create!(user: @user, birth_year: 1980)

    [
      tool(Assistant::Function::UpdateRetirementPlanStream).call("stream_id" => line.id, "annual_amount" => 1),
      tool(Assistant::Function::DeleteRetirementPlanStream).call("stream_id" => line.id),
      tool(Assistant::Function::DeleteRetirementPlanStream).call("stream_id" => "not-a-uuid")
    ].each { |result| assert_equal "unknown_stream", result[:error] }

    assert_equal 10_000, line.reload.annual_amount
  end

  test "a complete plan reports its outlook, and Monte Carlo on request" do
    plan = RetirementPlan.create!(user: @user, birth_year: Date.current.year - 45, mode: "traditional",
                                  retirement_date: Date.new(Date.current.year + 15, 1, 1), streams_seeded_on: Date.current)
    plan.streams.create!(kind: "expense", source: "manual", valued_on: Date.current, name: "Living costs", annual_amount: 20_000)

    result = get_plan

    outlook = result[:outlook]
    assert outlook[:available], outlook.inspect
    assert_equal Date.current.year + 15, outlook[:retirement_year]
    assert_equal 60, outlook[:retirement_age]
    assert_includes [ true, false ], outlook[:lasts_to_end_age]
    assert_nil result[:monte_carlo]

    monte_carlo = get_plan("include_monte_carlo" => true)[:monte_carlo]
    assert monte_carlo[:available], monte_carlo.inspect
    assert_includes 0.0..100.0, monte_carlo[:success_rate_percent]
  end

  private
    def tool(klass)
      klass.new(@user)
    end

    def get_plan(params = {})
      tool(Assistant::Function::GetRetirementPlan).call(params)
    end

    def update_plan(params)
      tool(Assistant::Function::UpdateRetirementPlan).call(params)
    end

    def step(payload, key)
      payload[:setup][:steps].find { |s| s[:key] == key }
    end
end
