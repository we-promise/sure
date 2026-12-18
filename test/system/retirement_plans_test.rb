require "application_system_test_case"

# The planner's critical paths in a browser: the settings modal, and a
# stream added from its own modal.
class RetirementPlansTest < ApplicationSystemTestCase
  setup do
    @user = users(:family_admin)
    @user.update!(preferences: (@user.preferences || {}).merge("preview_features_enabled" => true), show_ai_sidebar: false)
    RetirementPlan.where(user: @user).delete_all
    sign_in @user
  end

  test "a user sets up a plan from the planner's settings" do
    visit retirement_plan_path

    assert_selector "[data-planner-needs='birth_year']"

    click_link I18n.t("retirement_plans.show.settings"), match: :first
    within("dialog") do
      fill_in "retirement_plan[birth_year]", with: "1985"
      find("input[name='retirement_plan[retirement_date]']").set(Date.new(2045, 1, 1))
      click_button I18n.t("retirement_plans.form.save")
    end

    assert_selector "#retirement-planner-table tr[data-year='2045'][data-retired]"
    assert_selector "[data-planner-outcome]"
  end

  # An unticked checkbox sends nothing, so unticking the last account must
  # still reach the server and return the plan to the default set.
  test "a user picks the accounts that fund the plan, then goes back to all of them" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1985, retirement_date: Date.new(2045, 1, 1), streams_seeded_on: Date.current)

    visit retirement_plan_path
    click_link I18n.t("retirement_plans.show.settings"), match: :first
    within("dialog") do
      check accounts(:investment).name
      click_button I18n.t("retirement_plans.form.save")
    end
    assert_no_selector "dialog[open]"
    assert_equal [ accounts(:investment).id ], plan.funding_links.reload.pluck(:account_id)

    click_link I18n.t("retirement_plans.show.settings"), match: :first
    within("dialog") do
      uncheck accounts(:investment).name
      click_button I18n.t("retirement_plans.form.save")
    end
    assert_no_selector "dialog[open]"
    assert_empty plan.funding_links.reload
  end

  # The full keyboard these fields open has a minus; a negative rate typed
  # there is a valid number and is saved.
  test "a negative inflation rate is typed and saved" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1985, retirement_date: Date.new(2045, 1, 1), streams_seeded_on: Date.current)
    visit retirement_plan_path
    click_link I18n.t("retirement_plans.show.settings"), match: :first

    within("dialog") do
      inflation = find("input[name='retirement_plan[inflation_rate_percent]']")
      assert_equal "text", inflation[:inputmode]
      inflation.fill_in with: ""
      inflation.send_keys "-", "5"
      assert_selector("input[name='retirement_plan[inflation_rate_percent]']") { |input| input.value == "-5" }
      assert_selector "input[name='retirement_plan[inflation_rate_percent]']:valid"
      click_button I18n.t("retirement_plans.form.save")
    end

    assert_no_selector "dialog[open]"
    assert_equal BigDecimal("-0.05"), plan.reload.inflation_rate
  end

  # The browser's own checks would stop the value first, so they are switched
  # off to reach the server's refusal.
  test "a refused setting is shown in the modal, over the planner" do
    visit retirement_plan_path
    click_link I18n.t("retirement_plans.show.settings"), match: :first

    within("dialog") do
      page.execute_script("document.querySelector('dialog form').noValidate = true")
      fill_in "retirement_plan[end_age]", with: "30"
      click_button I18n.t("retirement_plans.form.save")
    end

    assert_selector "dialog input[name='retirement_plan[end_age]'][value='30']"
    assert_selector "h1", text: I18n.t("retirement_plans.show.title")
    assert_equal 90, RetirementPlan.find_by(user: @user)&.end_age || 90
  end

  test "a refused stream is shown in the modal, over the planner" do
    RetirementPlan.create!(user: @user, birth_year: 1985, retirement_date: Date.new(2045, 1, 1), streams_seeded_on: Date.current)
    visit retirement_plan_path
    click_link I18n.t("retirement_plans.show.add_stream")

    within("dialog") do
      page.execute_script("document.querySelector('dialog form').noValidate = true")
      fill_in "retirement_plan_stream[name]", with: "Nothing"
      fill_in "retirement_plan_stream[annual_amount]", with: "0"
      click_button I18n.t("retirement_plans.streams.form.save")
    end

    assert_selector "dialog input[name='retirement_plan_stream[name]'][value='Nothing']"
    assert_selector "h1", text: I18n.t("retirement_plans.show.title")
    assert_equal 0, RetirementPlan.find_by!(user: @user).streams.count
  end

  test "a user adds a pension from its own modal" do
    plan = RetirementPlan.create!(user: @user, birth_year: 1985, retirement_date: Date.new(2045, 1, 1), streams_seeded_on: Date.current)
    # Spending to fund, without which the plan has no Monte Carlo run.
    plan.streams.create!(kind: "expense", name: "Living costs", annual_amount: 30_000)
    visit retirement_plan_path
    # The Monte Carlo section is a lazy frame: it loads once scrolled into view.
    scroll_to find("#retirement-plan-monte-carlo-frame")
    assert_selector "#retirement-plan-monte-carlo [data-success-rate]"

    click_link I18n.t("retirement_plans.show.add_stream")
    within("dialog") do
      select I18n.t("retirement_plans.streams.form.kinds.income"), from: "retirement_plan_stream[kind]"
      fill_in "retirement_plan_stream[name]", with: "Pension"
      fill_in "retirement_plan_stream[annual_amount]", with: "12000"
      fill_in "retirement_plan_stream[start_year]", with: "2052"
      click_button I18n.t("retirement_plans.streams.form.save")
    end

    assert_selector "#retirement-plan-streams", text: "Pension"
    assert_equal 2052, RetirementPlan.find_by!(user: @user).streams.find_by!(name: "Pension").start_year
  end
end
