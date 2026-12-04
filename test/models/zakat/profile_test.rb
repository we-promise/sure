require "test_helper"

class Zakat::ProfileTest < ActiveSupport::TestCase
  test "Hanafi takes the lower of gold and silver and counts only the hawl's ends" do
    profile = Zakat::Profile.new(madhab: "hanafi")

    assert_equal %w[gold silver], profile.nisab_metals.sort
    assert_not profile.hawl_resets_on_dip?
    assert_equal BigDecimal("87.48"), profile.nisab_grams("gold")
    assert_equal BigDecimal("612.36"), profile.nisab_grams("silver")
  end

  test "the majority restart the hawl when wealth dips below the nisab" do
    %w[maliki shafii hanbali contemporary].each do |madhab|
      assert Zakat::Profile.new(madhab: madhab).hawl_resets_on_dip?, "#{madhab} should restart the hawl"
    end
  end

  test "lunar year at 2.5%, solar year at 2.5775%" do
    lunar = Zakat::Profile.new(madhab: "contemporary")
    solar = Zakat::Profile.new(madhab: "contemporary", overrides: { "calendar" => "solar" })

    assert_equal BigDecimal("0.025"), lunar.rate
    assert_equal BigDecimal("0.025775"), solar.rate
    assert_equal Date.new(2025, 3, 1).next_year, solar.hawl_due_on(Date.new(2025, 3, 1))
    assert_includes 354..355, (lunar.hawl_due_on(Date.new(2025, 3, 1)) - Date.new(2025, 3, 1)).to_i
  end

  test "overrides replace one ruling and are reported as custom" do
    profile = Zakat::Profile.new(madhab: "shafii", overrides: { "jewelry" => "zakatable" })

    assert_equal "zakatable", profile.setting(:jewelry)
    assert profile.custom?(:jewelry)
    assert_equal "JWL-ZAKAT", profile.rule_for(:jewelry).id
    assert_not profile.custom?(:nisab_basis)
  end

  test "unknown overrides and parameters are dropped" do
    profile = Zakat::Profile.new(madhab: "maliki", overrides: { "jewelry" => "sometimes", "nope" => "x" }, param_overrides: { "gold_grams" => "90", "evil" => "1" })

    assert_equal "exempt", profile.setting(:jewelry)
    assert_equal BigDecimal("90"), profile.param(:gold_grams)
    assert_not profile.param_overrides.key?("evil")
  end

  test "the cache key changes with any answer or parameter" do
    base = Zakat::Profile.new(madhab: "hanbali")

    assert_not_equal base.cache_key, Zakat::Profile.new(madhab: "hanbali", overrides: { "debts" => "none" }).cache_key
    assert_not_equal base.cache_key, Zakat::Profile.new(madhab: "hanbali", param_overrides: { "silver_grams" => "600" }).cache_key
    assert_equal base.cache_key, Zakat::Profile.new(madhab: "hanbali").cache_key
  end

  test "rejects an unknown madhab" do
    assert_raises(Zakat::Rulebook::Error) { Zakat::Profile.new(madhab: "zahiri") }
  end
end
