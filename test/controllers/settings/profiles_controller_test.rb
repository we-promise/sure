require "test_helper"

class Settings::ProfilesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @admin = users(:family_admin)
    @member = users(:family_member)
    @intro_user = users(:intro_user)
  end

  test "should get show" do
    sign_in @admin
    get settings_profile_path
    assert_response :success
  end

  test "self-hosted members see pending invitations without their tokens" do
    with_self_hosting do
      sign_in @member
      get settings_profile_path

      assert_response :success
      invitations(:one, :two).each do |invitation|
        assert_includes response.body, invitation.email
        assert_not_includes response.body, invitation.token
      end
    end
  end

  test "self-hosted admins can copy pending invitation links for their family" do
    with_self_hosting do
      sign_in @admin
      get settings_profile_path

      assert_response :success
      assert_select "input[readonly][value=?]", accept_invitation_url(invitations(:two).token)
      assert_not_includes response.body, invitations(:other_family).token
    end
  end

  test "managed admins do not receive pending invitation tokens" do
    Rails.configuration.stubs(:app_mode).returns("managed".inquiry)
    sign_in @admin
    get settings_profile_path

    assert_response :success
    assert_not_includes response.body, invitations(:two).token
  end

  test "account deletion confirmation uses the localized account warning" do
    sign_in @admin

    %w[en ru].each do |locale|
      @admin.update!(locale: locale)
      get settings_profile_path
      assert_response :success

      assert_select "form[action=?] button[data-turbo-confirm]", user_path(@admin) do |buttons|
        confirmation = JSON.parse(buttons.first["data-turbo-confirm"])
        assert_equal I18n.t("settings.profiles.show.confirm_delete.title", locale: locale), confirmation.fetch("title")
        assert_equal I18n.t("settings.profiles.show.confirm_delete.body", locale: locale), confirmation.fetch("body")
        assert_equal I18n.t("settings.profiles.show.delete_account", locale: locale), confirmation.fetch("confirmText")
        assert_equal "destructive", confirmation.fetch("variant")
      end
    end
  end

  test "intro user sees profile without settings navigation" do
    sign_in @intro_user
    get settings_profile_path

    assert_response :success
    assert_select "#mobile-settings-nav", count: 0
    assert_select "h2", text: I18n.t("settings.profiles.show.household_title"), count: 0
    assert_select "[data-action='app-layout#openMobileSidebar']", count: 0
    assert_select "[data-action='app-layout#closeMobileSidebar']", count: 0
    assert_select "[data-action='app-layout#toggleLeftSidebar']", count: 0
    assert_select "[data-action='app-layout#toggleRightSidebar']", count: 0
  end

  test "invitation delete dialog shows the email as stored" do
    invitation = invitations(:one)
    sign_in @admin
    get settings_profile_path

    assert_select "form[action=?] button[data-turbo-confirm]", invitation_path(invitation) do |buttons|
      confirm = JSON.parse(buttons.first["data-turbo-confirm"])
      assert_equal "Delete #{invitation.email}?", confirm["title"]
      assert_equal "Delete #{invitation.email}", confirm["confirmText"]
    end
  end

  test "admin can remove a family member" do
    sign_in @admin
    assert_difference("User.count", -1) do
      delete settings_profile_path(user_id: @member)
    end

    assert_redirected_to settings_profile_path
    assert_equal I18n.t("settings.profiles.destroy.member_removed"), flash[:notice]
    assert_raises(ActiveRecord::RecordNotFound) { User.find(@member.id) }
  end

  test "admin cannot remove themselves" do
    sign_in @admin
    assert_no_difference("User.count") do
      delete settings_profile_path(user_id: @admin)
    end

    assert_redirected_to settings_profile_path
    assert_equal I18n.t("settings.profiles.destroy.cannot_remove_self"), flash[:alert]
    assert User.find(@admin.id)
  end

  test "non-admin cannot remove members" do
    sign_in @member
    assert_no_difference("User.count") do
      delete settings_profile_path(user_id: @admin)
    end

    assert_redirected_to settings_profile_path
    assert_equal I18n.t("settings.profiles.destroy.not_authorized"), flash[:alert]
    assert User.find(@admin.id)
  end

  test "admin cannot destroy a member who owns accounts in another family" do
    other_family = families(:empty)
    legacy_account = other_family.accounts.create!(
      name: "Legacy savings", balance: 250, currency: "USD",
      accountable: Depository.new
    )
    legacy_account.update_columns(owner_id: @member.id)

    sign_in @admin

    assert_no_difference("User.count") do
      delete settings_profile_path(user_id: @member)
    end

    assert_redirected_to settings_profile_path
    assert_equal I18n.t("settings.profiles.destroy.member_owns_other_family_data"), flash[:alert]
    assert User.find(@member.id), "user row must be preserved so historical access can be restored"
  end

  test "admin removing a family member also destroys their invitation" do
    # The member joined through this invitation before their account existed
    invitation = @admin.family.invitations.create!(
      email: "member-before-signup@example.com",
      role: "member",
      inviter: @admin
    )
    invitation.update_columns(email: @member.email, accepted_at: Time.current)

    sign_in @admin

    assert_difference [ "User.count", "Invitation.count" ], -1 do
      delete settings_profile_path(user_id: @member)
    end

    assert_redirected_to settings_profile_path
    assert_equal I18n.t("settings.profiles.destroy.member_removed"), flash[:notice]
    assert_raises(ActiveRecord::RecordNotFound) { User.find(@member.id) }
    assert_raises(ActiveRecord::RecordNotFound) { Invitation.find(invitation.id) }
  end
end
