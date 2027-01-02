require "test_helper"

class RuleGroupsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    sign_in @user
    @family = @user.family
    @group = @family.rule_groups.create!(name: "Food")
  end

  test "new" do
    get new_rule_group_url
    assert_response :success
  end

  test "creates a group at the end of the list" do
    assert_difference "RuleGroup.count", 1 do
      post rule_groups_url, params: { rule_group: { name: "Subscriptions" } }
    end

    assert_redirected_to rules_url
    group = @family.rule_groups.find_by!(name: "Subscriptions")
    assert_equal "group:#{group.id}", Rule::Layout.new(@family).items.last.key
  end

  test "rejects a duplicate name" do
    assert_no_difference "RuleGroup.count" do
      post rule_groups_url, params: { rule_group: { name: "Food" } }
    end

    assert_redirected_to rules_url
    assert_match "already been taken", flash[:alert]
  end

  test "keeps the name when renaming to a taken one" do
    other = @family.rule_groups.create!(name: "Housing")

    patch rule_group_url(other), params: { rule_group: { name: "Food" } }

    assert_redirected_to rules_url
    assert_match "already been taken", flash[:alert]
    assert_equal "Housing", other.reload.name
  end

  test "renames a group" do
    patch rule_group_url(@group), params: { rule_group: { name: "Groceries" } }

    assert_redirected_to rules_url
    assert_equal "Groceries", @group.reload.name
  end

  test "deletes a group and keeps its rules" do
    rule = create_rule(group: @group)

    assert_difference "RuleGroup.count", -1 do
      delete rule_group_url(@group)
    end

    assert_redirected_to rules_url
    assert_nil rule.reload.rule_group_id
  end

  test "reorders the rules of a group" do
    first = create_rule(group: @group)
    second = create_rule(group: @group)

    patch reorder_rule_group_url(@group), params: { rule_ids: [ second.id, first.id ] }, as: :json

    assert_response :no_content
    assert_equal [ second, first ], @family.rules.where(rule_group: @group).ordered.to_a
  end

  test "reorder rejects rules outside the group" do
    first = create_rule(group: @group)
    outside = create_rule

    patch reorder_rule_group_url(@group), params: { rule_ids: [ first.id, outside.id ] }, as: :json

    assert_response :unprocessable_entity
  end

  test "a member can't swap two rules of a group they don't manage" do
    first = create_rule(group: @group)
    second = create_rule(group: @group)
    sign_in users(:family_member)

    patch reorder_rule_group_url(@group), params: { rule_ids: [ second.id, first.id ] }, as: :json

    assert_response :forbidden
    assert_equal [ first, second ], @family.rules.where(rule_group: @group).ordered.to_a
  end

  test "a member can move their own rule around others in a group" do
    first = create_rule(group: @group)
    second = create_rule(group: @group)
    own = create_rule(group: @group)
    own.update!(user: users(:family_member))
    sign_in users(:family_member)

    patch reorder_rule_group_url(@group), params: { rule_ids: [ own.id, first.id, second.id ] }, as: :json

    assert_response :no_content
    assert_equal [ own, first, second ], @family.rules.where(rule_group: @group).ordered.to_a
  end

  test "switches all rules of a group on and off" do
    rule = create_rule(group: @group, active: false)

    patch activation_rule_group_url(@group, active: true)
    assert_redirected_to rules_url
    assert rule.reload.active?

    patch activation_rule_group_url(@group, active: false)
    assert_not rule.reload.active?
  end

  test "a member switching a group switches only their own rules" do
    own = create_rule(group: @group, active: false)
    own.update!(user: users(:family_member))
    other = create_rule(group: @group, active: false)
    sign_in users(:family_member)

    patch activation_rule_group_url(@group, active: true)

    assert own.reload.active?
    assert_not other.reload.active?
    assert_equal I18n.t("rule_groups.activation.not_manageable", count: 1), flash[:alert]
  end

  test "groups of another family are not found" do
    foreign = families(:empty).rule_groups.create!(name: "Foreign")

    patch rule_group_url(foreign), params: { rule_group: { name: "Taken" } }
    assert_response :not_found

    patch activation_rule_group_url(foreign, active: true)
    assert_response :not_found

    get edit_rule_group_url(foreign)
    assert_response :not_found

    patch reorder_rule_group_url(foreign), params: { rule_ids: [] }, as: :json
    assert_response :not_found

    delete rule_group_url(foreign)
    assert_response :not_found
    assert_equal "Foreign", foreign.reload.name
  end

  test "guests cannot change groups" do
    sign_in family_guest

    assert_no_difference "RuleGroup.count" do
      post rule_groups_url, params: { rule_group: { name: "Guest group" } }
    end
    patch activation_rule_group_url(@group, active: true)

    assert_redirected_to accounts_url
  end

  private
    def create_rule(group: nil, active: true)
      @family.rules.create!(resource_type: "transaction", active: active, rule_group: group,
        actions: [ Rule::Action.new(action_type: "exclude_transaction") ])
    end
end
