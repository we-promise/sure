require "test_helper"

class Zakat::MadhhabTest < ActiveSupport::TestCase
  test "lists the available madhhabs" do
    assert_equal [ "hanafi" ], Zakat::Madhhab.available
  end

  test "builds the rule set for a known madhhab" do
    rule_set = Zakat::Madhhab.for("hanafi")

    assert_instance_of Zakat::Madhhab::Hanafi, rule_set
    assert_equal "hanafi", rule_set.key
    assert rule_set.deduct_debts?
    assert rule_set.allows_early_payment?
  end

  test "rejects an unknown madhhab" do
    assert_raises(ArgumentError) { Zakat::Madhhab.for("unknown") }
  end

  test "config returns the yaml values as numbers" do
    assert_equal BigDecimal("0.025"), Zakat::Config.rate
    assert_equal 354, Zakat::Config.lunar_year_days
    assert_equal BigDecimal("31.1035"), Zakat::Config.troy_ounce_grams
    assert_equal BigDecimal("85"), Zakat::Config.nisab_grams(:gold)
    assert_equal BigDecimal("595"), Zakat::Config.nisab_grams("silver")
    assert_equal 1, Zakat::Config.settings_version

    assert_kind_of BigDecimal, Zakat::Config.rate
    assert_kind_of Integer, Zakat::Config.lunar_year_days
  end
end
