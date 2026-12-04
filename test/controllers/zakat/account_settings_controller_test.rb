require "test_helper"

class Zakat::AccountSettingsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @admin = users(:family_admin)
    @member = users(:family_member)
    @family = families(:dylan_family)
    @account = Account.create!(family: @family, owner: @admin, accountable: OtherAsset.new, name: "Gold box",
                               currency: @family.currency, balance: 5_000)
    @account.account_shares.destroy_all
    ensure_tailwind_build
  end

  test "the owner opens and saves their setting" do
    sign_in @admin

    get edit_zakat_account_setting_url(@account)
    assert_response :success

    patch zakat_account_setting_url(@account), params: { zakat_account_setting: { category: "gold_jewelry", metal_weight_grams: 100, metal_karat: 21 } }

    assert_redirected_to zakat_url
    setting = @admin.zakat_account_settings.find_by!(account: @account)
    assert_equal "gold_jewelry", setting.category
    assert_equal 21, setting.metal_karat
  end

  test "a blank category goes back to the default" do
    sign_in @admin
    @admin.zakat_account_settings.create!(account: @account, category: "cash")

    patch zakat_account_setting_url(@account), params: { zakat_account_setting: { category: "" } }

    assert_nil @admin.zakat_account_settings.find_by!(account: @account).category
  end

  test "fields hidden for the chosen category save as empty" do
    sign_in @admin

    patch zakat_account_setting_url(@account), params: { zakat_account_setting: {
      category: "", receivable_strength: "", excluded: "1", exclusion_reason: ""
    } }

    assert_redirected_to zakat_path
    setting = @admin.zakat_account_settings.find_by!(account: @account)
    assert_nil setting.receivable_strength
    assert setting.excluded
  end

  test "a user cannot open or change a setting for an account they cannot access" do
    sign_in @member

    get edit_zakat_account_setting_url(@account)
    assert_response :not_found

    patch zakat_account_setting_url(@account), params: { zakat_account_setting: { category: "exempt" } }
    assert_response :not_found
    assert_equal 0, Zakat::AccountSetting.count
  end

  test "a read-only collaborator classifies only their own view" do
    AccountShare.create!(account: @account, user: @member, permission: "read_only", include_in_finances: true)
    @admin.zakat_account_settings.create!(account: @account, category: "gold_savings")
    sign_in @member

    patch zakat_account_setting_url(@account), params: { zakat_account_setting: { category: "exempt", ownership_pct: 40 } }

    assert_redirected_to zakat_url
    assert_equal "exempt", @member.zakat_account_settings.find_by!(account: @account).category
    assert_equal "gold_savings", @admin.zakat_account_settings.find_by!(account: @account).category
  end

  test "rejects an invalid karat" do
    sign_in @admin

    patch zakat_account_setting_url(@account), params: { zakat_account_setting: { metal_karat: 9 } }

    assert_response :unprocessable_entity
  end
end
