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

  test "invalid enabled values preserve the stored choice" do
    [ false, true ].each do |enabled|
      @settings.update!("account_concentration" => { "enabled" => enabled })

      [ nil, "", " ", "unknown", 2, 0.0, 1.0, [], {} ].each do |value|
        @settings.update!("account_concentration" => { "enabled" => value, "max_share" => 65 })

        assert_equal enabled, @user.reload.preferences.dig("portfolio_x_ray", "account_concentration", "enabled"), value.inspect
        assert_equal enabled, @settings.enabled?(@rule), value.inspect
        assert_equal 65, @settings.thresholds_for(@rule)["max_share"]
      end
    end
  end

  test "explicit boolean values can enable and disable a rule" do
    { true => true, false => false, 1 => true, 0 => false,
      "true" => true, "false" => false, "1" => true, "0" => false }.each do |value, expected|
      @settings.update!("account_concentration" => { "enabled" => !expected })
      @settings.update!("account_concentration" => { "enabled" => value })

      assert_equal expected, @user.reload.preferences.dig("portfolio_x_ray", "account_concentration", "enabled")
      assert_equal expected, @settings.enabled?(@rule)
    end
  end

  test "a missing enabled value preserves a disabled rule" do
    @settings.update!("account_concentration" => { "enabled" => false })
    @settings.update!("account_concentration" => { "max_share" => 65 })

    assert_not Portfolio::XRay::Settings.new(@user.reload).enabled?(@rule)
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

  test "of two saves that cross a range, the second is refused in either order" do
    low, high = { "equity_min" => 70 }, { "equity_max" => 60 }

    { [ low, high ] => [ 70, 80 ], [ high, low ] => [ 40, 60 ] }.each do |changes, range|
      @user.update_columns(preferences: { "portfolio_x_ray" => { "asset_class_range" => { "equity_min" => 40, "equity_max" => 80 } } })
      first, second = Array.new(2) { Portfolio::XRay::Settings.new(User.find(@user.id)) }

      assert first.save("asset_class_range" => changes.first)
      assert_not second.save("asset_class_range" => changes.last)
      assert_equal range, @user.reload.preferences.dig("portfolio_x_ray", "asset_class_range").values_at("equity_min", "equity_max")
    end
  end

  test "a goal id is stored, kept by a malformed one and by other changes, and cleared by a blank" do
    rule = Portfolio::XRay::Rules::EmergencyFund
    id = SecureRandom.uuid
    stored = -> { @user.reload.preferences.dig("portfolio_x_ray", "emergency_fund") }

    @settings.update!("emergency_fund" => { "goal_id" => id })
    assert_equal({ "goal_id" => id }, stored.call)
    assert_equal({ "goal_id" => id }, Portfolio::XRay::Settings.new(@user).thresholds_for(rule))

    [ "not-an-id", 42, [], {}, [ id ], { "id" => id } ].each do |value|
      @settings.update!("emergency_fund" => { "goal_id" => value })
      assert_equal({ "goal_id" => id }, stored.call, value.inspect)
    end

    @settings.update!("emergency_fund" => { "enabled" => false })
    @settings.update!("liquidity" => { "min_share" => 10 })
    assert_equal({ "goal_id" => id, "enabled" => false }, stored.call)

    [ "", nil ].each do |blank|
      @settings.update!("emergency_fund" => { "goal_id" => id })
      @settings.update!("emergency_fund" => { "goal_id" => blank })
      assert_equal({ "enabled" => false }, stored.call, blank.inspect)
    end
  end

  test "a goal id is dropped from a rule that takes none" do
    @settings.update!("account_concentration" => { "goal_id" => SecureRandom.uuid })

    assert_equal({}, @user.reload.preferences["portfolio_x_ray"])
  end

  test "a malformed stored goal id reads as none" do
    @user.update_columns(preferences: { "portfolio_x_ray" => { "emergency_fund" => { "goal_id" => "x" } } })

    assert_equal({}, @settings.thresholds_for(Portfolio::XRay::Rules::EmergencyFund))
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
