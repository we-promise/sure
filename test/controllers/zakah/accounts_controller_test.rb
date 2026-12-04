require "test_helper"

class Zakah::AccountsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:family_admin)
    sign_in @user
    ensure_tailwind_build
  end

  test "edit and update redirect users without preview access" do
    set_preferences("preview_features_enabled" => false, "zakah_enabled" => true)

    get edit_zakah_accounts_path
    assert_redirected_to root_path
    assert_equal I18n.t("preview.not_enabled"), flash[:alert]

    patch zakah_accounts_path
    assert_redirected_to root_path
    assert_equal I18n.t("preview.not_enabled"), flash[:alert]
  end

  test "edit and update redirect preview users who have not turned zakah on" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => false)

    get edit_zakah_accounts_path
    assert_redirected_to root_path
    assert_equal I18n.t("zakah.not_enabled"), flash[:alert]

    patch zakah_accounts_path
    assert_redirected_to root_path
    assert_equal I18n.t("zakah.not_enabled"), flash[:alert]
  end

  test "edit in a modal frame leaves the frame for users without preview access" do
    set_preferences("preview_features_enabled" => false, "zakah_enabled" => true)

    get edit_zakah_accounts_path, headers: { "Turbo-Frame" => "modal" }

    assert_leaves_frame I18n.t("preview.not_enabled")
  end

  test "edit in a modal frame leaves the frame for users who have not turned zakah on" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => false)

    get edit_zakah_accounts_path, headers: { "Turbo-Frame" => "modal" }

    assert_leaves_frame I18n.t("zakah.not_enabled")
  end

  test "edit opens the form in the modal" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)

    get edit_zakah_accounts_path, headers: { "Turbo-Frame" => "modal" }

    assert_response :success
    assert_select "turbo-frame#modal", count: 1
    assert_select "turbo-frame#modal dialog form[action=?][data-turbo-frame=_top]", zakah_accounts_path
    assert_select "turbo-frame#modal form input[name=_method][value=patch]"
  end

  test "a direct visit to edit has one modal frame" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)

    get edit_zakah_accounts_path

    assert_response :success
    assert_select "#modal", count: 1
    assert_select "dialog form[action=?]", zakah_accounts_path
  end

  test "edit lists the accounts the user can open and see" do
    member = users(:family_member)
    sign_in member
    set_preferences_for(member, "preview_features_enabled" => true, "zakah_enabled" => true)

    get edit_zakah_accounts_path

    assert_select "input[type=checkbox][name=?]", "accounts[#{accounts(:depository).id}][included]"
    assert_select "input[type=checkbox][name=?]", "accounts[#{accounts(:credit_card).id}][included]"
    assert_select "input[type=checkbox][name=?]", "accounts[#{accounts(:investment).id}][included]", count: 0

    accounts(:depository).update_column(:status, "disabled")
    get edit_zakah_accounts_path

    assert_select "input[type=checkbox][name=?]", "accounts[#{accounts(:depository).id}][included]", count: 0
  end

  test "update ticks and unticks, writing only its own column" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
    row = ZakahAccountSetting.create!(user: @user, account: accounts(:credit_card), included: true)

    patch zakah_accounts_path, params: { accounts: {
      accounts(:depository).id => { included: "1", asset_kind: "trading", debt_offset: "surplus", interest_amount: "5", user_id: users(:family_member).id },
      accounts(:credit_card).id => { included: "0" } } }

    assert_redirected_to zakah_path
    assert_equal I18n.t("zakah.accounts.update.saved"), flash[:notice]
    created = ZakahAccountSetting.find_by!(account: accounts(:depository))
    assert_equal @user, created.user
    assert_equal true, created.included
    assert_nil created.asset_kind
    assert_nil created.debt_offset
    assert_nil created.interest_amount
    assert_equal false, row.reload.included
  end

  test "edit offers kinds only where they apply" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)

    get edit_zakah_accounts_path

    %i[investment property other_asset].each do |name|
      assert_select "select[name=?]", "accounts[#{accounts(name).id}][asset_kind]"
    end
    %i[depository vehicle crypto credit_card].each do |name|
      assert_select "select[name=?]", "accounts[#{accounts(name).id}][asset_kind]", count: 0
    end

    accounts(:investment).accountable.update!(subtype: "401k")
    get edit_zakah_accounts_path

    assert_select "select[name=?]", "accounts[#{accounts(:investment).id}][asset_kind]", count: 0
    assert_select "span", text: I18n.t("zakah.treatments.review")
  end

  test "update saves a kind and drops one that doesn't apply" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)

    patch zakah_accounts_path, params: { accounts: {
      accounts(:investment).id => { included: "1", asset_kind: "trading" },
      accounts(:depository).id => { included: "1", asset_kind: "trading" } } }

    assert_equal "trading", ZakahAccountSetting.find_by!(account: accounts(:investment)).asset_kind
    assert_nil ZakahAccountSetting.find_by!(account: accounts(:depository)).asset_kind
  end

  test "an invalid kind saves nothing" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)

    assert_no_difference("ZakahAccountSetting.count") do
      patch zakah_accounts_path, params: { accounts: {
        accounts(:depository).id => { included: "1" },
        accounts(:property).id => { included: "1", asset_kind: "trading" } } }
    end

    assert_response :unprocessable_entity
    message = I18n.t("activerecord.errors.models.zakah_account_setting.attributes.asset_kind.wrong_account_type")
    assert_includes response.body, ERB::Util.html_escape(message)
  end

  test "update rejects an account the user can't open and saves nothing" do
    member = users(:family_member)
    sign_in member
    set_preferences_for(member, "preview_features_enabled" => true, "zakah_enabled" => true)

    assert_no_difference("ZakahAccountSetting.count") do
      patch zakah_accounts_path, params: { accounts: {
        accounts(:depository).id => { included: "1" }, accounts(:investment).id => { included: "1" } } }
    end

    assert_response :not_found
  end

  test "update with no accounts sent saves nothing" do
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)

    assert_no_difference("ZakahAccountSetting.count") { patch zakah_accounts_path }

    assert_response :redirect
  end

  test "two users' answers on one shared account stay apart" do
    member = users(:family_member)
    set_preferences("preview_features_enabled" => true, "zakah_enabled" => true)
    set_preferences_for(member, "preview_features_enabled" => true, "zakah_enabled" => true)
    admin_row = ZakahAccountSetting.create!(user: @user, account: accounts(:depository), included: true)
    member_row = ZakahAccountSetting.create!(user: member, account: accounts(:depository), included: false)
    field = "accounts[#{accounts(:depository).id}][included]"

    assert_no_difference("ZakahAccountSetting.count") do
      sign_in member
      get edit_zakah_accounts_path
      assert_select "input[type=checkbox][name=?]:not([checked])", field

      patch zakah_accounts_path, params: { accounts: { accounts(:depository).id => { included: "1" } } }
      assert_equal true, member_row.reload.included
      assert_equal true, admin_row.reload.included
      assert_equal admin_row.updated_at, ZakahAccountSetting.find(admin_row.id).updated_at

      sign_in @user
      patch zakah_accounts_path, params: { accounts: { accounts(:depository).id => { included: "0" } } }
      assert_equal false, admin_row.reload.included
      assert_equal true, member_row.reload.included
    end
  end

  test "a share revoked while saving gives 404 and names nothing" do
    member = users(:family_member)
    sign_in member
    set_preferences_for(member, "preview_features_enabled" => true, "zakah_enabled" => true)
    invalid = ZakahAccountSetting.new(user: member, account: accounts(:depository))
    invalid.errors.add(:account, :inaccessible)
    ZakahAccountSetting.any_instance.stubs(:save!).raises(ActiveRecord::RecordInvalid.new(invalid))

    patch zakah_accounts_path, params: { accounts: { accounts(:depository).id => { included: "1" } } }

    assert_response :not_found
    assert_not_includes response.body, accounts(:depository).name
  end

  private
    def assert_leaves_frame(alert)
      assert_response :success
      assert_select "turbo-frame#modal turbo-stream[action=redirect][target=?]", root_path
      assert_equal alert, flash[:alert]
    end

    def set_preferences(prefs)
      set_preferences_for(@user, prefs)
    end

    def set_preferences_for(user, prefs)
      user.update!(preferences: (user.preferences || {}).merge(prefs))
    end
end
