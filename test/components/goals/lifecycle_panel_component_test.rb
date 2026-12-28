require "test_helper"

# The panel choice was five predicates deep in ERB where the ordering between
# them mattered and nothing said so. These pin the order, not the markup.
class Goals::LifecyclePanelComponentTest < ViewComponent::TestCase
  include EntriesTestHelper

  setup do
    @family = families(:dylan_family)
    # The panel scopes what it offers to the reader's accessible accounts, so
    # these need a reader — without one the offer is correctly withheld and
    # every assertion about it would be measuring the wrong thing.
    Current.session = sessions(:one)
  end

  teardown { Current.session = nil }

  test "an archived or paused goal gets the inactive panel whatever its progress" do
    goal = funded_goal
    goal.archive!
    assert_equal :inactive, panel_for(goal)

    other = funded_goal(name: "Paused")
    other.pause!
    assert_equal :inactive, panel_for(other)
  end

  test "a reserve at its floor celebrates rather than reporting a shortfall" do
    assert_equal :celebration, panel_for(funded_goal(kind: "maintained"))
  end

  # A brand-new reserve sits at zero balance and zero pace, which is also what
  # the generic "make your first transfer" card tests for. It must not win:
  # what the reserve needs is how far below its floor it is.
  test "an empty reserve reports its shortfall rather than looking untouched" do
    goal = @family.goals.create!(
      name: "Precaution", target_amount: 6_000, currency: @family.currency, kind: "maintained"
    ) { |g| g.goal_accounts.build(account: pot(balance: 0), allocated_amount: 0) }

    assert_equal :reserve_shortfall, panel_for(goal)
  end

  test "a one-off goal with nothing in it yet is asked for its first transfer" do
    goal = @family.goals.create!(
      name: "Trip", target_amount: 5_000, currency: @family.currency
    ) { |g| g.goal_accounts.build(account: pot(balance: 0), allocated_amount: 0) }

    assert_equal :empty, panel_for(goal)
  end

  # A reserve is never offered closing: releasing the money would undo the
  # thing it exists for.
  test "a funded reserve is offered no closing action" do
    assert_equal :none, component_for(funded_goal(kind: "maintained")).celebration_action
  end

  # Closing releases the earmark; archiving does not. A goal merely at 100% is
  # still holding its money, so it gets the gesture that lets go of it.
  test "a goal at its target is offered closing, not archiving" do
    assert_equal :close, component_for(funded_goal).celebration_action
  end

  # Adding money had a button on this page; using it had none. And the moment
  # it was most wanted — target reached, trip taken — the page offered only
  # "Close this goal", which does something else and whose own hint tells you
  # to have spent the money first.
  test "a goal still holding money offers to record a spend" do
    assert component_for(funded_goal).offer_recording_a_spend?
  end

  # Beside closing, never instead of it: a goal is often closed without
  # anything being recorded, and this must not read as a step to clear first.
  test "the closing action is unaffected by the offer" do
    goal = funded_goal

    assert_equal :close, component_for(goal).celebration_action
    assert component_for(goal).offer_recording_a_spend?
  end

  # A reserve refuses consumption outright, so offering it would be offering
  # something the model then declines.
  test "a reserve is never offered a spend" do
    assert_not component_for(funded_goal(kind: "maintained")).offer_recording_a_spend?
  end

  # Nothing left to spend, and nothing to spend it from once closed.
  test "a closed goal is not offered a spend" do
    goal = funded_goal
    goal.complete!

    assert_not component_for(goal.reload).offer_recording_a_spend?
  end

  test "a goal holding nothing is not offered a spend" do
    goal = @family.goals.create!(
      name: "Empty", target_amount: 1_000, currency: @family.currency
    ) { |g| g.goal_accounts.build(account: pot(balance: 0), allocated_amount: 0) }

    assert_not component_for(goal).offer_recording_a_spend?
  end

  # `current_balance` counts every linked account, private ones included. The
  # offer used to ride on that, so a reader backed only by somebody else's
  # private account was sent to a dialog with nothing to pick and a refusal on
  # submit.
  test "money the reader cannot reach does not earn the offer" do
    private_account = Account.create!(
      family: @family, owner: users(:family_member), accountable: Depository.new,
      name: "Member Private", currency: @family.currency, balance: 5_000
    )
    private_account.account_shares.destroy_all
    goal = @family.goals.create!(
      name: "Hidden", target_amount: 5_000, currency: @family.currency
    ) { |g| g.goal_accounts.build(account: private_account, allocated_amount: 5_000) }

    assert goal.current_balance.to_d.positive?, "the goal is backed, just not for this reader"
    assert_not component_for(goal).offer_recording_a_spend?
  end

  # A reserve gets neither action, so the row must not render at all — an
  # empty flex div still carries its top margin, and would open a gap under
  # copy that says there is nothing to do.
  test "a reserve renders no action row" do
    goal = funded_goal(kind: "maintained")

    # Rendered, not merely asked: the predicates could both stay false while
    # the template emitted the row anyway, which is the gap this guards.
    render_inline(component_for(goal))

    assert_no_selector "#goal-celebration-actions"
  end

  # The chart draws no projection line when pace cannot be measured, so the
  # legend must not offer a swatch for one.
  test "the projection legend is shown only for a pace that can be measured" do
    anchored = pot(balance: 1_000)
    create_valuation(account: anchored, amount: 1_000, date: 30.days.ago.to_date, kind: "opening_anchor")
    unmeasurable = dated_goal(anchored)

    paid = pot(balance: 1_000)
    create_transaction(account: paid, amount: -300, date: 10.days.ago.to_date)
    measured = dated_goal(paid)

    assert_not component_for(unmeasurable).show_projection_legend?
    assert component_for(measured).show_projection_legend?
  end

  # The chart draws the required line from the target alone, measured pace or
  # not, so its swatch must not disappear with the projection's.
  test "an unmeasurable goal keeps its required swatch and loses only the projection's" do
    anchored = pot(balance: 1_000)
    create_valuation(account: anchored, amount: 1_000, date: 30.days.ago.to_date, kind: "opening_anchor")
    goal = dated_goal(anchored)
    assert goal.monthly_target_amount.to_d.positive?

    render_inline(component_for(goal))

    assert_selector "span", exact_text: I18n.t("goals.show.projection.legend_required"), normalize_ws: true
    assert_no_selector "span", exact_text: I18n.t("goals.show.projection.legend_projection"), normalize_ws: true
  end

  test "the projection card names the return its figures assume" do
    assumed = I18n.t("goals.show.projection.assumed_return", rate: "6.0%")
    goal = dated_goal(pot(balance: 1_000))

    render_inline(component_for(goal))
    assert_no_text assumed

    goal.update!(expected_annual_return: 0.06)
    render_inline(component_for(goal))
    assert_text assumed

    goal.update!(expected_annual_return: 0)
    assert_nil component_for(goal).assumed_return, "0% is no assumption"

    goal.update!(expected_annual_return: 0.06, progress_basis: "contributions")
    assert_nil component_for(goal).assumed_return, "growth does not count on the contributions basis"
  end

  # Growth covers 40/mo of outflow and 60/mo flows out. The required figure is
  # the floored 0 the chart and the on-track copy use; the gap beside it is
  # the 20/mo the goal is actually short.
  test "a goal growth mostly covers shows the floored requirement and its real gap" do
    goal = @family.goals.create!(
      name: "Growing", target_amount: 10_500, target_date: 731.days.from_now.to_date, currency: @family.currency
    ) { |g| g.goal_accounts.build(account: pot(balance: 10_000)) }
    goal.update_column(:expected_annual_return, 0.07)
    goal = Goal.find(goal.id)
    goal.stubs(:pace).returns(-60.to_d)
    goal.stubs(:pace_measurable?).returns(true)
    assert_operator goal.required_monthly, :<, 0, "premise: growth alone overshoots"
    zero = Money.new(0, goal.currency).format(precision: 0)
    gap = goal.catch_up_delta_money
    assert_in_delta 21, gap.amount, 1

    render_inline(component_for(goal))

    assert_text I18n.t("goals.show.catch_up.body", avg: goal.pace_money.format(precision: 0), required: zero)
    assert_text I18n.t("goals.show.catch_up.title", amount: gap.format(precision: 0))
    assert_equal I18n.t("goals.goal_card.pace_with_target", avg: goal.pace_money.format(precision: 0), target: zero),
                 Goals::CardComponent.new(goal: goal).pace_line
  end

  # Behind on pace, but an open pledge covers the gap: there is nothing more
  # to ask for, so no "Save $0/mo more" line, while the pace line stays.
  test "a behind goal whose pledges cover the gap asks for nothing more" do
    account = pot(balance: 1_000)
    goal = dated_goal(account)
    goal.stubs(:pace).returns(100.to_d)
    goal.stubs(:pace_measurable?).returns(true)
    assert_equal :behind, goal.status, "premise: the pace alone falls short"
    shortfall = goal.catch_up_delta_money.amount
    assert_operator shortfall, :>, 0, "premise: there is a gap before the pledge"
    catch_up_line = I18n.t("goals.show.catch_up.title", amount: goal.catch_up_delta_money.format(precision: 0))

    render_inline(component_for(goal))
    assert_text catch_up_line

    goal.goal_pledges.create!(account: account, amount: shortfall + 1, kind: "manual_save")
    goal = Goal.find(goal.id)
    goal.stubs(:pace).returns(100.to_d)
    goal.stubs(:pace_measurable?).returns(true)
    assert_equal :behind, goal.status
    assert_equal 0, goal.catch_up_delta_money.amount

    render_inline(component_for(goal))
    assert_no_text "more to catch up"
    assert_text I18n.t("goals.show.catch_up.body", avg: goal.pace_money.format(precision: 0),
                                                   required: Money.new(goal.monthly_target_amount, goal.currency).format(precision: 0))
  end

  # The amount is shown to the whole unit, rounding half up as Money#format
  # does: a gap under half a unit reads as $0, so it asks for nothing.
  test "a catch-up gap shows only when it rounds to a whole unit" do
    { BigDecimal("99.70") => false, BigDecimal("99.50") => true }.each do |pledged, shown|
      account = pot(balance: 1_000)
      goal = dated_goal(account)
      goal.goal_pledges.create!(account: account, amount: pledged, kind: "manual_save")
      goal = Goal.find(goal.id)
      goal.stubs(:status).returns(:behind)
      goal.stubs(:monthly_target_amount).returns(500.to_d)
      goal.stubs(:required_monthly).returns(500.to_d)
      goal.stubs(:pace).returns(400.to_d)
      gap = goal.catch_up_delta_money
      assert_equal 100 - pledged, gap.amount, "premise: the gap left after #{pledged} pledged"

      render_inline(component_for(goal))
      if shown
        assert_text I18n.t("goals.show.catch_up.title", amount: gap.format(precision: 0))
        assert_equal "$1", gap.format(precision: 0), "premise: half a unit rounds up"
      else
        assert_no_text "more to catch up"
      end
    end
  end

  private
    def pot(balance:, name: "Pot #{SecureRandom.hex(3)}")
      Account.create!(family: @family, accountable: Depository.new, name: name,
                      currency: @family.currency, balance: balance)
    end

    def dated_goal(account)
      @family.goals.create!(
        name: "Dated", target_amount: 10_000, target_date: 300.days.from_now.to_date, currency: @family.currency
      ) { |g| g.goal_accounts.build(account: account) }
    end

    def funded_goal(name: "Trip", kind: "one_off")
      @family.goals.create!(
        name: name, target_amount: 1_000, currency: @family.currency, kind: kind
      ) { |g| g.goal_accounts.build(account: pot(balance: 1_000), allocated_amount: 1_000) }
    end

    # The same list the controller hands the panel and the overflow menu: the
    # goal's accounts this reader can actually reach.
    def component_for(goal)
      visible = Current.user.accessible_accounts.where(id: goal.linked_accounts.map(&:id)).pluck(:id)
      Goals::LifecyclePanelComponent.new(goal: goal, viewer_account_ids: visible)
    end

    def panel_for(goal)
      component_for(goal).panel
    end
end
