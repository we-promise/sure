require "test_helper"

class ZakatProfileTest < ActiveSupport::TestCase
  test "a new profile exempts jewellery and subtracts twelve months of debts" do
    profile = ZakatProfile.new(family: families(:empty))

    assert profile.valid?
    assert_equal "exempt", profile.jewelry_rule
    assert_equal "twelve_months", profile.debt_rule
    assert_nil profile.anniversary_date
    assert_not profile.jewelry_zakatable?
  end

  test "a family has at most one profile" do
    duplicate = ZakatProfile.new(family: families(:dylan_family))

    assert_not duplicate.valid?
    assert_includes duplicate.errors[:family_id], "has already been taken"
    assert_raises(ActiveRecord::RecordNotUnique) { duplicate.save!(validate: false) }
  end

  test "only known jewellery and debt rules are accepted" do
    profile = zakat_profiles(:dylan_family)

    profile.jewelry_rule = "sometimes"
    profile.debt_rule = "half"

    assert_not profile.valid?
    assert profile.errors.key?(:jewelry_rule)
    assert profile.errors.key?(:debt_rule)
  end

  test "the database refuses unknown rules too" do
    assert_raises(ActiveRecord::StatementInvalid) { zakat_profiles(:dylan_family).update_column(:debt_rule, "half") }
  end

  test "every debt rule can be chosen" do
    profile = zakat_profiles(:dylan_family)

    ZakatProfile::DEBT_RULES.each do |rule|
      profile.update!(debt_rule: rule)
      assert_equal rule, profile.reload.debt_rule
    end
  end

  test "the family reaches its profile, and it goes with the family" do
    family = families(:dylan_family)

    assert_equal zakat_profiles(:dylan_family), family.zakat_profile
    assert_equal :destroy, Family.reflect_on_association(:zakat_profile).options[:dependent]
  end
end
