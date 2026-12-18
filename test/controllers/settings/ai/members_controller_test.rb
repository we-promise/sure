require "test_helper"

class Settings::Ai::MembersControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in users(:family_admin)
    @member = users(:family_member)
  end

  test "an admin turns AI off and on for a member, whose own choice stays" do
    patch settings_ai_member_url(@member), params: { user: { ai_allowed: "0", ai_enabled: "false" } }
    assert_redirected_to settings_ai_features_url(anchor: "members")
    assert @member.reload.ai_blocked?
    assert @member.ai_enabled

    patch settings_ai_member_url(@member), params: { user: { ai_allowed: "1" } }
    assert_not @member.reload.ai_blocked?
    assert @member.ai_enabled
  end

  test "an admin, and someone in another family, can't be turned off" do
    [ users(:family_admin), users(:intro_user) ].each do |user|
      patch settings_ai_member_url(user), params: { user: { ai_allowed: "0" } }

      assert_response :not_found
      assert user.reload.ai_allowed
    end
  end

  test "a member can't use it" do
    @member.update!(ai_allowed: false)
    sign_in @member

    patch settings_ai_member_url(@member), params: { user: { ai_allowed: "1" } }

    assert_response :redirect
    assert @member.reload.ai_blocked?
  end

  test "the AI features page lists members and guests with their state, and no admins" do
    @member.update!(ai_enabled: false)
    get settings_ai_features_url
    assert_select "#members", text: /#{@member.display_name}.*#{I18n.t("settings.ai.features.members.state.not_turned_on")}/m
    assert_select "#members [name='user[ai_allowed]'][type=checkbox][checked]", count: 1

    @member.update!(role: "guest", ai_allowed: false)
    get settings_ai_features_url
    assert_select "#members [type=checkbox]:not([checked])", count: 1
  end

  test "a household of admins has no members section" do
    families(:dylan_family).users.where.not(id: users(:family_admin).id).update_all(role: "admin")

    get settings_ai_features_url

    assert_select "#members", count: 0
  end
end
