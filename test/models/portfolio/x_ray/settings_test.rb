require "test_helper"

class Portfolio::XRay::SettingsTest < ActiveSupport::TestCase
  setup do
    @user = users(:empty)
    @user.update_columns(preferences: {})
    @settings = Portfolio::XRay::Settings.new(@user)
    @rule = Portfolio::XRay::Rules::AccountConcentration
  end

  test "defaults apply when nothing is stored" do
    assert @settings.enabled?(@rule)
    assert_equal({ "max_share" => 50 }, @settings.thresholds_for(@rule))
  end

  test "a stored threshold is merged over the default" do
    @settings.update!("account_concentration" => { "max_share" => "62.5" })

    assert_equal 62.5, @user.reload.preferences.dig("portfolio_x_ray", "account_concentration", "max_share")
    assert_equal 62.5, Portfolio::XRay::Settings.new(@user).thresholds_for(@rule)["max_share"]
  end

  test "an unknown rule key and a non-numeric threshold are dropped" do
    @settings.update!(
      "made_up" => { "enabled" => false },
      "account_concentration" => { "max_share" => "lots", "made_up" => 1 },
      "liquidity" => { "min_share" => "Infinity" }
    )

    assert_equal({}, @user.reload.preferences["portfolio_x_ray"])
    assert_equal({ "max_share" => 50 }, @settings.thresholds_for(@rule))
  end

  # A threshold is a share in percent. "1e400" is a finite BigDecimal but
  # serialises as Infinity, which JSON stores as null.
  test "an out-of-range threshold keeps the stored value" do
    @settings.update!("account_concentration" => { "max_share" => "62.5" })

    [ "1e400", "150", "100.01", "-1", "-0.01", "NaN" ].each do |value|
      @settings.update!("account_concentration" => { "max_share" => value })

      assert_equal 62.5, @user.reload.preferences.dig("portfolio_x_ray", "account_concentration", "max_share"), value
      assert_equal 62.5, Portfolio::XRay::Settings.new(@user).thresholds_for(@rule)["max_share"], value
    end
  end

  test "a threshold of 0 or 100 is kept" do
    [ "0", "100" ].each do |value|
      @settings.update!("account_concentration" => { "max_share" => value })

      assert_equal value.to_f, @user.reload.preferences.dig("portfolio_x_ray", "account_concentration", "max_share"), value
      assert_equal value.to_f, Portfolio::XRay::Settings.new(@user).thresholds_for(@rule)["max_share"], value
    end
  end

  test "a stored out-of-range threshold falls back to the default" do
    @user.update_columns(preferences: { "portfolio_x_ray" => { "account_concentration" => { "max_share" => 150 } } })

    assert_equal({ "max_share" => 50 }, @settings.thresholds_for(@rule))
  end

  test "a malformed stored value falls back to the default" do
    @user.update_columns(preferences: { "portfolio_x_ray" => { "account_concentration" => { "enabled" => false, "max_share" => "x" } } })

    assert_not @settings.enabled?(@rule)
    assert_equal({ "max_share" => 50 }, @settings.thresholds_for(@rule))

    @user.update_columns(preferences: { "portfolio_x_ray" => [ 1 ] })
    assert @settings.enabled?(@rule)

    @settings.update!("account_concentration" => { "max_share" => 55 })
    assert_equal({ "account_concentration" => { "max_share" => 55.0 } }, @user.reload.preferences["portfolio_x_ray"])
  end

  test "an update keeps the other rules' stored settings" do
    @settings.update!("liquidity" => { "enabled" => "false" })
    @settings.update!("account_concentration" => { "max_share" => 60 })

    stored = @user.reload.preferences["portfolio_x_ray"]
    assert_equal false, stored.dig("liquidity", "enabled")
    assert_equal 60.0, stored.dig("account_concentration", "max_share")
  end

  test "two saves from users loaded before either keep both rules' settings" do
    first = User.find(@user.id)
    second = User.find(@user.id)

    Portfolio::XRay::Settings.new(first).update!("liquidity" => { "min_share" => 10 })
    Portfolio::XRay::Settings.new(second).update!("account_concentration" => { "max_share" => 60 })

    stored = @user.reload.preferences["portfolio_x_ray"]
    assert_equal 10.0, stored.dig("liquidity", "min_share")
    assert_equal 60.0, stored.dig("account_concentration", "max_share")
  end

  test "saving X-ray settings keeps the section order and the preview flag" do
    order = %w[holdings kpis]
    @user.update_columns(preferences: { "portfolio_section_order" => order, "preview_features_enabled" => true })

    @settings.update!("account_concentration" => { "max_share" => 70 })

    @user.reload
    assert_equal order, @user.preferences["portfolio_section_order"]
    assert @user.preview_features_enabled?
    assert_equal 70.0, @user.preferences.dig("portfolio_x_ray", "account_concentration", "max_share")
  end
end
