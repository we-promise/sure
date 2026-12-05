require "test_helper"

class FitrSettingTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
  end

  test "region and currency stay nil until the user picks them" do
    assert FitrSetting.new(user: @user).valid?
  end

  test "normalizes region and currency codes" do
    setting = FitrSetting.new(user: @user, region: " ps ", currency: "ils")

    assert setting.valid?
    assert_equal "PS", setting.region
    assert_equal "ILS", setting.currency
  end

  test "rejects unknown regions and currencies" do
    setting = FitrSetting.new(user: @user, region: "ZZ", currency: "ZZZ")

    assert setting.invalid?
    assert setting.errors.added?(:region, :invalid)
    assert setting.errors.added?(:currency, :invalid)
  end

  test "one per user" do
    FitrSetting.create!(user: @user)

    assert_raises(ActiveRecord::RecordNotUnique) { FitrSetting.create!(user: @user) }
  end
end
