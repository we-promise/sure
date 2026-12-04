require "test_helper"

class ZakahSettingTest < ActiveSupport::TestCase
  test "defaults to Islamweb" do
    setting = ZakahSetting.create!(user: users(:family_admin))

    assert_equal "islamweb", setting.madhab
    assert_instance_of Zakah::Madhabs::Islamweb, setting.rules
  end

  test "rejects an unknown madhab" do
    setting = ZakahSetting.new(user: users(:family_admin), madhab: "unknown")

    assert_not setting.valid?
    assert setting.errors.of_kind?(:madhab, :inclusion)
  end

  test "confirm_hawl_start stamps the date as confirmed, and a blank date clears both" do
    setting = ZakahSetting.create!(user: users(:family_admin))

    assert setting.confirm_hawl_start(Date.current)
    assert_equal Date.current, setting.reload.hawl_start_on
    assert setting.hawl_confirmed_at.present?

    assert setting.confirm_hawl_start("")
    assert_nil setting.reload.hawl_start_on
    assert_nil setting.hawl_confirmed_at
  end

  test "a malformed date preserves the saved date and confirmation" do
    start_on = Date.current - 1
    confirmed_at = 1.day.ago.change(usec: 0)
    setting = ZakahSetting.create!(user: users(:family_admin), hawl_start_on: start_on, hawl_confirmed_at: confirmed_at)

    %w[2025-13-45 abc].each do |date|
      assert_not setting.confirm_hawl_start(date)
      assert setting.errors.of_kind?(:hawl_start_on, :invalid)
      assert_equal start_on, setting.reload.hawl_start_on
      assert_equal confirmed_at, setting.hawl_confirmed_at
    end
  end

  test "the hawl can't start in the future" do
    setting = ZakahSetting.new(user: users(:family_admin))

    assert_not setting.confirm_hawl_start(Date.current + 1)
    assert setting.errors.of_kind?(:hawl_start_on, :in_future)
    assert_not setting.persisted?
  end
end
