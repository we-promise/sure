require "test_helper"
require Rails.root.join("test/support/zakat_test_helper").to_s

class Zakat::SettingsControllerTest < ActionDispatch::IntegrationTest
  include ZakatTestHelper

  setup do
    @user = users(:family_admin)
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => true))
    # The backfill request is throttled in Redis; start each test without a guard.
    Sidekiq.redis { |conn| conn.call("DEL", "zakat:metal_prices:backfill:#{@user.family.primary_currency_code}") }
    sign_in @user
  end

  test "the setup wizard renders" do
    get zakat_settings_url(onboarding: true)

    assert_response :success
    assert_select "input[type=radio][name='zakat_profile[madhab]']", 5
  end

  test "saving a madhab with overrides and fetching prices the first time" do
    assert_enqueued_with(job: ZakatMetalPricesSyncJob) do
      patch zakat_settings_url, params: {
        zakat_profile: { madhab: "shafii", overrides: { jewelry: "zakatable", debts: "" }, param_overrides: { silver_grams: "612.36" } }
      }
    end

    assert_redirected_to zakat_url
    profile = ZakatProfile.find_by(user: @user)
    assert_equal "shafii", profile.madhab
    assert_equal({ "jewelry" => "zakatable" }, profile.overrides)
    assert_equal "612.36", profile.param_overrides["silver_grams"].to_s
    assert profile.onboarded?
  end

  test "adopting a madhab from the lens keeps the other choices" do
    ZakatProfile.create!(user: @user, madhab: "hanafi", overrides: { "jewelry" => "exempt" })

    patch zakat_settings_url, params: { zakat_profile: { madhab: "maliki" } }

    assert_equal "maliki", ZakatProfile.find_by(user: @user).madhab
    assert_equal({ "jewelry" => "exempt" }, ZakatProfile.find_by(user: @user).overrides)
  end

  test "rejects an unknown ruling" do
    patch zakat_settings_url, params: { zakat_profile: { madhab: "hanafi", overrides: { jewelry: "sometimes" } } }

    assert_redirected_to zakat_settings_url
    assert_nil ZakatProfile.find_by(user: @user)
  end

  test "a new user can skip setup and gets Contemporary as a fallback, not a choice" do
    patch zakat_settings_url, params: { skip: "1" }

    assert_redirected_to zakat_url
    profile = ZakatProfile.find_by(user: @user)
    assert_equal "contemporary", profile.madhab
    assert_equal "skipped_default", profile.madhab_source
    assert_not profile.explicit_choice?
  end

  test "skipping never overwrites a profile the user already has" do
    ZakatProfile.create!(user: @user, madhab: "hanbali", madhab_source: "explicit")

    patch zakat_settings_url, params: { skip: "1" }

    assert_equal "hanbali", ZakatProfile.find_by(user: @user).madhab
  end

  test "choosing a madhab turns a default into an explicit choice" do
    ZakatProfile.create!(user: @user, madhab: "contemporary", madhab_source: "existing_user_default")

    patch zakat_settings_url, params: { zakat_profile: { madhab: "hanafi" } }

    profile = ZakatProfile.find_by(user: @user)
    assert_equal "hanafi", profile.madhab
    assert profile.explicit_choice?
  end

  test "every madhab can be chosen and saved" do
    Zakat::Profile::MADHABS.each do |madhab|
      patch zakat_settings_url, params: { zakat_profile: { madhab: madhab } }
      assert_equal madhab, ZakatProfile.find_by(user: @user).madhab
    end
    assert_equal 1, ZakatProfile.where(user: @user).count
  end

  test "clearing overrides keeps the madhab and needs its own request" do
    ZakatProfile.create!(user: @user, madhab: "maliki", overrides: { "jewelry" => "exempt" }, param_overrides: { "gold_grams" => "87.48" })

    patch zakat_settings_url, params: { reset_overrides: "1" }

    profile = ZakatProfile.find_by(user: @user)
    assert_equal "maliki", profile.madhab
    assert_empty profile.overrides
    assert_empty profile.param_overrides
  end

  test "one user's change never touches another user's profile in the same family" do
    other = @user.family.users.where.not(id: @user.id).first
    ZakatProfile.create!(user: other, madhab: "shafii")

    patch zakat_settings_url, params: { zakat_profile: { madhab: "hanafi" } }

    assert_equal "shafii", ZakatProfile.find_by(user: other).madhab
    assert_equal "hanafi", ZakatProfile.find_by(user: @user).madhab
  end

  test "settings are refused without preview features" do
    @user.update!(preferences: @user.preferences.merge("preview_features_enabled" => false))

    patch zakat_settings_url, params: { zakat_profile: { madhab: "hanafi" } }

    assert_nil ZakatProfile.find_by(user: @user)
  end
end
