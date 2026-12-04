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
end
