require "test_helper"

class Zakat::SettingsTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
    @user.update!(preferences: {})
    @settings = Zakat::Settings.new(@user)
  end

  test "defaults for a user with empty preferences" do
    assert_not @settings.enabled?
    assert_equal "hanafi", @settings.madhhab
    assert_nil @settings.nisab_basis
    assert_nil @settings.zakat_date
    assert_nil @settings.metal_for(accounts(:other_asset))
    assert_equal Zakat::Config.settings_version, @settings.version
  end

  test "reading defaults writes nothing" do
    @settings.enabled?
    @settings.madhhab

    assert_equal({}, @user.reload.preferences)
  end

  test "update and read back" do
    @settings.update!(
      enabled: true,
      madhhab: "hanafi",
      nisab_basis: "silver_595g",
      zakat_date: "2026-03-20",
      accounts: { accounts(:other_asset).id => { metal: "gold" } }
    )

    settings = Zakat::Settings.new(@user.reload)
    assert settings.enabled?
    assert_equal "hanafi", settings.madhhab
    assert_equal "silver_595g", settings.nisab_basis
    assert_equal Date.new(2026, 3, 20), settings.zakat_date
    assert_equal "gold", settings.metal_for(accounts(:other_asset))
    assert_equal Zakat::Config.settings_version, @user.preferences.dig("zakat", "version")
  end

  test "accepts a Date and form-style values" do
    @settings.update!(enabled: "1", zakat_date: Date.new(2026, 1, 5))

    assert @settings.enabled?
    assert_equal Date.new(2026, 1, 5), @settings.zakat_date
  end

  test "a partial update keeps the other values" do
    @settings.update!(enabled: true, nisab_basis: "gold_85g")
    @settings.update!(zakat_date: "2026-03-20")

    assert @settings.enabled?
    assert_equal "gold_85g", @settings.nisab_basis
  end

  test "a blank metal unmarks the account" do
    account = accounts(:other_asset)
    @settings.update!(accounts: { account.id => { metal: "silver" } })
    @settings.update!(accounts: { account.id => { metal: "" } })

    assert_nil @settings.metal_for(account)
    assert_equal({}, @user.reload.preferences.dig("zakat", "accounts"))
  end

  test "ignores accounts the user does not own" do
    other_user = users(:family_member)
    foreign = Account.create!(
      family: @user.family, owner: other_user, name: "Jakob's gold", balance: 100, currency: "USD",
      accountable: OtherAsset.new
    )

    @settings.update!(accounts: { foreign.id => { metal: "gold" } })

    assert_nil @user.reload.preferences.dig("zakat", "accounts", foreign.id.to_s)
    assert_nil @settings.metal_for(foreign)
  end

  test "metal_for ignores a stored mark on an account the user does not own" do
    foreign = Account.create!(
      family: @user.family, owner: users(:family_member), name: "Jakob's gold", balance: 100, currency: "USD",
      accountable: OtherAsset.new
    )
    @user.update!(preferences: { "zakat" => { "accounts" => { foreign.id.to_s => { "metal" => "gold" } } } })

    assert_nil Zakat::Settings.new(@user).metal_for(foreign)
  end

  test "rejects invalid values and writes nothing" do
    invalid = [
      { madhhab: "unknown" },
      { nisab_basis: "copper" },
      { zakat_date: "not-a-date" },
      { accounts: { accounts(:other_asset).id => { metal: "platinum" } } },
      { colour: "green" }
    ]

    invalid.each do |attrs|
      assert_raises(ArgumentError, attrs.inspect) { @settings.update!(attrs) }
    end

    assert_equal({}, @user.reload.preferences)
  end

  test "leaves other preferences untouched" do
    @user.update!(preferences: { "preview_features_enabled" => true, "show_balance_updates" => false })

    Zakat::Settings.new(@user).update!(enabled: true)

    prefs = @user.reload.preferences
    assert_equal true, prefs["preview_features_enabled"]
    assert_equal false, prefs["show_balance_updates"]
    assert_equal true, prefs.dig("zakat", "enabled")
  end
end
