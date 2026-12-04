require "test_helper"

class Zakat::ProfileTest < ActiveSupport::TestCase
  setup do
    @user = users(:family_admin)
  end

  test "defaults to the Shafi'i preset, gold nisab and the hijri year" do
    profile = @user.build_zakat_profile

    assert_equal "shafii", profile.madhab
    assert_equal "gold", profile.nisab_standard
    assert_equal BigDecimal("0.025"), profile.rate
    assert_equal 354, profile.hawl_length
    assert_equal Zakat::Madhab::Shafii, profile.policy
  end

  test "T2 gregorian year uses the 2.577 percent rate and 365 days" do
    profile = @user.build_zakat_profile(calendar: "gregorian")

    assert_equal BigDecimal("0.02577"), profile.rate
    assert_equal 365, profile.hawl_length
  end

  test "a madhab override only accepts known presets" do
    profile = @user.build_zakat_profile

    assert_equal Zakat::Madhab::Hanafi, profile.policy("hanafi")
    assert_equal Zakat::Madhab::Shafii, profile.policy("anything")
  end

  test "rejects unknown values" do
    profile = @user.build_zakat_profile(madhab: "other", stocks_zakatable_pct: 120)

    assert_not profile.valid?
    assert profile.errors.key?(:madhab)
    assert profile.errors.key?(:stocks_zakatable_pct)
  end
end
