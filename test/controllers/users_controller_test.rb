require "test_helper"

class UsersControllerTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
  end

  test "can supply custom redirect after update" do
    patch user_url(@user), params: { user: { redirect_to: "home" } }
    assert_redirected_to root_url
  end

  test "can update user profile" do
    patch user_url(@user), params: {
      user: {
        first_name: "John",
        last_name: "Doe",
        onboarded_at: Time.current,
        profile_image: file_fixture_upload("profile_image.png", "image/png", :binary),
        family_attributes: {
          name: "New Family Name",
          country: "US",
          date_format: "%m/%d/%Y",
          currency: "USD"
        },
        locale: "es"
      }
    }

    assert_redirected_to settings_profile_url
    assert_equal "Your profile has been updated.", flash[:notice]
    assert_equal "es", @user.reload.locale
  end

  test "admin can update enabled family currencies" do
    patch user_url(@user), params: {
      user: {
        redirect_to: "preferences",
        family_attributes: {
          id: @user.family.id,
          enabled_currencies: [ "USD", "SGD" ]
        }
      }
    }

    assert_redirected_to settings_preferences_url
    assert_equal [ "USD", "SGD" ], @user.family.reload.enabled_currency_codes
  end

  test "rejects an unknown family currency" do
    patch user_url(@user), params: {
      user: {
        family_attributes: {
          id: @user.family.id,
          currency: "XYZ"
        }
      }
    }

    assert_redirected_to settings_profile_url
    assert_match "Family currency is invalid", flash[:alert]
    assert_equal "USD", @user.family.reload.currency
  end

  test "non-admin cannot update enabled family currencies" do
    sign_in @member = users(:family_member)
    original_codes = @member.family.enabled_currency_codes

    patch user_url(@member), params: {
      user: {
        redirect_to: "preferences",
        family_attributes: {
          id: @member.family.id,
          enabled_currencies: [ "USD", "SGD" ]
        }
      }
    }

    assert_redirected_to settings_profile_url
    assert_equal I18n.t("users.reset.unauthorized"), flash[:alert]
    assert_equal original_codes, @member.family.reload.enabled_currency_codes
  end

  test "admin can stop counting investing as spending" do
    patch user_url(@user), params: {
      user: {
        redirect_to: "preferences",
        family_attributes: { id: @user.family.id, investment_contributions_as_spending: "0" }
      }
    }

    assert_redirected_to settings_preferences_url
    assert_not @user.family.reload.investment_contributions_as_spending?
  end

  test "non-admin cannot change whether investing counts as spending" do
    sign_in @member = users(:family_member)

    patch user_url(@member), params: {
      user: {
        redirect_to: "preferences",
        family_attributes: { id: @member.family.id, investment_contributions_as_spending: "0" }
      }
    }

    assert_redirected_to settings_profile_url
    assert @member.family.reload.investment_contributions_as_spending?
  end

  test "admin can enable manual reconciliation" do
    patch user_url(@user), params: {
      user: {
        redirect_to: "preferences",
        family_attributes: { id: @user.family.id, manual_reconciliation: "1" }
      }
    }

    assert_redirected_to settings_preferences_url
    assert @user.family.reload.manual_reconciliation?
  end

  test "any member can turn synced balance updates on and off for themselves" do
    sign_in @member = users(:family_member)

    patch user_url(@member), params: { user: { redirect_to: "preferences", show_balance_updates: "true" } }

    assert_redirected_to settings_preferences_url
    assert @member.reload.show_balance_updates?
    assert_not @user.reload.show_balance_updates?

    patch user_url(@member), params: { user: { redirect_to: "preferences", show_balance_updates: "false" } }

    assert_not @member.reload.show_balance_updates?
  end

  test "turning on synced balance updates keeps the other preferences" do
    @user.update!(preferences: (@user.preferences || {}).merge("section_order" => [ "net_worth" ]))

    patch user_url(@user), params: { user: { redirect_to: "preferences", show_balance_updates: "true" } }

    assert @user.reload.show_balance_updates?
    assert_equal [ "net_worth" ], @user.preferences["section_order"]
  end

  test "non-admin cannot enable manual reconciliation" do
    sign_in @member = users(:family_member)

    patch user_url(@member), params: {
      user: {
        redirect_to: "preferences",
        family_attributes: { id: @member.family.id, manual_reconciliation: "1" }
      }
    }

    assert_redirected_to settings_profile_url
    assert_not @member.family.reload.manual_reconciliation?
  end

  test "non-admin cannot reset family data" do
    sign_in @member = users(:family_member)

    delete reset_user_url(@member)

    assert_redirected_to settings_profile_url
    assert_equal I18n.t("users.reset.unauthorized"), flash[:alert]
    assert_no_enqueued_jobs only: FamilyResetJob
  end

  test "non-admin cannot reset family data with sample data" do
    sign_in @member = users(:family_member)

    delete reset_with_sample_data_user_url(@member)

    assert_redirected_to settings_profile_url
    assert_equal I18n.t("users.reset.unauthorized"), flash[:alert]
    assert_no_enqueued_jobs only: FamilyResetJob
  end

  test "member can deactivate their account" do
    sign_in @member = users(:family_member)
    delete user_url(@member)

    assert_redirected_to root_url

    assert_not User.find(@member.id).active?
    assert_enqueued_with(job: UserPurgeJob, args: [ @member ])
  end

  test "admin prevented from deactivating when other users are present" do
    sign_in @admin = users(:family_admin)
    delete user_url(users(:family_member))

    assert_redirected_to settings_profile_url
    assert_equal "Admin cannot delete account while other users are present. Please delete all members first.", flash[:alert]
    assert_no_enqueued_jobs only: UserPurgeJob
    assert User.find(@admin.id).active?
  end

  test "admin can deactivate their account when they are the last user in the family" do
    sign_in @admin = users(:family_admin)
    users(:family_member).destroy

    delete user_url(@admin)

    assert_redirected_to root_url
    assert_not User.find(@admin.id).active?
    assert_enqueued_with(job: UserPurgeJob, args: [ @admin ])
  end
end
