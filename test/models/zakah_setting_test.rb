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

  test "the hawl can't start in the future" do
    setting = ZakahSetting.new(user: users(:family_admin))

    assert_not setting.confirm_hawl_start(Date.current + 1)
    assert setting.errors.of_kind?(:hawl_start_on, :in_future)
    assert_not setting.persisted?
  end
end
